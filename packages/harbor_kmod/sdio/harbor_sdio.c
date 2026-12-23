// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Harbor SD/SDIO/eMMC host controller driver
 *
 * The controller is Harbor's own (lib/src/peripherals/sdio.dart). It is NOT the
 * SD Host Controller Standard (SDHCI) register map, so it does not bind to
 * sdhci-pltfm. Each register sits in its own 8-byte slot: the controller sits
 * on a byte-addressed fabric that decodes byte-offset >> 3, like every other
 * Harbor peripheral. 4-byte spacing aliases every register onto its neighbour.
 *
 *   0x00 CTRL, 0x08 STATUS, 0x10 CLK_DIV, 0x18 CMD, 0x20 CMD_ARG,
 *   0x28 RESP0, 0x30 RESP1, 0x38 RESP2, 0x40 RESP3, 0x48 DATA,
 *   0x50 BLK_SIZE, 0x58 BLK_COUNT, 0x60 INT_STATUS, 0x68 INT_ENABLE,
 *   0x70 ADMA_ADDR
 *
 * Data moves through the ADMA descriptor engine, never the DATA register. The
 * DATA path is a single-word holding register with no flow control on the CPU
 * side, so it cannot keep up with the card at the transfer clock. The ADMA
 * engine gates the SD clock while a word waits, so it is the only correct path
 * for a block transfer.
 *
 * The controller holds STATUS.BUSY from the command until the end of the data
 * phase, so one wait covers the whole request. The MMC core calls ->request
 * from a context that may sleep (the block queue sets BLK_MQ_F_BLOCKING). With
 * an interrupt, ->request sleeps until the interrupt of the last event, then
 * reads STATUS.BUSY. Without one, it polls STATUS.BUSY with a sleep between
 * reads.
 */

#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/property.h>
#include <linux/mmc/host.h>
#include <linux/mmc/slot-gpio.h>
#include <linux/mmc/mmc.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/interrupt.h>
#include <linux/completion.h>
#include <linux/spinlock.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/of.h>
#include <linux/clk.h>
#include <linux/dma-mapping.h>
#include <linux/scatterlist.h>
#include <linux/debugfs.h>
#include <linux/seq_file.h>

#define HARBOR_SD_CTRL	     0x00
#define HARBOR_SD_STATUS     0x08
#define HARBOR_SD_CLK_DIV    0x10
#define HARBOR_SD_CMD	     0x18
#define HARBOR_SD_CMD_ARG    0x20
#define HARBOR_SD_RESP(n)    (0x28 + (n) * 8)
#define HARBOR_SD_DATA	     0x48
#define HARBOR_SD_BLK_SIZE   0x50
#define HARBOR_SD_BLK_COUNT  0x58
#define HARBOR_SD_INT_STATUS 0x60
#define HARBOR_SD_INT_ENABLE 0x68
#define HARBOR_SD_ADMA_ADDR  0x70
#define HARBOR_SD_DATA_TMO_REG 0x78
#define HARBOR_SD_ADMA_ERR   0x80
#define HARBOR_SD_ADMA_ERR_ADDR 0x88
#define HARBOR_SD_DIAG	     0x90

#define HARBOR_SD_CTRL_ENABLE	   BIT(0)
#define HARBOR_SD_CTRL_WIDTH_SHIFT 4
#define HARBOR_SD_CTRL_WIDTH_1	   0
#define HARBOR_SD_CTRL_WIDTH_4	   1
#define HARBOR_SD_CTRL_WIDTH_8	   2
#define HARBOR_SD_CTRL_SAMPLE_FALL BIT(8)
#define HARBOR_SD_CTRL_DAT_RESET   BIT(9)

#define HARBOR_SD_ST_CARD_DETECT BIT(0)
#define HARBOR_SD_ST_BUSY	 BIT(8)
#define HARBOR_SD_ST_DATA_VALID	 BIT(9)

/*
 * CMD: [5:0] index, [7:6] response type, [8] data, [9] read, [10] ADMA,
 * [11] ADMA_ADDR is a descriptor table, [12] the response has no CRC7,
 * [13] the response does not echo the index.
 */
#define HARBOR_SD_CMD_INDEX	 GENMASK(5, 0)
#define HARBOR_SD_CMD_RESP_SHIFT 6
#define HARBOR_SD_CMD_RESP_NONE	 0
#define HARBOR_SD_CMD_RESP_SHORT 1
#define HARBOR_SD_CMD_RESP_LONG	 2
#define HARBOR_SD_CMD_RESP_BUSY	 3
#define HARBOR_SD_CMD_DATA	 BIT(8)
#define HARBOR_SD_CMD_READ	 BIT(9)
#define HARBOR_SD_CMD_DMA	 BIT(10)
#define HARBOR_SD_CMD_TABLE	 BIT(11)
#define HARBOR_SD_CMD_NO_CRC	 BIT(12)
#define HARBOR_SD_CMD_NO_INDEX	 BIT(13)

