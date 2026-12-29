// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOLib.h>
#include <IOKit/storage/IOStorage.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <kern/clock.h>
#include <libkern/OSByteOrder.h>

#include "HarborSdio.h"

OSDefineMetaClassAndStructors(HarborSdio, IOBlockStorageDevice)

#define BLOCK_SIZE       512
#define MAX_BLOCKS       1024
#define MAX_SEGMENT      0x8000
#define TABLE_ENTRIES    256
#define TABLE_BYTES      4096
#define RETRIES          3
#define INIT_HZ          400000
#define DEFAULT_HZ       25000000
#define HIGH_SPEED_HZ    50000000
#define MAX_CLK_DIV      0xFFFF
#define MAX_DATA_TIMEOUT 0xFFFFFF
#define SPIN_POLLS       200
#define SLICE_MS         2
#define MISSED_LIMIT     8
#define IDLE_WAIT_US     100000
#define MAX_WAIT_US      30000000
#define BUSY_CAP_US      1000000
#define OCR_WAIT_MS      1000

// Driver flags in the top bits of a command. execute() does not write them.
#define CHECK_R1   0x80000000
#define NO_RETRY   0x40000000
#define CMD_FLAGS  0x3FFF
#define IRQ_ENABLE (HARBOR_SDIO_INT_ALL & ~0x004)

// From the SD Physical Layer Simplified Specification.
#define OCR_BUSY 0x80000000
#define OCR_HCS  0x40000000
#define OCR_VDD  0x00FF8000
// COM_CRC_ERROR and ILLEGAL_COMMAND tell of the command before, for example
// a CMD12 that the card did not take, so R1_ERRORS does not have them.
#define R1_ERRORS       0xFD398008
#define R1_WP_VIOLATION 0x04000000
#define R1_STATE_TRAN   4
#define R1_STATE_DATA   5
#define R1_STATE_RCV    6
#define R1_STATE_PRG    7
#define CMD8_CHECK      0x1AA
#define SWITCH_HS       0x80FFFFF1

struct HarborSdioCommand {
    UInt32 index;
    UInt32 arg;
    UInt32 flags;
    UInt32 timeoutUs;
    UInt32 blocks;
    UInt32 blockSize;
    UInt8 *pio;
    UInt32 resp[4];
    UInt32 ints;
};

static inline void
ioFence(void)
{
#if defined(__riscv)
    __asm__ volatile("fence iorw, iorw" ::: "memory");
#else
    __sync_synchronize();
#endif
}

static UInt32
readCell(IOService *provider, const char *key)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return 0;
    }
    return *(const UInt32 *)data->getBytesNoCopy();
}

// Bits hi to lo of a 128 bit register, reg[0] holds bits 31 to 0.
static UInt32
regBits(const UInt32 *reg, UInt32 hi, UInt32 lo)
{
    UInt32 value = 0;
    for (UInt32 b = hi + 1; b-- > lo;) {
        value = (value << 1) | ((reg[b / 32] >> (b % 32)) & 1);
    }
    return value;
}

static char
printable(UInt32 c)
{
    return (c >= 0x20 && c < 0x7F) ? (char)c : '?';
}

UInt32
HarborSdio::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborSdio::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

bool
HarborSdio::init(OSDictionary *properties)
{
    if (!IOBlockStorageDevice::init(properties)) {
        return false;
    }
    fProvider = NULL;
    fRegs = NULL;
    fRequestLock = NULL;
    fEventLock = NULL;
    fInterruptAdded = false;
    fUseInterrupt = false;
    fInterruptPending = false;
    fFilterSeen = false;
    fFiltersRunning = 0;
    fTablePrepared = false;
    fTableWords = NULL;
    fTableAddress = 0;
    fInputHz = 0;
    fMaxHz = 0;
    fBusWidth = 1;
    fBusyClocks = 0;
    fSdHz = INIT_HZ;
    fCtrl = 0;
    fStopping = false;
    fCardReady = false;
    fHighSpeed = false;
    fWriteProtected = false;
    fRca = 0;
    bzero(fCid, sizeof(fCid));
    bzero(fCsd, sizeof(fCsd));
    fBlocks = 0;
    fVendor[0] = 0;
    fProduct[0] = 0;
    fRevision[0] = 0;
    fInfo[0] = 0;
    fRetries = 0;
    fCmdCrcErrors = 0;
    fCmdTimeouts = 0;
    fDataCrcErrors = 0;
    fDataTimeouts = 0;
    fAdmaErrors = 0;
    fWriteErrors = 0;
    fDatResets = 0;
    fInterrupts = 0;
    fInterruptsMissed = 0;
    fMissedInARow = 0;
    fPublishedSum = ~0ULL;
    return true;
}

void
HarborSdio::free(void)
{
    fInterrupt.reset();
    fWorkLoop.reset();
    fDma.reset();
    fTable.reset();
    fMap.reset();
    if (fEventLock != NULL) {
        IOLockFree(fEventLock);
        fEventLock = NULL;
    }
    if (fRequestLock != NULL) {
        IOLockFree(fRequestLock);
        fRequestLock = NULL;
    }
    IOBlockStorageDevice::free();
}

