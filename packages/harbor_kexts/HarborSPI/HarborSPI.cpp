// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <kern/clock.h>
#include <libkern/OSByteOrder.h>

#include "HarborSPI.h"

OSDefineMetaClassAndStructors(HarborSPI, PDSPIController)

#define MAX_DIVIDER 0xFFFF
#define IDLE_BYTE   0xFF
#define SPIN_READS  64

static UInt32
readCell(IOService *provider, const char *key)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return 0;
    }
    return *(const UInt32 *)data->getBytesNoCopy();
}

// SCK is inputHz / (2 * (DIVIDER + 1)). This gives the smallest DIVIDER
// that does not go faster than hz. The caller clamps it to MAX_DIVIDER.
static UInt64
dividerFor(UInt32 inputHz, UInt32 hz)
{
    UInt64 half = ((UInt64)inputHz + 2 * (UInt64)hz - 1) / (2 * (UInt64)hz);
    return half <= 1 ? 0 : half - 1;
}

UInt32
HarborSPI::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborSPI::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

bool
HarborSPI::init(OSDictionary *properties)
{
    if (!PDSPIController::init(properties)) {
        return false;
    }
    fRegs = NULL;
    fInputHz = 0;
    fChipSelects = 0;
    fInterruptAdded = false;
    fStopping = false;
    fWake = false;
    fCtrl = 0;
    fDivider = 0;
    fSelected = 0;
    fHaveSetup = false;
    fRegsLock = IOLockAlloc();
    if (fRegsLock == NULL) {
        IOLog("HarborSPI: no memory for the register lock\n");
        return false;
    }
    return true;
}

void
HarborSPI::free(void)
{
    fInterrupt.reset();
    fWorkLoop.reset();
    fMap.reset();
    if (fRegsLock != NULL) {
        IOLockFree(fRegsLock);
        fRegsLock = NULL;
    }
    PDSPIController::free();
}

bool
HarborSPI::start(IOService *provider)
{
    if (!PDSPIController::start(provider)) {
        return false;
    }

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_SPI_REG_SIZE) {
        IOLog("HarborSPI: %s has no register window\n", provider->getName());
        fMap.reset();
        return false;
    }

    fInputHz = readCell(provider, "clock-frequency");
    if (fInputHz == 0) {
        IOLog("HarborSPI: %s has no clock-frequency, the SCK rate is unknown\n", provider->getName());
        fMap.reset();
        return false;
    }
    fChipSelects = readCell(provider, "num-cs");
    if (fChipSelects == 0) {
        fChipSelects = 1;
    } else if (fChipSelects > HARBOR_SPI_MAX_CS) {
        IOLog("HarborSPI: num-cs %u is more than %u, %u are used\n", fChipSelects, HARBOR_SPI_MAX_CS,
            HARBOR_SPI_MAX_CS);
        fChipSelects = HARBOR_SPI_MAX_CS;
    }

    IOLockLock(fRegsLock);
    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    UInt32 status = readReg(HARBOR_SPI_STATUS);
    if (status == 0xFFFFFFFF) {
        fRegs = NULL;
        IOLockUnlock(fRegsLock);
        IOLog("HarborSPI: %s reads all ones, the link is down\n", provider->getName());
        fMap.reset();
        return false;
    }
    writeReg(HARBOR_SPI_CS, 0);
    writeReg(HARBOR_SPI_CTRL, HARBOR_SPI_CTRL_ENABLE);
    if ((status & HARBOR_SPI_STATUS_RX_READY) != 0) {
        (void)readReg(HARBOR_SPI_DATA);
    }
    fSelected = 0;
    fHaveSetup = false;
    writeReg(HARBOR_SPI_IRQ_EN, 0);
    IOLockUnlock(fRegsLock);

    bool irq = setupInterrupt(provider);
    registerService();
    IOLog("HarborSPI: %u Hz input clock, %u chip select(s), %s\n", fInputHz, fChipSelects,
        irq ? "interrupt driven" : "polled");
    return true;
}

bool
HarborSPI::setupInterrupt(IOService *provider)
{
    if (provider->getProperty(gIOInterruptSpecifiersKey) == NULL) {
        return false;
    }
    fWorkLoop.reset(IOWorkLoop::workLoop(), OSNoRetain);
    if (!fWorkLoop) {
        return false;
    }
    fInterrupt.reset(
        IOFilterInterruptEventSource::filterInterruptEventSource(this,
            OSMemberFunctionCast(IOInterruptEventSource::Action, this, &HarborSPI::interruptOccurred),
            OSMemberFunctionCast(IOFilterInterruptEventSource::Filter, this, &HarborSPI::interruptFilter),
            provider, 0),
        OSNoRetain);
    if (!fInterrupt) {
        IOLog("HarborSPI: could not register the interrupt of %s, polled\n", provider->getName());
        return false;
    }
    if (fWorkLoop->addEventSource(fInterrupt.get()) != kIOReturnSuccess) {
        IOLog("HarborSPI: could not add the interrupt to the work loop, polled\n");
        fInterrupt.reset();
        return false;
    }
    fInterruptAdded = true;
    fInterrupt->enable();
    return true;
}