/* INT_STATUS, write-1-to-clear. */
#define HARBOR_SD_INT_CMD_DONE	  BIT(0)
#define HARBOR_SD_INT_DATA_DONE	  BIT(1)
#define HARBOR_SD_INT_DATA_REQ	  BIT(2)
#define HARBOR_SD_INT_DATA_CRC	  BIT(3)
#define HARBOR_SD_INT_CMD_TIMEOUT BIT(4)
#define HARBOR_SD_INT_WRITE_ERR	  BIT(5)
#define HARBOR_SD_INT_RX_OVERRUN  BIT(6)
#define HARBOR_SD_INT_ADMA_ERR	  BIT(7)
#define HARBOR_SD_INT_DATA_TMO	  BIT(8)
#define HARBOR_SD_INT_RESP_CRC	  BIT(9)
#define HARBOR_SD_INT_RESP_END	  BIT(10)
#define HARBOR_SD_INT_RESP_INDEX  BIT(11)
#define HARBOR_SD_INT_RESP_ERR                                                 \
	(HARBOR_SD_INT_RESP_CRC | HARBOR_SD_INT_RESP_END |                     \
	 HARBOR_SD_INT_RESP_INDEX)
#define HARBOR_SD_INT_ALL	  GENMASK(11, 0)

/*
 * The interrupts that end the wait. A data CRC error or a data timeout is
 * always followed by data done or an ADMA error, so they do not wake the wait.
 * The end of the busy of an R1b response sets no bit, so cmd-done is followed
 * by a poll of STATUS.BUSY.
 */
#define HARBOR_SD_WAKE_CMD                                                     \
	(HARBOR_SD_INT_CMD_DONE | HARBOR_SD_INT_CMD_TIMEOUT |                  \
	 HARBOR_SD_INT_RESP_ERR)
#define HARBOR_SD_WAKE_DATA                                                    \
	(HARBOR_SD_INT_DATA_DONE | HARBOR_SD_INT_ADMA_ERR |                    \
	 HARBOR_SD_INT_CMD_TIMEOUT | HARBOR_SD_INT_RESP_ERR)

/*
 * ADMA descriptor: two 32-bit words, [buffer address], [byte length in [15:0],
 * end flag in [31]]. The engine walks the table until it retires a descriptor
 * with the end flag set. It moves whole 32-bit words, so both the address and
 * the length must be 4-byte multiples, and the length field is 16 bits wide.
 */
struct harbor_sd_desc {
	__le32 addr;
	__le32 ctrl;
} __packed;

#define HARBOR_SD_DESC_END     BIT(31)
#define HARBOR_SD_DESC_MAX_LEN 65532u /* largest 4-byte multiple under 64K */
#define HARBOR_SD_MAX_SEGS     128

/* BLK_SIZE is 12 bits and BLK_COUNT is 16. */
#define HARBOR_SD_MAX_BLK_SIZE	2048
#define HARBOR_SD_MAX_BLK_COUNT 65535

/* A command without a data phase answers inside the response window. */
#define HARBOR_SD_CMD_TIMEOUT_US 100000
/* A data phase includes the card's programming time on a write. */
#define HARBOR_SD_DATA_TIMEOUT_US 5000000
/* No data transfer or busy wait is allowed to hold the host for longer. */
#define HARBOR_SD_MAX_WAIT_US	  60000000
/*
 * A command without data ends in about 250 SD clocks, 10 us at 25 MHz. That is
 * less than an interrupt costs, so spin for it first.
 */
#define HARBOR_SD_CMD_SPIN_US	  20

/* CLK_DIV counts full SD periods, so the divider is freq/(2*rate) - 1. */
#define HARBOR_SD_CLK_DIV_MAX 65535

/* DATA_TIMEOUT counts SD clocks in 24 bits. */
#define HARBOR_SD_DATA_TMO_MAX GENMASK(23, 0)

/* Above this SD clock, half a period does not cover the read round trip. */
#define HARBOR_SD_EDGE_HZ 12500000

struct harbor_sd {
	void __iomem *base;
	struct mmc_host *mmc;
	struct device *dev;
	unsigned int clk_freq;
	unsigned int sd_hz;	     /* the SD clock in force */
	u32 ctrl;		     /* the CTRL value in force */
	u32 ctrl_fixed;		     /* CTRL bits the driver leaves as found */
	struct harbor_sd_desc *desc; /* descriptor table (coherent) */
	dma_addr_t desc_dma;
	struct dentry *dbg;
	int irq;		/* 0 when the driver polls */
	spinlock_t lock;	/* protects ist and wake */
	u32 ist;		/* INT_STATUS bits that the handler cleared */
	u32 wake;		/* the INT_ENABLE value in force */
	struct completion done;
};