bool
HarborSdio::start(IOService *provider)
{
    if (!IOBlockStorageDevice::start(provider)) {
        return false;
    }
    fProvider = provider;

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_SDIO_REG_SIZE) {
        IOLog("HarborSdio: %s has no register window\n", provider->getName());
        return startFailed(provider);
    }

    fInputHz = readCell(provider, "clock-frequency");
    if (fInputHz == 0) {
        IOLog("HarborSdio: %s has no clock-frequency, the SD clock is unknown\n", provider->getName());
        return startFailed(provider);
    }
    UInt32 maxHz = readCell(provider, "max-frequency");
    fMaxHz = maxHz == 0 || maxHz > HIGH_SPEED_HZ ? HIGH_SPEED_HZ : maxHz;
    fBusWidth = readCell(provider, "bus-width");
    if (fBusWidth == 0) {
        fBusWidth = 1;
    }
    // The controller default is max-frequency clocks, one second at that clock.
    fBusyClocks = readCell(provider, "harbor,busy-timeout-clocks");
    if (fBusyClocks == 0) {
        fBusyClocks = maxHz == 0 ? HIGH_SPEED_HZ : maxHz;
    }

    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    UInt32 status = readReg(HARBOR_SDIO_STATUS);
    if (status == 0xFFFFFFFF) {
        IOLog("HarborSdio: %s reads all ones, the link is down\n", provider->getName());
        return startFailed(provider);
    }

    fRequestLock = IOLockAlloc();
    fEventLock = IOLockAlloc();
    if (fRequestLock == NULL || fEventLock == NULL) {
        IOLog("HarborSdio: no memory for the locks\n");
        return startFailed(provider);
    }

    // The ADMA makes 32-bit addresses and needs word multiples.
    IODMACommand::SegmentOptions segments
        = { sizeof(segments), 32, MAX_SEGMENT, MAX_BLOCKS * BLOCK_SIZE, 4, 4, 4 };
    fDma.reset(IODMACommand::withSpecification(
                   kIODMACommandOutputHost32, &segments, IODMACommand::kNonCoherent, NULL, NULL),
        OSNoRetain);
    fTable.reset(IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
                     kIODirectionInOut | kIOMemoryPhysicallyContiguous, TABLE_BYTES, 0x00000000FFFFF000ULL),
        OSNoRetain);
    if (!fDma || !fTable || fTable->prepare() != kIOReturnSuccess) {
        IOLog("HarborSdio: no memory for the DMA command or the descriptor table\n");
        return startFailed(provider);
    }
    fTablePrepared = true;
    IOByteCount tableLength = 0;
    addr64_t tableAddress = fTable->getPhysicalSegment(0, &tableLength, kIOMemoryMapperNone);
    if (tableAddress == 0 || tableLength < TABLE_BYTES || tableAddress + TABLE_BYTES > 0x100000000ULL) {
        IOLog("HarborSdio: the descriptor table is not below 4 GB in one piece\n");
        return startFailed(provider);
    }
    fTableAddress = (UInt32)tableAddress;
    fTableWords = (volatile UInt32 *)fTable->getBytesNoCopy();
    bzero((void *)fTableWords, TABLE_BYTES);

    OSBoolean *useInterrupt = OSDynamicCast(OSBoolean, getProperty("HarborSdioUseInterrupt"));
    if (useInterrupt != NULL && useInterrupt->isTrue()) {
        fUseInterrupt = setupInterrupt();
    }

    IOLockLock(fRequestLock);
    IOReturn ret = initCard();
    if (ret != kIOReturnSuccess && ret != kIOReturnUnsupported) {
        IOLog("HarborSdio: card init failed, 0x%08x, trying once more\n", ret);
        ret = initCard();
    }
    publishCounters();
    IOLockUnlock(fRequestLock);
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: no usable card, 0x%08x, card detect %u\n", ret, status & HARBOR_SDIO_STATUS_CARD);
        return startFailed(provider);
    }
    describeCard();

    setProperty(kIOMaximumBlockCountReadKey, MAX_BLOCKS, 64);
    setProperty(kIOMaximumBlockCountWriteKey, MAX_BLOCKS, 64);
    setProperty(kIOMaximumSegmentCountReadKey, TABLE_ENTRIES, 64);
    setProperty(kIOMaximumSegmentCountWriteKey, TABLE_ENTRIES, 64);
    setProperty(kIOMaximumSegmentByteCountReadKey, MAX_SEGMENT, 64);
    setProperty(kIOMaximumSegmentByteCountWriteKey, MAX_SEGMENT, 64);
    OSDictionary *protocol = OSDictionary::withCapacity(2);
    OSString *type = OSString::withCString(kIOPropertyPhysicalInterconnectTypeSecureDigital);
    OSString *location = OSString::withCString(kIOPropertyInternalKey);
    if (protocol != NULL && type != NULL && location != NULL) {
        protocol->setObject(kIOPropertyPhysicalInterconnectTypeKey, type);
        protocol->setObject(kIOPropertyPhysicalInterconnectLocationKey, location);
        setProperty(kIOPropertyProtocolCharacteristicsKey, protocol);
    }
    OSSafeReleaseNULL(location);
    OSSafeReleaseNULL(type);
    OSSafeReleaseNULL(protocol);
    setProperty("HarborSdioInterruptMode", fUseInterrupt ? "interrupt" : "polled");

    registerService();
    IOLog("HarborSdio: %s %s rev %s, %llu blocks, %u-bit, %s, %u Hz from %u Hz, %s\n", fVendor, fProduct,
        fRevision, fBlocks, (fCtrl & HARBOR_SDIO_CTRL_WIDTH4) != 0 ? 4 : 1,
        fHighSpeed ? "high speed" : "default speed", fSdHz, fInputHz,
        fUseInterrupt ? "interrupt and poll" : "polled");
    return true;
}

// The fail paths of start() after IOBlockStorageDevice::start().
bool
HarborSdio::startFailed(IOService *provider)
{
    teardown();
    IOBlockStorageDevice::stop(provider);
    return false;
}

bool
HarborSdio::setupInterrupt(void)
{
    if (fProvider->getProperty(gIOInterruptSpecifiersKey) == NULL) {
        IOLog("HarborSdio: %s has no interrupt, polled\n", fProvider->getName());
        return false;
    }
    fWorkLoop.reset(IOWorkLoop::workLoop(), OSNoRetain);
    if (!fWorkLoop) {
        IOLog("HarborSdio: no memory for the work loop, polled\n");
        return false;
    }
    fInterrupt.reset(
        IOFilterInterruptEventSource::filterInterruptEventSource(this,
            OSMemberFunctionCast(IOInterruptEventSource::Action, this, &HarborSdio::interruptOccurred),
            OSMemberFunctionCast(IOFilterInterruptEventSource::Filter, this, &HarborSdio::interruptFilter),
            fProvider, 0),
        OSNoRetain);
    if (!fInterrupt) {
        IOLog("HarborSdio: could not register the interrupt of %s, polled\n", fProvider->getName());
        return false;
    }
    if (fWorkLoop->addEventSource(fInterrupt.get()) != kIOReturnSuccess) {
        IOLog("HarborSdio: could not add the interrupt to the work loop, polled\n");
        fInterrupt.reset();
        return false;
    }
    fInterruptAdded = true;
    writeReg(HARBOR_SDIO_INT_ENABLE, 0);
    fInterrupt->enable();
    return true;
}