// Runs at interrupt level. The line is level, so the filter turns the
// interrupt off. The waiting thread turns it on again for the next byte.
bool
HarborSPI::interruptFilter(IOFilterInterruptEventSource *sender)
{
    (void)sender;

    volatile UInt8 *regs = fRegs;
    if (regs == NULL) {
        return false;
    }
    UInt32 status = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_SPI_STATUS));
    UInt32 enabled = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_SPI_IRQ_EN));
    if (status == 0xFFFFFFFF || (status & enabled & HARBOR_SPI_STATUS_RX_READY) == 0) {
        return false;
    }
    *(volatile UInt32 *)(regs + HARBOR_SPI_IRQ_EN) = 0;
    return true;
}

void
HarborSPI::interruptOccurred(IOInterruptEventSource *sender, int count)
{
    (void)sender;
    (void)count;

    IOLockLock(fRegsLock);
    fWake = true;
    IOLockWakeup(fRegsLock, &fWake, true);
    IOLockUnlock(fRegsLock);
}

void
HarborSPI::stop(IOService *provider)
{
    // A transfer that sleeps for the interrupt wakes up and ends.
    IOLockLock(fRegsLock);
    bool hadInterrupt = fInterruptAdded;
    fStopping = true;
    fInterruptAdded = false;
    if (fRegs != NULL) {
        writeReg(HARBOR_SPI_IRQ_EN, 0);
    }
    fWake = true;
    IOLockWakeup(fRegsLock, &fWake, true);
    IOLockUnlock(fRegsLock);
    if (hadInterrupt) {
        fInterrupt->disable();
        fWorkLoop->removeEventSource(fInterrupt.get());
    }
    IOLockLock(fRegsLock);
    if (fRegs != NULL) {
        writeReg(HARBOR_SPI_CS, 0);
        writeReg(HARBOR_SPI_CTRL, 0);
        fRegs = NULL;
    }
    fSelected = 0;
    IOLockUnlock(fRegsLock);
    fMap.reset();
    PDSPIController::stop(provider);
}

void
HarborSPI::deselect(void)
{
    if (fRegs != NULL) {
        writeReg(HARBOR_SPI_CS, 0);
    }
    fSelected = 0;
}

// Sleeps until rx_ready raises the interrupt. Call with fRegsLock held.
IOReturn
HarborSPI::waitInterrupt(UInt32 timeoutUs, UInt32 *status)
{
    AbsoluteTime deadline;
    IOReturn ret = kIOReturnSuccess;

    clock_interval_to_deadline(timeoutUs, kMicrosecondScale, &deadline);
    for (;;) {
        if (fStopping) {
            ret = kIOReturnAborted;
            break;
        }
        fWake = false;
        writeReg(HARBOR_SPI_IRQ_EN, HARBOR_SPI_IRQ_RX_READY);
        UInt32 value = readReg(HARBOR_SPI_STATUS);
        if (value == 0xFFFFFFFF) {
            ret = kIOReturnNotResponding;
            break;
        }
        if ((value & HARBOR_SPI_STATUS_BUSY) == 0) {
            *status = value;
            break;
        }
        if (IOLockSleepDeadline(fRegsLock, &fWake, deadline, THREAD_UNINT) == THREAD_TIMED_OUT) {
            value = readReg(HARBOR_SPI_STATUS);
            if (value != 0xFFFFFFFF && (value & HARBOR_SPI_STATUS_BUSY) == 0) {
                *status = value;
            } else {
                ret = value == 0xFFFFFFFF ? kIOReturnNotResponding : kIOReturnTimeout;
            }
            break;
        }
    }
    writeReg(HARBOR_SPI_IRQ_EN, 0);
    return ret;
}