static void harbor_sd_write_ctrl(struct harbor_sd *hs, u32 ctrl)
{
	hs->ctrl = ctrl | hs->ctrl_fixed;
	writel(hs->ctrl, hs->base + HARBOR_SD_CTRL);
}

static void harbor_sd_set_clock(struct harbor_sd *hs, unsigned int hz)
{
	unsigned int half;
	u32 div;

	if (!hz || !hs->clk_freq)
		return;

	half = hs->clk_freq / (2 * hz);
	div = half > 0 ? half - 1 : 0;
	if (div > HARBOR_SD_CLK_DIV_MAX)
		div = HARBOR_SD_CLK_DIV_MAX;
	writel(div, hs->base + HARBOR_SD_CLK_DIV);
	hs->sd_hz = hs->clk_freq / (2 * (div + 1));
}

/*
 * A Default Speed card launches DAT on the falling SD clock edge. A High Speed
 * or UHS card launches DAT on the rising edge. The host samples on the edge
 * opposite to the launch edge. At 12.5 MHz or less, half a period covers the
 * round trip on the two edges, so legacy timing keeps the rise sample of the
 * reset value.
 */
static bool harbor_sd_sample_fall(struct harbor_sd *hs, struct mmc_ios *ios)
{
	return ios->timing == MMC_TIMING_LEGACY && hs->sd_hz > HARBOR_SD_EDGE_HZ;
}

static void harbor_sd_set_ios(struct mmc_host *mmc, struct mmc_ios *ios)
{
	struct harbor_sd *hs = mmc_priv(mmc);
	u32 width, edge = 0;

	if (ios->power_mode == MMC_POWER_OFF || !ios->clock) {
		/* Clearing CTRL.ENABLE gates the SD clock at the pad. */
		harbor_sd_write_ctrl(hs, hs->ctrl & ~HARBOR_SD_CTRL_ENABLE);
		return;
	}

	harbor_sd_set_clock(hs, ios->clock);

	switch (ios->bus_width) {
	case MMC_BUS_WIDTH_8:
		width = HARBOR_SD_CTRL_WIDTH_8;
		break;
	case MMC_BUS_WIDTH_4:
		width = HARBOR_SD_CTRL_WIDTH_4;
		break;
	default:
		width = HARBOR_SD_CTRL_WIDTH_1;
		break;
	}

	if (harbor_sd_sample_fall(hs, ios))
		edge = HARBOR_SD_CTRL_SAMPLE_FALL;
	else if ((hs->ctrl_fixed & HARBOR_SD_CTRL_SAMPLE_FALL) &&
		 hs->sd_hz > HARBOR_SD_EDGE_HZ)
		dev_warn_once(hs->dev,
			      "the build fixes the fall sample, timing %u at %u Hz needs the rise sample\n",
			      ios->timing, hs->sd_hz);

	/*
	 * The controller clamps the selection to the width it was built with,
	 * so a card negotiated wider than the hardware still lands on the
	 * hardware maximum rather than sampling absent lanes.
	 */
	harbor_sd_write_ctrl(hs, HARBOR_SD_CTRL_ENABLE | edge |
				     (width << HARBOR_SD_CTRL_WIDTH_SHIFT));
}

static int harbor_sd_get_cd(struct mmc_host *mmc)
{
	struct harbor_sd *hs = mmc_priv(mmc);
	int cd;

	/* A fixed or broken switch always reports a card. */
	if (mmc->caps & MMC_CAP_NONREMOVABLE)
		return 1;
	cd = mmc_gpio_get_cd(mmc);
	if (cd >= 0)
		return cd;
	if (mmc->caps & MMC_CAP_NEEDS_POLL)
		return 1;

	return !!(readl(hs->base + HARBOR_SD_STATUS) &
		  HARBOR_SD_ST_CARD_DETECT);
}

static u32 harbor_sd_resp_type(struct mmc_command *cmd)
{
	if (!(cmd->flags & MMC_RSP_PRESENT))
		return HARBOR_SD_CMD_RESP_NONE;
	if (cmd->flags & MMC_RSP_136)
		return HARBOR_SD_CMD_RESP_LONG;
	if (cmd->flags & MMC_RSP_BUSY)
		return HARBOR_SD_CMD_RESP_BUSY;
	return HARBOR_SD_CMD_RESP_SHORT;
}

/*
 * Read the captured response. RESP0 holds bits [31:0] of the frame payload and
 * RESP3 holds [127:96], while the MMC core wants resp[0] to be the most
 * significant word, so the long form reverses. A long response keeps the CRC7
 * in its low byte, which is the alignment mmc_decode_csd() expects, so no shift
 * is needed.
 */
static void harbor_sd_read_response(struct harbor_sd *hs,
				    struct mmc_command *cmd)
{
	if (!(cmd->flags & MMC_RSP_PRESENT))
		return;