// After this, no request or interrupt touches the registers.
void
HarborSdio::teardown(void)
{
    fStopping = true;
    if (fRequestLock != NULL) {
        IOLockLock(fRequestLock);
    }
    fCardReady = false;
    fUseInterrupt = false;
    // The filter reads fRegs, so clear it before the interrupt stops and the
    // map goes.
    volatile UInt8 *regs = fRegs;
    fRegs = NULL;
    ioFence();
    if (regs != NULL) {
        *(volatile UInt32 *)(regs + HARBOR_SDIO_INT_ENABLE) = 0;
        *(volatile UInt32 *)(regs + HARBOR_SDIO_CTRL) = 0;
        ioFence();
    }
    if (fInterruptAdded) {
        fInterrupt->disable();
        fWorkLoop->removeEventSource(fInterrupt.get());
        fInterruptAdded = false;
    }
    // The PLIC unregister waits for a running handler, but its handshake has
    // no fence on RISC-V. This wait does not need it.
    while (fFiltersRunning != 0) {
        IODelay(1);
    }
    if (fRequestLock != NULL) {
        IOLockUnlock(fRequestLock);
    }
    if (fTablePrepared) {
        fTable->complete();
        fTablePrepared = false;
    }
    fTableWords = NULL;
    fMap.reset();
}

void
HarborSdio::stop(IOService *provider)
{
    teardown();
    IOBlockStorageDevice::stop(provider);
}

// Runs at interrupt level, before the PLIC complete. The line is high while a
// bit is set in both INT_STATUS and INT_ENABLE, so a clear of INT_ENABLE
// lowers it. INT_STATUS stays for the waiter to read. The count and the fences
// pair with teardown(): the filter sees fRegs as NULL, or teardown() sees the
// count and waits before the map goes.
bool
HarborSdio::interruptFilter(IOFilterInterruptEventSource *sender)
{
    (void)sender;

    OSIncrementAtomic(&fFiltersRunning);
    ioFence();
    volatile UInt8 *regs = fRegs;
    bool taken = regs != NULL && claimInterrupt(regs);
    ioFence();
    OSDecrementAtomic(&fFiltersRunning);
    return taken;
}

bool
HarborSdio::claimInterrupt(volatile UInt8 *regs)
{
    UInt32 enable = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_SDIO_INT_ENABLE));
    UInt32 status = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_SDIO_INT_STATUS));
    if (status == 0xFFFFFFFF || (status & enable) == 0) {
        return false;
    }
    fFilterSeen = true;
    *(volatile UInt32 *)(regs + HARBOR_SDIO_INT_ENABLE) = 0;
    // The read comes back after the store is done, so the line is low before
    // the complete opens the PLIC gateway again.
    ioFence();
    (void)*(volatile UInt32 *)(regs + HARBOR_SDIO_INT_ENABLE);
    ioFence();
    return true;
}

void
HarborSdio::interruptOccurred(IOInterruptEventSource *sender, int count)
{
    (void)sender;
    (void)count;

    IOLockLock(fEventLock);
    fInterrupts++;
    fInterruptPending = true;
    IOLockWakeup(fEventLock, &fInterruptPending, false);
    IOLockUnlock(fEventLock);
}

// Sleeps until an enabled INT_STATUS bit raises the interrupt or one slice
// ends. Bits that are already set are not enabled, so the line does not stay
// high. An R1b busy end sets no bit, so the slice also works as a poll.
void
HarborSdio::sleepForInterrupt(UInt32 enable)
{
    UInt32 mask = enable & ~readReg(HARBOR_SDIO_INT_STATUS);
    AbsoluteTime deadline;
    clock_interval_to_deadline(SLICE_MS, kMillisecondScale, &deadline);

    IOLockLock(fEventLock);
    fInterruptPending = false;
    fFilterSeen = false;
    writeReg(HARBOR_SDIO_INT_ENABLE, mask);
    if (!fInterruptPending) {
        IOLockSleepDeadline(fEventLock, &fInterruptPending, deadline, THREAD_UNINT);
    }
    // The action runs on the work loop thread and can come after the slice.
    // The filter flag shows that the interrupt did come.
    bool fired = fInterruptPending || fFilterSeen;
    fInterruptPending = false;
    IOLockUnlock(fEventLock);
    writeReg(HARBOR_SDIO_INT_ENABLE, 0);

    if (fired) {
        fMissedInARow = 0;
        return;
    }
    if ((readReg(HARBOR_SDIO_INT_STATUS) & mask) != 0) {
        fInterruptsMissed++;
        if (++fMissedInARow >= MISSED_LIMIT) {
            IOLog("HarborSdio: %u events gave no interrupt, polled from now\n", fMissedInARow);
            fUseInterrupt = false;
            setProperty("HarborSdioInterruptMode", "polled");
        }
    }
}

void
HarborSdio::publishCounters(void)
{
    UInt64 sum = fRetries + fCmdCrcErrors + fCmdTimeouts + fDataCrcErrors + fDataTimeouts + fAdmaErrors
        + fWriteErrors + fDatResets + fInterrupts + fInterruptsMissed;
    if (sum == fPublishedSum) {
        return;
    }
    fPublishedSum = sum;
    setProperty("Retries", fRetries, 64);
    setProperty("CommandCRCErrors", fCmdCrcErrors, 64);
    setProperty("CommandTimeouts", fCmdTimeouts, 64);
    setProperty("DataCRCErrors", fDataCrcErrors, 64);
    setProperty("DataTimeouts", fDataTimeouts, 64);
    setProperty("ADMAErrors", fAdmaErrors, 64);
    setProperty("WriteErrors", fWriteErrors, 64);
    setProperty("DATResets", fDatResets, 64);
    setProperty("Interrupts", fInterrupts, 64);
    setProperty("InterruptsMissed", fInterruptsMissed, 64);
}

UInt32
HarborSdio::usForClocks(UInt64 clocks)
{
    UInt64 us = (clocks * 1000000 + fSdHz - 1) / fSdHz;
    return us > 0x7FFFFFFF ? 0x7FFFFFFF : (UInt32)us;
}

// The software deadline for one card busy. It is the controller busy timeout,
// but at most one second, so a stuck card at 400 kHz does not stop the boot
// for minutes. When it ends first, the DAT reset stops the busy wait.
UInt32
HarborSdio::busyWaitUs(void)
{
    UInt32 us = usForClocks(fBusyClocks);
    return us < BUSY_CAP_US ? us : BUSY_CAP_US;
}

