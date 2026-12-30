// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Harbor PS/2 host driver
 *
 * Gives one serio port for a keyboard or a mouse. Each register sits in its
 * own 8-byte slot.
 *
 * Registers:
 *   0x00: ID        0x08: CTRL      0x10: STATUS
 *   0x18: RXDATA    0x20: TXDATA    0x28: IRQ
 */

#include <linux/bits.h>
#include <linux/clk.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/serio.h>
#include <linux/slab.h>

#define HARBOR_PS2_ID	  0x00
#define HARBOR_PS2_CTRL	  0x08
#define HARBOR_PS2_STATUS 0x10
#define HARBOR_PS2_RXDATA 0x18
#define HARBOR_PS2_TXDATA 0x20
#define HARBOR_PS2_IRQ	  0x28

#define HARBOR_PS2_ID_BLOCK   0x505332
#define HARBOR_PS2_ID_VERSION 1

#define HARBOR_PS2_CTRL_EN	BIT(0)
#define HARBOR_PS2_CTRL_RXIE	BIT(1)
#define HARBOR_PS2_CTRL_TXIE	BIT(2)
#define HARBOR_PS2_CTRL_ERRIE	BIT(3)
#define HARBOR_PS2_CTRL_INHIBIT BIT(4)

#define HARBOR_PS2_STATUS_TXBUSY    BIT(16)
#define HARBOR_PS2_STATUS_RXOVF	    BIT(24)
#define HARBOR_PS2_STATUS_PARERR    BIT(25)
#define HARBOR_PS2_STATUS_FRMERR    BIT(26)
#define HARBOR_PS2_STATUS_TXNAK	    BIT(27)
#define HARBOR_PS2_STATUS_TXTIMEOUT BIT(28)
#define HARBOR_PS2_STATUS_TXREJECT  BIT(29)
#define HARBOR_PS2_STATUS_TXEND \
	(HARBOR_PS2_STATUS_TXNAK | HARBOR_PS2_STATUS_TXTIMEOUT)
#define HARBOR_PS2_STATUS_ERRORS GENMASK(29, 24)

#define HARBOR_PS2_RXDATA_DATA	 GENMASK(7, 0)
#define HARBOR_PS2_RXDATA_FRMERR BIT(29)
#define HARBOR_PS2_RXDATA_PARERR BIT(30)
#define HARBOR_PS2_RXDATA_VALID	 BIT(31)

#define HARBOR_PS2_IRQ_RX BIT(0)
#define HARBOR_PS2_IRQ_TX BIT(1)

/* A send ends in about 17 ms: 15 ms for the clock start and 2 ms for the frame. */
#define HARBOR_PS2_TXBUSY_WAIT_US 20000

struct harbor_ps2 {
	void __iomem *base;
	struct device *dev;
	struct serio *serio;
	int irq;
	bool open;
	unsigned long rx_overflows;
};

static void harbor_ps2_drain(struct harbor_ps2 *ps2, bool report)
{
	u32 v;

	/* Each read pops one entry, so read once and use that value only. */
	while ((v = readl(ps2->base + HARBOR_PS2_RXDATA)) &
	       HARBOR_PS2_RXDATA_VALID) {
		unsigned int flags = 0;

		if (!report)
			continue;
		if (v & HARBOR_PS2_RXDATA_PARERR)
			flags |= SERIO_PARITY;
		if (v & HARBOR_PS2_RXDATA_FRMERR)
			flags |= SERIO_FRAME;
		serio_interrupt(ps2->serio, v & HARBOR_PS2_RXDATA_DATA, flags);
	}
}

static irqreturn_t harbor_ps2_irq(int irq, void *data)
{
	struct harbor_ps2 *ps2 = data;
	u32 pending, status, clear;
	bool tx_failed = false;

	/* Read IRQ before STATUS, so TXNAK and TXTIMEOUT match IRQ.TX. */
	pending = readl(ps2->base + HARBOR_PS2_IRQ);
	if (!pending)
		return IRQ_NONE;
	status = readl(ps2->base + HARBOR_PS2_STATUS);

	if (pending & HARBOR_PS2_IRQ_RX)
		harbor_ps2_drain(ps2, true);

	/* Keep the send result bits until IRQ.TX comes with them. */
	clear = status & HARBOR_PS2_STATUS_ERRORS;
	if (!(pending & HARBOR_PS2_IRQ_TX))
		clear &= ~HARBOR_PS2_STATUS_TXEND;
	if (clear)
		writel(clear, ps2->base + HARBOR_PS2_STATUS);

	if (status & HARBOR_PS2_STATUS_RXOVF) {
		ps2->rx_overflows++;
		dev_warn_ratelimited(ps2->dev,
				     "rx fifo full, one or more bytes lost "
				     "(%lu interrupts with an overflow)\n",
				     ps2->rx_overflows);
	}

	if (pending & HARBOR_PS2_IRQ_TX) {
		writel(HARBOR_PS2_IRQ_TX, ps2->base + HARBOR_PS2_IRQ);
		if (status & HARBOR_PS2_STATUS_TXEND)
			tx_failed = true;
	}
	if (status & HARBOR_PS2_STATUS_TXREJECT)
		tx_failed = true;

	/* libps2 sees a failed send as a NAK and sends again. */
	if (tx_failed)
		serio_interrupt(ps2->serio, 0xfe, SERIO_TIMEOUT);

	return IRQ_HANDLED;
}