	if (cmd->flags & MMC_RSP_136) {
		cmd->resp[0] = readl(hs->base + HARBOR_SD_RESP(3));
		cmd->resp[1] = readl(hs->base + HARBOR_SD_RESP(2));
		cmd->resp[2] = readl(hs->base + HARBOR_SD_RESP(1));
		cmd->resp[3] = readl(hs->base + HARBOR_SD_RESP(0));
	} else {
		cmd->resp[0] = readl(hs->base + HARBOR_SD_RESP(0));
	}
}

/*
 * Build the descriptor table from the mapped scatterlist. Every segment must be
 * 4-byte aligned in both address and length, and no longer than the 16-bit
 * length field. Reject anything else rather than truncating the transfer, which
 * would silently return short data.
 */
static int harbor_sd_build_desc(struct harbor_sd *hs, struct mmc_data *data)
{
	struct scatterlist *sg;
	int i;

	if (data->sg_len > HARBOR_SD_MAX_SEGS)
		return -EINVAL;

	for_each_sg(data->sg, sg, data->sg_len, i)
	{
		dma_addr_t addr = sg_dma_address(sg);
		unsigned int len = sg_dma_len(sg);

		if ((addr | len) & 0x3)
			return -EINVAL;
		if (len == 0 || len > HARBOR_SD_DESC_MAX_LEN)
			return -EINVAL;
		if (upper_32_bits(addr))
			return -EINVAL;

		hs->desc[i].addr = cpu_to_le32(lower_32_bits(addr));
		hs->desc[i].ctrl = cpu_to_le32(len);
	}

	/* The engine stops on the descriptor carrying the end flag. */
	hs->desc[data->sg_len - 1].ctrl |= cpu_to_le32(HARBOR_SD_DESC_END);
	return 0;
}

/*
 * Stop the data engine and wait for the memory accesses already sent. A
 * failed transfer leaves the engine and the DAT pads in whatever state the
 * error found them.
 */
static int harbor_sd_dat_reset(struct harbor_sd *hs)
{
	u32 sts;
	int ret;

	writel(hs->ctrl | HARBOR_SD_CTRL_DAT_RESET, hs->base + HARBOR_SD_CTRL);
	ret = readl_poll_timeout(hs->base + HARBOR_SD_STATUS, sts,
				 !(sts & HARBOR_SD_ST_BUSY), 10,
				 HARBOR_SD_CMD_TIMEOUT_US);
	if (ret)
		dev_warn(hs->dev, "the data engine did not stop after a reset\n");

	return ret;
}

static irqreturn_t harbor_sd_irq(int irq, void *dev_id)
{
	struct harbor_sd *hs = dev_id;
	u32 ist;

	spin_lock(&hs->lock);
	ist = readl(hs->base + HARBOR_SD_INT_STATUS);
	if (!(ist & hs->wake)) {
		spin_unlock(&hs->lock);
		return IRQ_NONE;
	}
	writel(ist, hs->base + HARBOR_SD_INT_STATUS);
	hs->ist |= ist;
	spin_unlock(&hs->lock);

	complete(&hs->done);
	return IRQ_HANDLED;
}

static void harbor_sd_set_wake(struct harbor_sd *hs, u32 wake)
{
	spin_lock_irq(&hs->lock);
	hs->wake = wake;
	writel(wake, hs->base + HARBOR_SD_INT_ENABLE);
	spin_unlock_irq(&hs->lock);
}

/*
 * Wait for STATUS.BUSY to clear. The interrupt is enabled only for the sleep,
 * so a command that the spin sees end takes no interrupt. The interrupt is a
 * level, so a bit that sets before INT_ENABLE is written still raises it.
 */
static int harbor_sd_wait(struct harbor_sd *hs, u32 wake, u64 timeout_us)
{
	ktime_t deadline = ktime_add_us(ktime_get(), timeout_us);
	s64 left;
	u32 sts;

	if (!hs->irq)
		return readl_poll_timeout(hs->base + HARBOR_SD_STATUS, sts,
					  !(sts & HARBOR_SD_ST_BUSY), 10,
					  timeout_us);

	if (wake == HARBOR_SD_WAKE_CMD &&
	    !readl_poll_timeout_atomic(hs->base + HARBOR_SD_STATUS, sts,
				       !(sts & HARBOR_SD_ST_BUSY), 1,
				       HARBOR_SD_CMD_SPIN_US))
		return 0;

	harbor_sd_set_wake(hs, wake);
	wait_for_completion_timeout(&hs->done, usecs_to_jiffies(timeout_us));
	harbor_sd_set_wake(hs, 0);

	/*
	 * After the interrupt, BUSY can stay set for the busy of an R1b, for
	 * the rest of a transfer that had an ADMA error, or for an ADMA access
	 * still in flight.
	 */
	left = ktime_us_delta(deadline, ktime_get());
	if (left <= 0)
		return (readl(hs->base + HARBOR_SD_STATUS) & HARBOR_SD_ST_BUSY) ?
			       -ETIMEDOUT :
			       0;
	return readl_poll_timeout(hs->base + HARBOR_SD_STATUS, sts,
				  !(sts & HARBOR_SD_ST_BUSY), 10, left);
}