// The SD clock is the input clock over 2 * (CLK_DIV + 1). This picks the
// smallest CLK_DIV that does not go faster than hz.
void
HarborSdio::setClock(UInt32 hz)
{
    UInt64 div = ((UInt64)fInputHz + 2ULL * hz - 1) / (2ULL * hz);
    div = div == 0 ? 0 : div - 1;
    if (div > MAX_CLK_DIV) {
        div = MAX_CLK_DIV;
    }
    fSdHz = (UInt32)(fInputHz / (2 * (div + 1)));
    writeReg(HARBOR_SDIO_CLK_DIV, (UInt32)div);

    // The card read access time is at most 100 ms for SDHC and SDXC. Allow
    // 250 ms of SD clocks for the block start bit.
    UInt64 timeout = fSdHz / 4;
    if (timeout > MAX_DATA_TIMEOUT) {
        timeout = MAX_DATA_TIMEOUT;
    }
    writeReg(HARBOR_SDIO_DATA_TIMEOUT, timeout == 0 ? 1 : (UInt32)timeout);
}

// STATUS[8] is set while a command or a data phase runs and while an ADMA
// access is in flight. A CMD write while it is set does nothing.
IOReturn
HarborSdio::waitIdle(UInt32 timeoutUs, UInt32 *ints)
{
    AbsoluteTime deadline;
    clock_interval_to_deadline(timeoutUs, kMicrosecondScale, &deadline);
    IOReturn ret = kIOReturnSuccess;

    for (UInt32 polls = 0;; polls++) {
        UInt32 status = readReg(HARBOR_SDIO_STATUS);
        if (status == 0xFFFFFFFF) {
            return kIOReturnNotResponding;
        }
        if ((status & HARBOR_SDIO_STATUS_BUSY) == 0) {
            break;
        }
        if (mach_absolute_time() >= deadline) {
            ret = kIOReturnTimeout;
            break;
        }
        if (polls < SPIN_POLLS) {
            IODelay(2);
        } else if (fUseInterrupt) {
            sleepForInterrupt(IRQ_ENABLE);
        } else {
            IOSleep(1);
        }
    }
    if (ints != NULL) {
        *ints = readReg(HARBOR_SDIO_INT_STATUS);
    }
    return ret;
}

// CTRL[9] stops the data engine and the command engine, empties the RX FIFO
// and parks the ADMA walker. Memory accesses already sent still finish, so
// STATUS[8] must clear before the buffer is used again.
IOReturn
HarborSdio::datReset(void)
{
    fDatResets++;
    writeReg(HARBOR_SDIO_CTRL, fCtrl | HARBOR_SDIO_CTRL_DAT_RESET);
    IOReturn ret = waitIdle(IDLE_WAIT_US, NULL);
    writeReg(HARBOR_SDIO_INT_STATUS, HARBOR_SDIO_INT_ALL);
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: STATUS[8] is still set after a DAT reset, 0x%08x\n", ret);
    }
    return ret;
}

// One attempt of one command. On success c->ints holds INT_STATUS at the end
// and c->resp the response.
IOReturn
HarborSdio::execute(HarborSdioCommand *c)
{
    c->ints = 0;
    if (fRegs == NULL) {
        return kIOReturnNotAttached;
    }
    IOReturn ret = waitIdle(IDLE_WAIT_US, NULL);
    if (ret == kIOReturnTimeout) {
        IOLog("HarborSdio: still busy before CMD%u, DAT reset\n", c->index);
        ret = datReset();
    }
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    if ((c->flags & HARBOR_SDIO_CMD_DATA) != 0) {
        writeReg(HARBOR_SDIO_BLK_SIZE, c->blockSize);
        writeReg(HARBOR_SDIO_BLK_COUNT, c->blocks);
    }
    writeReg(HARBOR_SDIO_INT_STATUS, HARBOR_SDIO_INT_ALL);
    writeReg(HARBOR_SDIO_CMD_ARG, c->arg);
    // The descriptor table and a card write buffer must be in memory before
    // the CMD write starts the ADMA.
    ioFence();
    writeReg(HARBOR_SDIO_CMD, c->index | (c->flags & CMD_FLAGS));

    if (c->pio != NULL) {
        // A card read through DATA. STATUS[9] is set while the RX FIFO holds
        // a word, and a read of DATA takes it.
        UInt32 words = c->blocks * c->blockSize / 4;
        UInt32 got = 0;
        AbsoluteTime deadline;
        clock_interval_to_deadline(c->timeoutUs, kMicrosecondScale, &deadline);
        for (;;) {
            UInt32 status = readReg(HARBOR_SDIO_STATUS);
            if (status == 0xFFFFFFFF) {
                return kIOReturnNotResponding;
            }
            if (mach_absolute_time() >= deadline) {
                ret = kIOReturnTimeout;
                break;
            }
            if ((status & HARBOR_SDIO_STATUS_DATA_READY) != 0) {
                UInt32 word = readReg(HARBOR_SDIO_DATA);
                if (got < words) {
                    for (UInt32 b = 0; b < 4; b++) {
                        c->pio[got * 4 + b] = (UInt8)(word >> (8 * b));
                    }
                }
                got++;
                continue;
            }
            if ((status & HARBOR_SDIO_STATUS_BUSY) == 0) {
                break;
            }
            IODelay(1);
        }
    } else {
        ret = waitIdle(c->timeoutUs, NULL);
    }
    c->ints = readReg(HARBOR_SDIO_INT_STATUS);
    if (ret == kIOReturnTimeout) {
        IOLog("HarborSdio: CMD%u did not end in %u us, INT_STATUS 0x%03x, DAT reset\n", c->index,
            c->timeoutUs, c->ints);
        datReset();
        return kIOReturnTimeout;
    }
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if ((c->ints & (HARBOR_SDIO_INT_CMD_DONE | HARBOR_SDIO_INT_CMD_ERRS)) == 0) {
        IOLog("HarborSdio: CMD%u was not taken\n", c->index);
        return kIOReturnNotReady;
    }
    for (UInt32 i = 0; i < 4; i++) {
        c->resp[i] = readReg(HARBOR_SDIO_RESP0 + 8 * i);
    }
    return kIOReturnSuccess;
}