// The shift engine has no stall condition, so a timeout here means the
// controller does not operate correctly.
IOReturn
HarborSPI::waitIdle(UInt32 timeoutUs, UInt32 *status)
{
    UInt32 spins = 0;
    UInt32 waited = 0;

    for (;;) {
        UInt32 value = readReg(HARBOR_SPI_STATUS);
        if (value == 0xFFFFFFFF) {
            return kIOReturnNotResponding;
        }
        if ((value & HARBOR_SPI_STATUS_BUSY) == 0) {
            *status = value;
            return kIOReturnSuccess;
        }
        if (spins >= SPIN_READS && fInterruptAdded) {
            return waitInterrupt(timeoutUs, status);
        }
        if (waited >= timeoutUs) {
            return kIOReturnTimeout;
        }
        if (spins < SPIN_READS) {
            spins++;
        } else {
            IODelay(1);
            waited++;
        }
    }
}

// Each byte goes out on MOSI while a byte comes in on MISO. A NULL tx sends
// 0xFF and a NULL rx drops what comes in.
IOReturn
HarborSPI::runTransfer(
    UInt8 chipSelect, const Device *device, const UInt8 *tx, UInt8 *rx, UInt32 length, IOOptionBits options)
{
    if (chipSelect >= fChipSelects) {
        return kIOReturnBadArgument;
    }
    if (device->wordSize != 8) {
        return kIOReturnUnsupported;
    }

    UInt64 wantDivider = dividerFor(fInputHz, device->frequency);
    UInt32 divider = wantDivider > MAX_DIVIDER ? MAX_DIVIDER : (UInt32)wantDivider;
    UInt32 ctrl = HARBOR_SPI_CTRL_ENABLE;
    if ((device->mode & 2) != 0) {
        ctrl |= HARBOR_SPI_CTRL_CPOL;
    }
    if ((device->mode & 1) != 0) {
        ctrl |= HARBOR_SPI_CTRL_CPHA;
    }
    UInt64 sckHz = (UInt64)fInputHz / (2 * ((UInt64)divider + 1));
    UInt64 byteUs = sckHz != 0 ? (8 * 1000000 + sckHz - 1) / sckHz : 1000000;
    UInt32 timeoutUs = (UInt32)(1000 + 100 * byteUs);

    UInt32 status;
    IOReturn ret = waitIdle(timeoutUs, &status);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if ((status & HARBOR_SPI_STATUS_RX_READY) != 0) {
        (void)readReg(HARBOR_SPI_DATA);
    }

    // CPOL sets the SCK idle level, so the mode changes only with no chip
    // select asserted.
    UInt32 mask = 1u << chipSelect;
    bool setup = !fHaveSetup || ctrl != fCtrl || divider != fDivider;
    if (fSelected != 0 && (fSelected != mask || setup)) {
        deselect();
    }
    if (setup) {
        if (wantDivider > MAX_DIVIDER) {
            IOLog("HarborSPI: %u Hz is too slow, chip select %u gets %llu Hz\n", device->frequency,
                chipSelect, sckHz);
        }
        writeReg(HARBOR_SPI_DIVIDER, divider);
        writeReg(HARBOR_SPI_CTRL, ctrl);
        fCtrl = ctrl;
        fDivider = divider;
        fHaveSetup = true;
    }
    if (fSelected == 0) {
        writeReg(HARBOR_SPI_CS, mask);
        fSelected = mask;
        IODelay(device->selectDelayUs);
    }

    for (UInt32 i = 0; i < length; i++) {
        writeReg(HARBOR_SPI_DATA, tx != NULL ? tx[i] : IDLE_BYTE);
        ret = waitIdle(timeoutUs, &status);
        if (ret != kIOReturnSuccess) {
            IOLog("HarborSPI: byte %u of %u on chip select %u failed, 0x%08x\n", i, length, chipSelect, ret);
            return ret;
        }
        if ((status & HARBOR_SPI_STATUS_RX_READY) == 0) {
            IOLog("HarborSPI: byte %u of %u on chip select %u has no rx data\n", i, length, chipSelect);
            return kIOReturnIOError;
        }
        UInt8 byte = (UInt8)readReg(HARBOR_SPI_DATA);
        if (rx != NULL) {
            rx[i] = byte;
        }
    }

    if ((options & kPDSPIKeepSelected) == 0) {
        deselect();
    }
    return kIOReturnSuccess;
}

IOReturn
HarborSPI::transferLocked(
    UInt8 chipSelect, const Device *device, const UInt8 *tx, UInt8 *rx, UInt32 length, IOOptionBits options)
{
    IOReturn ret;

    IOLockLock(fRegsLock);
    if (fRegs == NULL) {
        ret = kIOReturnNotAttached;
    } else {
        ret = runTransfer(chipSelect, device, tx, rx, length, options);
    }
    if (ret != kIOReturnSuccess) {
        deselect();
    }
    IOLockUnlock(fRegsLock);
    return ret;
}