/* The SD clocks a read waits for a block start bit. */
static u32 harbor_sd_data_timeout(struct harbor_sd *hs, struct mmc_data *data)
{
	u64 clks = DIV_ROUND_UP_ULL((u64)data->timeout_ns * hs->sd_hz,
				    NSEC_PER_SEC) +
		   data->timeout_clks;

	if (!clks || clks > HARBOR_SD_DATA_TMO_MAX)
		return HARBOR_SD_DATA_TMO_MAX;
	return clks;
}

/* Issue one command, and its data phase when it has one. */
static void harbor_sd_run_cmd(struct harbor_sd *hs, struct mmc_command *cmd,
			      struct mmc_data *data)
{
	u64 timeout_us;
	u32 val, ist;
	int ret;

	val = (cmd->opcode & HARBOR_SD_CMD_INDEX) |
	      (harbor_sd_resp_type(cmd) << HARBOR_SD_CMD_RESP_SHIFT);
	if (!(cmd->flags & MMC_RSP_CRC))
		val |= HARBOR_SD_CMD_NO_CRC;
	if (!(cmd->flags & MMC_RSP_OPCODE))
		val |= HARBOR_SD_CMD_NO_INDEX;

	if (data) {
		val |= HARBOR_SD_CMD_DATA | HARBOR_SD_CMD_DMA |
		       HARBOR_SD_CMD_TABLE;
		if (data->flags & MMC_DATA_READ)
			val |= HARBOR_SD_CMD_READ;

		writel(data->blksz, hs->base + HARBOR_SD_BLK_SIZE);
		writel(data->blocks, hs->base + HARBOR_SD_BLK_COUNT);
		writel(lower_32_bits(hs->desc_dma),
		       hs->base + HARBOR_SD_ADMA_ADDR);
		writel(harbor_sd_data_timeout(hs, data),
		       hs->base + HARBOR_SD_DATA_TMO_REG);
		/*
		 * The card timeout is for one block, and the engine ends a block
		 * with its own busy limit. Allow each block its full time.
		 */
		timeout_us = HARBOR_SD_DATA_TIMEOUT_US;
		if (data->timeout_ns) {
			u64 per_block = div_u64(data->timeout_ns, 1000);

			timeout_us = max_t(u64, timeout_us,
					   per_block * data->blocks);
		}
	} else {
		timeout_us = HARBOR_SD_CMD_TIMEOUT_US;
		if (cmd->flags & MMC_RSP_BUSY)
			timeout_us += (cmd->busy_timeout ? cmd->busy_timeout :
							   10000) *
				      1000ull;
	}
	timeout_us = min_t(u64, timeout_us, HARBOR_SD_MAX_WAIT_US);

	/*
	 * Clear the latched status first. Without this the timeout and error
	 * checks below would report a previous command's result.
	 */
	spin_lock_irq(&hs->lock);
	hs->ist = 0;
	writel(HARBOR_SD_INT_ALL, hs->base + HARBOR_SD_INT_STATUS);
	spin_unlock_irq(&hs->lock);
	reinit_completion(&hs->done);

	writel(cmd->arg, hs->base + HARBOR_SD_CMD_ARG);
	writel(val, hs->base + HARBOR_SD_CMD);

	/* BUSY covers the command and, when present, the whole data phase. */
	ret = harbor_sd_wait(hs, data ? HARBOR_SD_WAKE_DATA : HARBOR_SD_WAKE_CMD,
			     timeout_us);
	if (ret) {
		cmd->error = -ETIMEDOUT;
		if (data)
			data->error = -ETIMEDOUT;
		harbor_sd_dat_reset(hs);
		return;
	}

	spin_lock_irq(&hs->lock);
	ist = readl(hs->base + HARBOR_SD_INT_STATUS) | hs->ist;
	writel(HARBOR_SD_INT_ALL, hs->base + HARBOR_SD_INT_STATUS);
	hs->ist = 0;
	spin_unlock_irq(&hs->lock);

	if (ist & HARBOR_SD_INT_CMD_TIMEOUT) {
		cmd->error = -ETIMEDOUT;
		if (data)
			data->error = -ETIMEDOUT;
		harbor_sd_dat_reset(hs);
		return;
	}

	if (ist & HARBOR_SD_INT_RESP_ERR) {
		cmd->error = -EILSEQ;
		if (data)
			data->error = -EILSEQ;
		harbor_sd_dat_reset(hs);
		return;
	}

	harbor_sd_read_response(hs, cmd);

	if (!data)
		return;