// Turns the INT_STATUS of an attempt into a result. A response error never
// sets cmd-done. A busy timeout after an R1b sets both.
IOReturn
HarborSdio::classify(HarborSdioCommand *c, bool *retry)
{
    UInt32 ints = c->ints;

    *retry = false;
    if ((ints & HARBOR_SDIO_INT_CMD_TIMEOUT) != 0) {
        fCmdTimeouts++;
        if ((ints & HARBOR_SDIO_INT_CMD_DONE) != 0) {
            IOLog("HarborSdio: the card stayed busy after CMD%u\n", c->index);
            return kIOReturnTimeout;
        }
        *retry = true;
        return kIOReturnTimeout;
    }
    if ((ints & HARBOR_SDIO_INT_CMD_ERRS) != 0) {
        fCmdCrcErrors++;
        *retry = true;
        return kIOReturnIOError;
    }
    // The card status comes before the data. A card that refuses the command,
    // for example for a write protect violation, sends no data.
    if ((c->flags & CHECK_R1) != 0 && (c->resp[0] & R1_ERRORS) != 0) {
        IOLog("HarborSdio: CMD%u card status 0x%08x\n", c->index, c->resp[0]);
        return (c->resp[0] & R1_WP_VIOLATION) != 0 ? kIOReturnNotWritable : kIOReturnIOError;
    }
    if ((c->flags & HARBOR_SDIO_CMD_DATA) == 0) {
        return kIOReturnSuccess;
    }

    *retry = (ints & (HARBOR_SDIO_INT_DATA_ERRS | HARBOR_SDIO_INT_DATA_DONE)) != HARBOR_SDIO_INT_DATA_DONE;
    if ((ints & HARBOR_SDIO_INT_ADMA_ERR) != 0) {
        fAdmaErrors++;
        IOLog("HarborSdio: ADMA error state %u at 0x%08x\n", readReg(HARBOR_SDIO_ADMA_ERR),
            readReg(HARBOR_SDIO_ADMA_ERR_ADDR));
        return kIOReturnDMAError;
    }
    if ((ints & HARBOR_SDIO_INT_DATA_TIMEOUT) != 0) {
        fDataTimeouts++;
        return kIOReturnTimeout;
    }
    if ((ints & HARBOR_SDIO_INT_DATA_CRC) != 0) {
        fDataCrcErrors++;
        return kIOReturnIOError;
    }
    if ((ints & HARBOR_SDIO_INT_WRITE_ERR) != 0) {
        fWriteErrors++;
        return kIOReturnIOError;
    }
    if ((ints & HARBOR_SDIO_INT_RX_OVERRUN) != 0) {
        return kIOReturnOverrun;
    }
    if (*retry) {
        IOLog("HarborSdio: CMD%u ended with no data-done\n", c->index);
        return kIOReturnIOError;
    }
    return kIOReturnSuccess;
}

// A card that got a data command can still send or wait for data. CMD12
// stops it. A card in the transfer state does not answer CMD12.
void
HarborSdio::stopTransmission(void)
{
    HarborSdioCommand stop = {};
    stop.index = 12;
    stop.flags = HARBOR_SDIO_CMD_RESP_BUSY;
    stop.timeoutUs = usForClocks(600) + busyWaitUs() + 10000;
    (void)execute(&stop);
}

// Runs a command with a fixed number of retries. A response timeout or a
// response CRC7, end bit or index error retries the command, and so does a
// data error. After each failed data command the DAT lines are reset, the
// card is stopped and the driver waits for the card to end its busy.
IOReturn
HarborSdio::run(HarborSdioCommand *c)
{
    UInt32 retries = (c->flags & NO_RETRY) != 0 ? 0 : RETRIES;
    IOReturn ret = kIOReturnIOError;

    for (UInt32 attempt = 0;; attempt++) {
        if (fStopping) {
            return kIOReturnAborted;
        }
        bool retry = false;
        bool resetDone = false;
        ret = execute(c);
        if (ret == kIOReturnSuccess) {
            ret = classify(c, &retry);
        } else if (ret == kIOReturnTimeout) {
            // execute() did the DAT reset.
            retry = true;
            resetDone = true;
        } else if (ret == kIOReturnNotReady) {
            retry = true;
        }
        if (ret == kIOReturnSuccess) {
            return kIOReturnSuccess;
        }
        if ((c->flags & HARBOR_SDIO_CMD_DATA) != 0) {
            // A card write loads a word before the response. If the command
            // fails in the response, an older controller keeps that word and
            // sends it first in the next card write. The DAT reset removes it.
            if (!resetDone) {
                datReset();
            }
            stopTransmission();
            if (waitTransfer() != kIOReturnSuccess) {
                retry = false;
            }
        }
        if (!retry || attempt >= retries) {
            break;
        }
        fRetries++;
        IOLog("HarborSdio: CMD%u failed, INT_STATUS 0x%03x, 0x%08x, retry %u of %u\n", c->index, c->ints, ret,
            attempt + 1, retries);
    }
    return ret;
}

IOReturn
HarborSdio::command(UInt32 index, UInt32 arg, UInt32 flags, UInt32 *resp)
{
    HarborSdioCommand c = {};
    c.index = index;
    c.arg = arg;
    c.flags = flags;
    // A frame, the longest response delay, an R2 frame and the quiet time.
    c.timeoutUs = usForClocks(600) + 10000;
    if ((flags & HARBOR_SDIO_CMD_RESP_MASK) == HARBOR_SDIO_CMD_RESP_BUSY) {
        c.timeoutUs += busyWaitUs();
    }
    IOReturn ret = run(&c);
    if (resp != NULL) {
        for (UInt32 i = 0; i < 4; i++) {
            resp[i] = c.resp[i];
        }
    }
    return ret;
}

// CMD55 and the application command are retried as a pair, because the card
// takes only one command as an application command after CMD55.
IOReturn
HarborSdio::appCommand(UInt32 index, UInt32 arg, UInt32 flags, UInt32 *resp)
{
    IOReturn ret = kIOReturnIOError;
    for (UInt32 attempt = 0; attempt <= RETRIES; attempt++) {
        if (attempt != 0) {
            fRetries++;
            IOLog("HarborSdio: ACMD%u failed, 0x%08x, retry %u of %u\n", index, ret, attempt, RETRIES);
        }
        ret = command(55, fRca << 16, HARBOR_SDIO_CMD_RESP_SHORT | CHECK_R1 | NO_RETRY, NULL);
        if (ret == kIOReturnSuccess) {
            ret = command(index, arg, flags | NO_RETRY, resp);
        }
        if (ret != kIOReturnTimeout && ret != kIOReturnIOError && ret != kIOReturnNotReady) {
            break;
        }
    }
    return ret;
}