/* atkbd can call this from the irq handler, so it must not sleep. */
static int harbor_ps2_write(struct serio *serio, unsigned char byte)
{
	struct harbor_ps2 *ps2 = serio->port_data;
	u32 status;
	int ret;

	if (!READ_ONCE(ps2->open))
		return -ENODEV;

	ret = readl_poll_timeout_atomic(ps2->base + HARBOR_PS2_STATUS, status,
					!(status & HARBOR_PS2_STATUS_TXBUSY),
					10, HARBOR_PS2_TXBUSY_WAIT_US);
	if (ret)
		return ret;

	writel(byte, ps2->base + HARBOR_PS2_TXDATA);
	return 0;
}

static int harbor_ps2_open(struct serio *serio)
{
	struct harbor_ps2 *ps2 = serio->port_data;

	/* EN = 0 keeps the FIFO, so remove bytes from before the open. */
	harbor_ps2_drain(ps2, false);
	writel(HARBOR_PS2_STATUS_ERRORS, ps2->base + HARBOR_PS2_STATUS);
	writel(HARBOR_PS2_IRQ_TX, ps2->base + HARBOR_PS2_IRQ);

	writel(HARBOR_PS2_CTRL_EN | HARBOR_PS2_CTRL_RXIE |
		   HARBOR_PS2_CTRL_TXIE | HARBOR_PS2_CTRL_ERRIE,
	       ps2->base + HARBOR_PS2_CTRL);
	WRITE_ONCE(ps2->open, true);
	return 0;
}

static void harbor_ps2_close(struct serio *serio)
{
	struct harbor_ps2 *ps2 = serio->port_data;

	WRITE_ONCE(ps2->open, false);
	/* INHIBIT holds CLK low, so the device keeps its bytes. */
	writel(HARBOR_PS2_CTRL_INHIBIT, ps2->base + HARBOR_PS2_CTRL);
}

static void harbor_ps2_teardown(void *data)
{
	struct harbor_ps2 *ps2 = data;

	free_irq(ps2->irq, ps2);
	serio_unregister_port(ps2->serio);
	writel(0, ps2->base + HARBOR_PS2_CTRL);
}

static int harbor_ps2_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct harbor_ps2 *ps2;
	struct serio *serio;
	struct clk *clk;
	int ret;
	u32 id;

	ps2 = devm_kzalloc(dev, sizeof(*ps2), GFP_KERNEL);
	if (!ps2)
		return -ENOMEM;
	ps2->dev = dev;

	ps2->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(ps2->base))
		return PTR_ERR(ps2->base);

	clk = devm_clk_get_optional_enabled(dev, NULL);
	if (IS_ERR(clk))
		return dev_err_probe(dev, PTR_ERR(clk), "no clock\n");

	id = readl(ps2->base + HARBOR_PS2_ID);
	if ((id >> 8) != HARBOR_PS2_ID_BLOCK)
		return dev_err_probe(dev, -ENODEV, "bad id 0x%08x\n", id);
	if ((id & 0xff) != HARBOR_PS2_ID_VERSION)
		return dev_err_probe(dev, -ENODEV,
				     "register map version %u is not known\n",
				     id & 0xff);

	ps2->irq = platform_get_irq(pdev, 0);
	if (ps2->irq < 0)
		return ps2->irq;

	/* Hold the device until the open. */
	writel(HARBOR_PS2_CTRL_INHIBIT, ps2->base + HARBOR_PS2_CTRL);

	serio = kzalloc(sizeof(*serio), GFP_KERNEL);
	if (!serio)
		return -ENOMEM;

	serio->id.type = SERIO_8042;
	serio->write = harbor_ps2_write;
	serio->open = harbor_ps2_open;
	serio->close = harbor_ps2_close;
	serio->port_data = ps2;
	serio->dev.parent = dev;
	strscpy(serio->name, "harbor-ps2", sizeof(serio->name));
	snprintf(serio->phys, sizeof(serio->phys), "%s/serio0", dev_name(dev));
	ps2->serio = serio;

	/* The irq stays off until the port exists. */
	ret = request_irq(ps2->irq, harbor_ps2_irq, IRQF_NO_AUTOEN,
			  "harbor-ps2", ps2);
	if (ret) {
		kfree(serio);
		return ret;
	}

	platform_set_drvdata(pdev, ps2);
	serio_register_port(serio);
	enable_irq(ps2->irq);

	return devm_add_action_or_reset(dev, harbor_ps2_teardown, ps2);
}

static const struct of_device_id harbor_ps2_of_match[] = {
    {.compatible = "harbor,ps2"}, {}};
MODULE_DEVICE_TABLE(of, harbor_ps2_of_match);

static struct platform_driver harbor_ps2_driver = {
    .probe = harbor_ps2_probe,
    .driver =
	{
	    .name = "harbor-ps2",
	    .of_match_table = harbor_ps2_of_match,
	},
};
module_platform_driver(harbor_ps2_driver);

MODULE_AUTHOR("Lilith Semiconductor");
MODULE_DESCRIPTION("Harbor PS/2 host driver");
MODULE_LICENSE("GPL");