	if (ist & HARBOR_SD_INT_DATA_TMO)
		data->error = -ETIMEDOUT;
	else if (ist & HARBOR_SD_INT_ADMA_ERR)
		data->error = -EIO;
	else if (!(ist & HARBOR_SD_INT_DATA_DONE))
		data->error = -ETIMEDOUT;
	else if (ist & HARBOR_SD_INT_DATA_CRC)
		data->error = -EILSEQ;
	else if (ist & HARBOR_SD_INT_WRITE_ERR)
		data->error = -EIO;
	else
		data->bytes_xfered = data->blocks * data->blksz;

	if (data->error) {
		dev_warn_ratelimited(hs->dev,
				     "CMD%u data error %d: INT_STATUS 0x%08x DIAG 0x%08x\n",
				     cmd->opcode, data->error, ist,
				     readl(hs->base + HARBOR_SD_DIAG));
		harbor_sd_dat_reset(hs);
	}
}

static void harbor_sd_request(struct mmc_host *mmc, struct mmc_request *mrq)
{
	struct harbor_sd *hs = mmc_priv(mmc);
	struct mmc_data *data = mrq->data;
	enum dma_data_direction dir = DMA_NONE;
	int sg_cnt = 0;

	if (data) {
		if (data->blksz > HARBOR_SD_MAX_BLK_SIZE ||
		    data->blocks > HARBOR_SD_MAX_BLK_COUNT) {
			data->error = -EINVAL;
			goto done;
		}

		dir = (data->flags & MMC_DATA_READ) ? DMA_FROM_DEVICE
						    : DMA_TO_DEVICE;
		sg_cnt = dma_map_sg(hs->dev, data->sg, data->sg_len, dir);
		if (!sg_cnt) {
			data->error = -ENOMEM;
			goto done;
		}

		data->error = harbor_sd_build_desc(hs, data);
		if (data->error) {
			dma_unmap_sg(hs->dev, data->sg, data->sg_len, dir);
			goto done;
		}
	}

	harbor_sd_run_cmd(hs, mrq->cmd, data);

	if (data)
		dma_unmap_sg(hs->dev, data->sg, data->sg_len, dir);

	/*
	 * An open-ended multi-block transfer needs its stop command, and so
	 * does a failed one: the card is still streaming otherwise.
	 */
	if (mrq->stop)
		harbor_sd_run_cmd(hs, mrq->stop, NULL);

done:
	mmc_request_done(mmc, mrq);
}

static const struct mmc_host_ops harbor_sd_ops = {
    .request = harbor_sd_request,
    .set_ios = harbor_sd_set_ios,
    .get_cd = harbor_sd_get_cd,
};

/*
 * Reading DATA pops the PIO holding register, so the dump skips it. The slots
 * sit 8 bytes apart.
 */
static const struct {
	unsigned int off;
	const char *name;
} harbor_sd_regs[] = {
    {HARBOR_SD_CTRL, "CTRL"},
    {HARBOR_SD_STATUS, "STATUS"},
    {HARBOR_SD_CLK_DIV, "CLK_DIV"},
    {HARBOR_SD_CMD, "CMD"},
    {HARBOR_SD_CMD_ARG, "CMD_ARG"},
    {HARBOR_SD_RESP(0), "RESP0"},
    {HARBOR_SD_RESP(1), "RESP1"},
    {HARBOR_SD_RESP(2), "RESP2"},
    {HARBOR_SD_RESP(3), "RESP3"},
    {HARBOR_SD_DATA, "DATA"},
    {HARBOR_SD_BLK_SIZE, "BLK_SIZE"},
    {HARBOR_SD_BLK_COUNT, "BLK_COUNT"},
    {HARBOR_SD_INT_STATUS, "INT_STATUS"},
    {HARBOR_SD_INT_ENABLE, "INT_ENABLE"},
    {HARBOR_SD_ADMA_ADDR, "ADMA_ADDR"},
    {HARBOR_SD_DATA_TMO_REG, "DATA_TIMEOUT"},
    {HARBOR_SD_ADMA_ERR, "ADMA_ERR"},
    {HARBOR_SD_ADMA_ERR_ADDR, "ADMA_ERR_ADDR"},
    {HARBOR_SD_DIAG, "DIAG"},
};

static struct dentry *harbor_sd_debugfs;

static int harbor_sd_regs_show(struct seq_file *s, void *unused)
{
	struct harbor_sd *hs = s->private;
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(harbor_sd_regs); i++) {
		unsigned int off = harbor_sd_regs[i].off;

		if (off == HARBOR_SD_DATA)
			seq_printf(s, "0x%02x %-13s (not read)\n", off,
				   harbor_sd_regs[i].name);
		else
			seq_printf(s, "0x%02x %-13s 0x%08x\n", off,
				   harbor_sd_regs[i].name,
				   readl(hs->base + off));
	}

	return 0;
}
DEFINE_SHOW_ATTRIBUTE(harbor_sd_regs);