// CMD6 mode 1 selects function 1 of group 1, High Speed. The 64 byte status
// comes most significant byte first. Bits 379:376, the low half of byte 16,
// give the function the card now uses.
IOReturn
HarborSdio::switchHighSpeed(void)
{
    UInt8 status[64];
    HarborSdioCommand c = {};
    c.index = 6;
    c.arg = SWITCH_HS;
    c.flags = HARBOR_SDIO_CMD_RESP_SHORT | HARBOR_SDIO_CMD_DATA | HARBOR_SDIO_CMD_READ | CHECK_R1;
    c.blocks = 1;
    c.blockSize = sizeof(status);
    c.pio = status;
    c.timeoutUs = usForClocks(2000) + 300000;
    bzero(status, sizeof(status));
    IOReturn ret = run(&c);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if ((status[16] & 0xF) != 1) {
        return kIOReturnUnsupported;
    }
    // The card changes timing 8 clocks after the end of the status block.
    IODelay(usForClocks(8) + 10);
    return kIOReturnSuccess;
}

// The card init of the SD Physical Layer Simplified Specification for a
// high capacity card with block addressing.
IOReturn
HarborSdio::initCard(void)
{
    UInt32 resp[4];
    IOReturn ret;

    fCardReady = false;
    fHighSpeed = false;
    fRca = 0;

    // With enable clear, the DAT reset stops a transfer that an earlier owner
    // left, and the power-up clocks start again. The controller sends 80
    // clocks after enable, before the first command.
    fCtrl = 0;
    writeReg(HARBOR_SDIO_INT_ENABLE, 0);
    writeReg(HARBOR_SDIO_CTRL, HARBOR_SDIO_CTRL_DAT_RESET);
    ret = waitIdle(IDLE_WAIT_US, NULL);
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: STATUS[8] stays set after a DAT reset, 0x%08x\n", ret);
        return ret;
    }
    setClock(INIT_HZ);
    writeReg(HARBOR_SDIO_BLK_SIZE, BLOCK_SIZE);
    writeReg(HARBOR_SDIO_INT_STATUS, HARBOR_SDIO_INT_ALL);
    fCtrl = HARBOR_SDIO_CTRL_ENABLE;
    writeReg(HARBOR_SDIO_CTRL, fCtrl);
    IOSleep(1);

    ret = command(0, 0, HARBOR_SDIO_CMD_RESP_NONE, NULL);
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: CMD0 failed, 0x%08x\n", ret);
        return ret;
    }
    ret = command(8, CMD8_CHECK, HARBOR_SDIO_CMD_RESP_SHORT, resp);
    if (ret == kIOReturnTimeout) {
        IOLog("HarborSdio: no answer to CMD8, no card or a version 1 SDSC card, card detect %u\n",
            readReg(HARBOR_SDIO_STATUS) & HARBOR_SDIO_STATUS_CARD);
        return kIOReturnUnsupported;
    }
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if ((resp[0] & 0xFFF) != CMD8_CHECK) {
        IOLog("HarborSdio: CMD8 echo 0x%03x, the card does not take 2.7 V to 3.6 V\n", resp[0] & 0xFFF);
        return kIOReturnUnsupported;
    }

    // ACMD41 has an R3 response with no CRC7 and no index.
    AbsoluteTime deadline;
    clock_interval_to_deadline(OCR_WAIT_MS, kMillisecondScale, &deadline);
    UInt32 ocr = 0;
    for (;;) {
        ret = appCommand(41, OCR_HCS | OCR_VDD,
            HARBOR_SDIO_CMD_RESP_SHORT | HARBOR_SDIO_CMD_NO_CRC | HARBOR_SDIO_CMD_NO_INDEX, resp);
        if (ret != kIOReturnSuccess) {
            IOLog("HarborSdio: ACMD41 failed, 0x%08x\n", ret);
            return ret;
        }
        ocr = resp[0];
        if ((ocr & OCR_BUSY) != 0) {
            break;
        }
        if (mach_absolute_time() >= deadline) {
            IOLog("HarborSdio: the card did not end power up in %u ms, OCR 0x%08x\n", OCR_WAIT_MS, ocr);
            return kIOReturnTimeout;
        }
        IOSleep(10);
    }
    if ((ocr & OCR_HCS) == 0) {
        IOLog("HarborSdio: the card is SDSC with byte addressing, it is not supported\n");
        return kIOReturnUnsupported;
    }

    ret = command(2, 0, HARBOR_SDIO_CMD_RESP_LONG, fCid);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    // RCA 0 is reserved. The card gives a new RCA for each CMD3.
    for (UInt32 attempt = 0; fRca == 0; attempt++) {
        if (attempt > RETRIES) {
            IOLog("HarborSdio: CMD3 gave RCA 0 %u times\n", attempt);
            return kIOReturnIOError;
        }
        ret = command(3, 0, HARBOR_SDIO_CMD_RESP_SHORT, resp);
        if (ret != kIOReturnSuccess) {
            return ret;
        }
        fRca = resp[0] >> 16;
    }
    ret = command(9, fRca << 16, HARBOR_SDIO_CMD_RESP_LONG, fCsd);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    // CSD version 2.0: C_SIZE in bits 69:48, the capacity is (C_SIZE + 1) * 512 KiB.
    UInt32 csdVersion = regBits(fCsd, 127, 126);
    if (csdVersion != 1) {
        IOLog("HarborSdio: CSD structure %u is not supported\n", csdVersion);
        return kIOReturnUnsupported;
    }
    fBlocks = ((UInt64)regBits(fCsd, 69, 48) + 1) * 1024;
    fWriteProtected = regBits(fCsd, 13, 12) != 0;

    ret = command(7, fRca << 16, HARBOR_SDIO_CMD_RESP_BUSY | CHECK_R1, resp);
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    if (fBusWidth >= 4) {
        ret = appCommand(6, 2, HARBOR_SDIO_CMD_RESP_SHORT | CHECK_R1, resp);
        if (ret != kIOReturnSuccess) {
            IOLog("HarborSdio: ACMD6 failed, 0x%08x\n", ret);
            return ret;
        }
        fCtrl |= HARBOR_SDIO_CTRL_WIDTH4;
        writeReg(HARBOR_SDIO_CTRL, fCtrl);
    }

    if (fMaxHz > DEFAULT_HZ) {
        ret = switchHighSpeed();
        fHighSpeed = ret == kIOReturnSuccess;
        if (!fHighSpeed) {
            IOLog("HarborSdio: no high speed, 0x%08x, the card stays at default speed\n", ret);
        }
    }
    UInt32 limit = fHighSpeed ? HIGH_SPEED_HZ : DEFAULT_HZ;
    setClock(fMaxHz < limit ? fMaxHz : limit);
    writeReg(HARBOR_SDIO_BLK_SIZE, BLOCK_SIZE);
    fCardReady = true;
    return kIOReturnSuccess;
}

