// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Harbor power controller driver
 *
 * Reports the power key as KEY_POWER and shows the reset cause. Reboot and
 * power off go through SBI SRST, so this driver has no restart handler.
 *
 * Each register sits in its own 8-byte slot.
 *
 * Registers:
 *   0x00: CAPS         0x50: RESET_CAUSE (W1C)
 *   0x58: KEY_STATUS   0x60: IRQ_ENABLE
 */

#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/input.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/of.h>
#include <linux/property.h>
#include <linux/bits.h>

#define HARBOR_POWER_CAPS	  0x00
#define HARBOR_POWER_RESET_CAUSE  0x50
#define HARBOR_POWER_KEY_STATUS	  0x58
#define HARBOR_POWER_IRQ_ENABLE	  0x60

#define HARBOR_POWER_CAPS_KEY	  BIT(7)

#define HARBOR_POWER_KEY_PRESS_EV BIT(1)
#define HARBOR_POWER_KEY_REL_EV	  BIT(2)
#define HARBOR_POWER_KEY_EVENTS \
	(HARBOR_POWER_KEY_PRESS_EV | HARBOR_POWER_KEY_REL_EV)

struct harbor_power {
	void __iomem *base;
	struct input_dev *input;
};

static const char *const harbor_power_causes[] = {
    "por",	 "external",	"warm",	  "watchdog",
    "resume-s1", "resume-s3", "soft-off", "forced",
};

static irqreturn_t harbor_power_irq(int irq, void *data)
{
	struct harbor_power *hp = data;
	u32 status = readl(hp->base + HARBOR_POWER_KEY_STATUS);
	u32 events = status & HARBOR_POWER_KEY_EVENTS;

	if (!events)
		return IRQ_NONE;

	writel(events, hp->base + HARBOR_POWER_KEY_STATUS);

	if (events & HARBOR_POWER_KEY_PRESS_EV) {
		input_report_key(hp->input, KEY_POWER, 1);
		input_sync(hp->input);
	}
	if (events & HARBOR_POWER_KEY_REL_EV) {
		input_report_key(hp->input, KEY_POWER, 0);
		input_sync(hp->input);
	}

	return IRQ_HANDLED;
}

static ssize_t reset_cause_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct harbor_power *hp = dev_get_drvdata(dev);
	u32 cause = readl(hp->base + HARBOR_POWER_RESET_CAUSE) & 0xff;
	ssize_t len = 0;
	int i;

	for (i = 0; i < ARRAY_SIZE(harbor_power_causes); i++) {
		if (!(cause & BIT(i)))
			continue;
		len += sysfs_emit_at(buf, len, "%s%s", len ? " " : "",
				     harbor_power_causes[i]);
	}
	if (!len)
		len = sysfs_emit(buf, "unknown");

	return len + sysfs_emit_at(buf, len, "\n");
}
static DEVICE_ATTR_RO(reset_cause);

static ssize_t reset_cause_raw_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	struct harbor_power *hp = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%02x\n",
			  readl(hp->base + HARBOR_POWER_RESET_CAUSE) & 0xff);
}
static DEVICE_ATTR_RO(reset_cause_raw);

static struct attribute *harbor_power_attrs[] = {
    &dev_attr_reset_cause.attr,
    &dev_attr_reset_cause_raw.attr,
    NULL,
};
ATTRIBUTE_GROUPS(harbor_power);

static void harbor_power_irq_off(void *data)
{
	struct harbor_power *hp = data;

	writel(0, hp->base + HARBOR_POWER_IRQ_ENABLE);
}

static int harbor_power_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct harbor_power *hp;
	int irq, ret;

	hp = devm_kzalloc(dev, sizeof(*hp), GFP_KERNEL);
	if (!hp)
		return -ENOMEM;

	hp->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(hp->base))
		return PTR_ERR(hp->base);

	platform_set_drvdata(pdev, hp);

	if (!(readl(hp->base + HARBOR_POWER_CAPS) & HARBOR_POWER_CAPS_KEY))
		return 0;

	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	hp->input = devm_input_allocate_device(dev);
	if (!hp->input)
		return -ENOMEM;

	hp->input->name = "harbor-power-key";
	hp->input->phys = "harbor-power/input0";
	hp->input->id.bustype = BUS_HOST;
	input_set_capability(hp->input, EV_KEY, KEY_POWER);

	ret = input_register_device(hp->input);
	if (ret)
		return ret;

	/* Clear events from before the driver started. */
	writel(HARBOR_POWER_KEY_EVENTS, hp->base + HARBOR_POWER_KEY_STATUS);

	ret = devm_add_action_or_reset(dev, harbor_power_irq_off, hp);
	if (ret)
		return ret;

	ret = devm_request_irq(dev, irq, harbor_power_irq, 0, "harbor-power",
			       hp);
	if (ret)
		return ret;

	writel(HARBOR_POWER_KEY_EVENTS, hp->base + HARBOR_POWER_IRQ_ENABLE);
	return 0;
}

static const struct of_device_id harbor_power_of_match[] = {
    {.compatible = "harbor,power-controller"}, {}};
MODULE_DEVICE_TABLE(of, harbor_power_of_match);

static struct platform_driver harbor_power_driver = {
    .probe = harbor_power_probe,
    .driver =
	{
	    .name = "harbor-power",
	    .of_match_table = harbor_power_of_match,
	    .dev_groups = harbor_power_groups,
	},
};
module_platform_driver(harbor_power_driver);

MODULE_AUTHOR("Lilith Semiconductor");
MODULE_DESCRIPTION("Harbor power key and reset cause driver");
MODULE_LICENSE("GPL");