static int harbor_sd_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct harbor_sd *hs;
	struct mmc_host *mmc;
	struct clk *clk;
	u32 busy_clocks;
	int ret;

	mmc = mmc_alloc_host(sizeof(*hs), dev);
	if (!mmc)
		return -ENOMEM;

	hs = mmc_priv(mmc);
	hs->mmc = mmc;
	hs->dev = dev;

	hs->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(hs->base)) {
		ret = PTR_ERR(hs->base);
		goto err_free_host;
	}

	/*
	 * A build can fix the sample edge to the fall. Then CTRL[8] stays 1
	 * after a write of 0, and every later CTRL write carries it along.
	 * Firmware can leave CTRL[8] set on a build that does not fix it.
	 */
	writel(readl(hs->base + HARBOR_SD_CTRL) & ~HARBOR_SD_CTRL_SAMPLE_FALL,
	       hs->base + HARBOR_SD_CTRL);
	hs->ctrl_fixed = readl(hs->base + HARBOR_SD_CTRL) &
			 HARBOR_SD_CTRL_SAMPLE_FALL;

	/*
	 * The controller input clock. Harbor's device tree states the rate
	 * directly in `clock-frequency` rather than through a clock provider, so
	 * take that first and fall back to a `clocks` phandle. Without a rate
	 * there is no way to pick a divider, so refuse to probe.
	 */
	clk = devm_clk_get_optional_enabled(dev, NULL);
	if (IS_ERR(clk)) {
		ret = PTR_ERR(clk);
		goto err_free_host;
	}
	if (device_property_read_u32(dev, "clock-frequency", &hs->clk_freq))
		hs->clk_freq = clk ? clk_get_rate(clk) : 0;
	if (!hs->clk_freq) {
		dev_err(
		    dev,
		    "no controller clock rate, cannot derive the SD clock\n");
		ret = -EINVAL;
		goto err_free_host;
	}

	/* The ADMA engine drives 32-bit addresses. */
	ret = dma_set_mask_and_coherent(dev, DMA_BIT_MASK(32));
	if (ret) {
		dev_err(dev, "no 32-bit DMA mask: %d\n", ret);
		goto err_free_host;
	}

	hs->desc =
	    dma_alloc_coherent(dev, HARBOR_SD_MAX_SEGS * sizeof(*hs->desc),
			       &hs->desc_dma, GFP_KERNEL);
	if (!hs->desc) {
		ret = -ENOMEM;
		goto err_free_host;
	}

	mmc->ops = &harbor_sd_ops;
	mmc->ocr_avail = MMC_VDD_32_33 | MMC_VDD_33_34;
	mmc->caps |= MMC_CAP_SD_HIGHSPEED | MMC_CAP_MMC_HIGHSPEED;

	/* The slowest and fastest SD clocks CLK_DIV can produce. */
	mmc->f_min = hs->clk_freq / (2 * (HARBOR_SD_CLK_DIV_MAX + 1));
	mmc->f_max = hs->clk_freq / 2;

	/*
	 * bus-width, max-frequency, non-removable, broken-cd and the rest come
	 * from the firmware node. This may lower f_max, never raise it past what
	 * the divider can make.
	 */
	ret = mmc_of_parse(mmc);
	if (ret)
		goto err_free_dma;

	/*
	 * Belt and braces on the data-bus width. mmc_of_parse() reads generic
	 * device properties, so it covers an ACPI _DSD as well as a DT node, but
	 * that has not been confirmed on every kernel this driver is built
	 * against. Losing bus-width is not a probe failure, it silently drops the
	 * card to one lane and quarters the throughput, which is expensive on the
	 * boot path. Re-read it and fill in the caps if they came back empty; a
	 * cap already set by mmc_of_parse is left alone.
	 */
	if (!(mmc->caps & (MMC_CAP_4_BIT_DATA | MMC_CAP_8_BIT_DATA))) {
		u32 bus_width;

		if (!device_property_read_u32(dev, "bus-width", &bus_width)) {
			if (bus_width == 8)
				mmc->caps |=
				    MMC_CAP_8_BIT_DATA | MMC_CAP_4_BIT_DATA;
			else if (bus_width == 4)
				mmc->caps |= MMC_CAP_4_BIT_DATA;
			else if (bus_width != 1)
				dev_warn(dev, "ignoring bus-width %u\n",
					 bus_width);
		}
	}

	/*
	 * `max-frequency` states what the card slot is rated for, which can be
	 * above what CLK_DIV can make. Clamp, so the negotiated mode matches the
	 * clock the card actually gets.
	 */
	mmc->f_max = min(mmc->f_max, hs->clk_freq / 2);

	/*
	 * A High Speed card launches DAT on the rising edge, so a fixed fall
	 * sample has no margin for it above 12.5 MHz. A Default Speed card
	 * launches on the falling edge, so the fall sample is correct for it.
	 */
	if ((hs->ctrl_fixed & HARBOR_SD_CTRL_SAMPLE_FALL) &&
	    mmc->f_max > HARBOR_SD_EDGE_HZ) {
		mmc->caps &= ~MMC_CAP_SD_HIGHSPEED;
		dev_info(dev,
			 "the build fixes the fall sample, SD cards stay in Default Speed\n");
	}

	/*
	 * The engine holds a command with busy until DAT0 is high again, and
	 * gives up after the number of SD clocks that the firmware node states.
	 * At the fastest clock that is the shortest time it waits.
	 */
	if (!device_property_read_u32(dev, "harbor,busy-timeout-clocks",
				      &busy_clocks) &&
	    busy_clocks) {
		mmc->caps |= MMC_CAP_WAIT_WHILE_BUSY;
		mmc->max_busy_timeout = div64_u64((u64)busy_clocks * 1000,
						  max(mmc->f_max, 1u));
	}

	mmc->max_blk_size = HARBOR_SD_MAX_BLK_SIZE;
	mmc->max_blk_count = HARBOR_SD_MAX_BLK_COUNT;
	mmc->max_segs = HARBOR_SD_MAX_SEGS;
	mmc->max_seg_size = HARBOR_SD_DESC_MAX_LEN;
	mmc->max_req_size = min_t(
	    unsigned int,
	    (unsigned int)HARBOR_SD_MAX_SEGS *HARBOR_SD_DESC_MAX_LEN,
	    (unsigned int)HARBOR_SD_MAX_BLK_SIZE *HARBOR_SD_MAX_BLK_COUNT);

	/* A request enables the interrupt only while it sleeps. */
	writel(0, hs->base + HARBOR_SD_INT_ENABLE);
	writel(HARBOR_SD_INT_ALL, hs->base + HARBOR_SD_INT_STATUS);
	harbor_sd_write_ctrl(hs, HARBOR_SD_CTRL_ENABLE);

	spin_lock_init(&hs->lock);
	init_completion(&hs->done);

	/* Without an interrupt the driver polls. */
	hs->irq = platform_get_irq_optional(pdev, 0);
	if (hs->irq == -ENXIO) {
		hs->irq = 0;
	} else if (hs->irq < 0) {
		ret = hs->irq;
		goto err_free_dma;
	} else {
		ret = request_irq(hs->irq, harbor_sd_irq, 0, dev_name(dev), hs);
		if (ret) {
			dev_err(dev, "cannot request irq %d: %d\n", hs->irq, ret);
			goto err_free_dma;
		}
	}

	platform_set_drvdata(pdev, hs);

	ret = mmc_add_host(mmc);
	if (ret)
		goto err_free_irq;

	hs->dbg = debugfs_create_dir(dev_name(dev), harbor_sd_debugfs);
	debugfs_create_file("regs", 0444, hs->dbg, hs, &harbor_sd_regs_fops);

	return 0;