// CID: MID 127:120, OID 119:104, PNM 103:64, PRV 63:56, PSN 55:24, MDT 19:8.
void
HarborSdio::describeCard(void)
{
    UInt32 oid = regBits(fCid, 119, 104);
    snprintf(fVendor, sizeof(fVendor), "MID%02X-%c%c", regBits(fCid, 127, 120), printable(oid >> 8),
        printable(oid & 0xFF));
    for (UInt32 i = 0; i < 5; i++) {
        fProduct[i] = printable(regBits(fCid, 103 - 8 * i, 96 - 8 * i));
    }
    fProduct[5] = 0;
    UInt32 prv = regBits(fCid, 63, 56);
    snprintf(fRevision, sizeof(fRevision), "%u.%u", prv >> 4, prv & 0xF);
    UInt32 mdt = regBits(fCid, 19, 8);
    snprintf(fInfo, sizeof(fInfo), "PSN %08X, made %04u-%02u, %s", regBits(fCid, 55, 24), 2000 + (mdt >> 4),
        mdt & 0xF, fBlocks > (64ULL << 20) ? "SDXC" : "SDHC");
}

// Polls CMD13 until the card is in the transfer state. A card in prg is still
// busy with a write, and in that state it does not take a read or a write
// command. The deadline is the controller busy timeout. A card that still
// sends or takes data gets CMD12 again.
IOReturn
HarborSdio::waitTransfer(void)
{
    AbsoluteTime deadline;
    clock_interval_to_deadline(busyWaitUs() + 100000, kMicrosecondScale, &deadline);
    UInt32 resp[4];
    IOReturn ret = kIOReturnTimeout;
    UInt32 state = 0;

    for (;;) {
        if (fStopping) {
            return kIOReturnAborted;
        }
        ret = command(13, fRca << 16, HARBOR_SDIO_CMD_RESP_SHORT | NO_RETRY, resp);
        if (ret == kIOReturnSuccess) {
            state = (resp[0] >> 9) & 0xF;
            if (state == R1_STATE_TRAN) {
                return kIOReturnSuccess;
            }
            if (state == R1_STATE_DATA || state == R1_STATE_RCV) {
                stopTransmission();
            } else if (state != R1_STATE_PRG) {
                IOLog("HarborSdio: the card is in state %u, not transfer\n", state);
                return kIOReturnNotReady;
            }
        }
        if (mach_absolute_time() >= deadline) {
            break;
        }
        IOSleep(1);
    }
    IOLog("HarborSdio: the card did not come back to transfer, state %u, 0x%08x\n", state, ret);
    return kIOReturnTimeout;
}

// A multi-block transfer ends with CMD12. The controller waits for the busy
// end of an R1b. If the CMD12 fails, CMD13 shows when the card is done.
IOReturn
HarborSdio::endMultiBlock(void)
{
    IOReturn ret = command(12, 0, HARBOR_SDIO_CMD_RESP_BUSY, NULL);
    if (ret == kIOReturnSuccess) {
        return ret;
    }
    IOLog("HarborSdio: CMD12 failed, 0x%08x, CMD13 polls\n", ret);
    return waitTransfer();
}

// One command of at most MAX_BLOCKS blocks through an ADMA descriptor table.
// The ADMA needs word aligned addresses and lengths, which the DMA command
// gives with a copy buffer if needed. It splits card read bursts at 4 KB
// boundaries itself, so a descriptor can cross one.
IOReturn
HarborSdio::transferChunk(bool write, UInt64 block, UInt32 nblks, UInt64 offset)
{
    UInt32 bytes = nblks * BLOCK_SIZE;
    IOReturn ret = fDma->prepare(offset, bytes);
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: DMA prepare failed, 0x%08x\n", ret);
        return ret;
    }

    UInt64 done = 0;
    UInt32 n = 0;
    while (done < bytes && n < TABLE_ENTRIES) {
        IODMACommand::Segment32 segment;
        UInt32 count = 1;
        ret = fDma->gen32IOVMSegments(&done, &segment, &count);
        if (ret != kIOReturnSuccess || count == 0) {
            break;
        }
        if ((segment.fIOVMAddr & 3) != 0 || (segment.fLength & 3) != 0 || segment.fLength == 0
            || segment.fLength > MAX_SEGMENT) {
            ret = kIOReturnNotAligned;
            break;
        }
        fTableWords[2 * n] = OSSwapHostToLittleInt32(segment.fIOVMAddr);
        fTableWords[2 * n + 1] = OSSwapHostToLittleInt32(segment.fLength);
        n++;
    }
    if (ret == kIOReturnSuccess && done < bytes) {
        ret = kIOReturnNoResources;
    }
    if (ret != kIOReturnSuccess) {
        IOLog("HarborSdio: no descriptor table for %u blocks, 0x%08x\n", nblks, ret);
        fDma->complete();
        return ret;
    }
    fTableWords[2 * n - 1] |= OSSwapHostToLittleInt32(HARBOR_SDIO_DESC_END);
    fTable->performOperation(kIOMemoryIncoherentIOStore, 0, n * 8);
    writeReg(HARBOR_SDIO_ADMA_ADDR, fTableAddress);

    // A block takes 512 * 8 / width SD clocks plus its CRC, start and end
    // bits and the gap to the next one.
    UInt32 width = (fCtrl & HARBOR_SDIO_CTRL_WIDTH4) != 0 ? 4 : 1;
    UInt64 transferUs = usForClocks((UInt64)nblks * (BLOCK_SIZE * 8 / width + 64));
    // A write also waits for the busy of each block, which the controller times
    // out after its busy timeout.
    UInt64 busyUs = usForClocks(fBusyClocks);
    UInt64 timeoutUs = 4 * transferUs + (write ? busyUs + 2000ULL * nblks : 200000 + 250000);
    UInt64 limitUs = busyUs + 1000000 > MAX_WAIT_US ? busyUs + 1000000 : MAX_WAIT_US;

    HarborSdioCommand c = {};
    c.index = write ? (nblks > 1 ? 25 : 24) : (nblks > 1 ? 18 : 17);
    c.arg = (UInt32)block;
    c.flags = HARBOR_SDIO_CMD_RESP_SHORT | HARBOR_SDIO_CMD_DATA | HARBOR_SDIO_CMD_DMA | HARBOR_SDIO_CMD_TABLE
        | CHECK_R1 | (write ? 0 : HARBOR_SDIO_CMD_READ);
    c.blocks = nblks;
    c.blockSize = BLOCK_SIZE;
    if (timeoutUs > limitUs) {
        timeoutUs = limitUs;
    }
    c.timeoutUs = timeoutUs > 0x7FFFFFFF ? 0x7FFFFFFF : (UInt32)timeoutUs;
    ret = run(&c);
    if (ret == kIOReturnSuccess && nblks > 1) {
        ret = endMultiBlock();
    }
    // Data-done comes after the last ADMA write response, so the data is in
    // memory. The fence orders the reads of the buffer after it.
    ioFence();
    fDma->complete();
    return ret;
}

IOReturn
HarborSdio::readWrite(bool write, UInt64 block, UInt64 nblks, IOMemoryDescriptor *buffer, UInt64 *done)
{
    *done = 0;
    IOReturn ret = fDma->setMemoryDescriptor(buffer, false);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    UInt64 offset = 0;
    while (nblks != 0) {
        UInt32 n = nblks > MAX_BLOCKS ? MAX_BLOCKS : (UInt32)nblks;
        ret = transferChunk(write, block, n, offset);
        if (ret != kIOReturnSuccess) {
            IOLog("HarborSdio: %s of %u blocks at %llu failed, 0x%08x\n", write ? "write" : "read", n, block,
                ret);
            break;
        }
        block += n;
        nblks -= n;
        offset += (UInt64)n * BLOCK_SIZE;
        *done = offset;
    }
    fDma->clearMemoryDescriptor(false);
    return ret;
}

IOReturn
HarborSdio::doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks,
    IOStorageAttributes *attributes, IOStorageCompletion *completion)
{
    (void)attributes;

    // An error return makes IOBlockStorageDriver complete the request itself.
    if (buffer == NULL || nblks == 0 || block >= fBlocks || nblks > fBlocks - block
        || buffer->getLength() < nblks * BLOCK_SIZE) {
        return kIOReturnBadArgument;
    }
    if (!fCardReady || fStopping) {
        return kIOReturnNotAttached;
    }
    bool write = (buffer->getDirection() & kIODirectionOut) != 0;
    if (write && fWriteProtected) {
        return kIOReturnNotWritable;
    }
    IOReturn ret = buffer->prepare();
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    UInt64 done = 0;
    IOLockLock(fRequestLock);
    if (fStopping || !fCardReady) {
        ret = kIOReturnAborted;
    } else {
        ret = readWrite(write, block, nblks, buffer, &done);
        publishCounters();
    }
    IOLockUnlock(fRequestLock);
    buffer->complete();
    IOStorage::complete(completion, ret, done);
    return kIOReturnSuccess;
}

// A write is on the card when its busy ends, so there is nothing to flush.
IOReturn
HarborSdio::doSynchronize(UInt64 block, UInt64 nblks, IOStorageSynchronizeOptions options)
{
    (void)block;
    (void)nblks;
    (void)options;
    return fCardReady ? kIOReturnSuccess : kIOReturnNoMedia;
}

IOReturn
HarborSdio::doEjectMedia(void)
{
    return kIOReturnUnsupported;
}

IOReturn
HarborSdio::doFormatMedia(UInt64 byteCapacity)
{
    (void)byteCapacity;
    return kIOReturnUnsupported;
}

UInt32
HarborSdio::doGetFormatCapacities(UInt64 *capacities, UInt32 capacitiesMaxCount) const
{
    if (capacities != NULL && capacitiesMaxCount != 0) {
        capacities[0] = fBlocks * BLOCK_SIZE;
    }
    return 1;
}

char *
HarborSdio::getVendorString(void)
{
    return fVendor;
}

char *
HarborSdio::getProductString(void)
{
    return fProduct;
}

char *
HarborSdio::getRevisionString(void)
{
    return fRevision;
}

char *
HarborSdio::getAdditionalDeviceInfoString(void)
{
    return fInfo;
}

IOReturn
HarborSdio::reportBlockSize(UInt64 *blockSize)
{
    if (blockSize == NULL) {
        return kIOReturnBadArgument;
    }
    *blockSize = BLOCK_SIZE;
    return kIOReturnSuccess;
}

IOReturn
HarborSdio::reportEjectability(bool *isEjectable)
{
    if (isEjectable != NULL) {
        *isEjectable = false;
    }
    return kIOReturnSuccess;
}

IOReturn
HarborSdio::reportMaxValidBlock(UInt64 *maxBlock)
{
    if (maxBlock == NULL) {
        return kIOReturnBadArgument;
    }
    *maxBlock = fBlocks != 0 ? fBlocks - 1 : 0;
    return kIOReturnSuccess;
}

// The card is removable, but v1 does not see a card change.
IOReturn
HarborSdio::reportMediaState(bool *mediaPresent, bool *changedState)
{
    if (mediaPresent != NULL) {
        *mediaPresent = fCardReady;
    }
    if (changedState != NULL) {
        *changedState = false;
    }
    return kIOReturnSuccess;
}

IOReturn
HarborSdio::reportRemovability(bool *isRemovable)
{
    if (isRemovable != NULL) {
        *isRemovable = true;
    }
    return kIOReturnSuccess;
}

IOReturn
HarborSdio::reportWriteProtection(bool *isWriteProtected)
{
    if (isWriteProtected != NULL) {
        *isWriteProtected = fWriteProtected;
    }
    return kIOReturnSuccess;
}

IOReturn
HarborSdio::getWriteCacheState(bool *enabled)
{
    if (enabled != NULL) {
        *enabled = false;
    }
    return kIOReturnSuccess;
}