err_free_irq:
	if (hs->irq)
		free_irq(hs->irq, hs);
err_free_dma:
	dma_free_coherent(dev, HARBOR_SD_MAX_SEGS * sizeof(*hs->desc), hs->desc,
			  hs->desc_dma);
err_free_host:
	mmc_free_host(mmc);
	return ret;
}

static void harbor_sd_remove(struct platform_device *pdev)
{
	struct harbor_sd *hs = platform_get_drvdata(pdev);

	debugfs_remove_recursive(hs->dbg);
	mmc_remove_host(hs->mmc);
	if (hs->irq)
		free_irq(hs->irq, hs);
	harbor_sd_write_ctrl(hs, 0);
	dma_free_coherent(hs->dev, HARBOR_SD_MAX_SEGS * sizeof(*hs->desc),
			  hs->desc, hs->desc_dma);
	mmc_free_host(hs->mmc);
}

static const struct of_device_id harbor_sd_of_match[] = {
    {.compatible = "harbor,sdio"},
    /* The names the hardware description emits today. */
    {.compatible = "harbor,sdhci"},
    {.compatible = "harbor,sdhci-emmc"},
    {}};
MODULE_DEVICE_TABLE(of, harbor_sd_of_match);

static struct platform_driver harbor_sd_driver = {
    .probe = harbor_sd_probe,
    .remove = harbor_sd_remove,
    .driver =
	{
	    .name = "harbor-sdio",
	    .of_match_table = harbor_sd_of_match,
	},
};

static int __init harbor_sd_init(void)
{
	int ret;

	harbor_sd_debugfs = debugfs_create_dir("harbor_sdio", NULL);
	ret = platform_driver_register(&harbor_sd_driver);
	if (ret)
		debugfs_remove(harbor_sd_debugfs);

	return ret;
}
module_init(harbor_sd_init);

static void __exit harbor_sd_exit(void)
{
	platform_driver_unregister(&harbor_sd_driver);
	debugfs_remove(harbor_sd_debugfs);
}
module_exit(harbor_sd_exit);

MODULE_AUTHOR("Lilith Semiconductor");
MODULE_DESCRIPTION("Harbor SD/SDIO/eMMC host controller driver");
MODULE_LICENSE("GPL");
