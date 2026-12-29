// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <IOKit/IOWorkLoop.h>
#include <kern/clock.h>
#include <libkern/OSByteOrder.h>

#include "HarborI2C.h"

OSDefineMetaClassAndStructors(HarborI2C, PDI2CController)

#define DEFAULT_BUS_HZ 100000
#define MAX_BUS_HZ     1000000
#define MAX_PRESCALE   0xFFFF
#define STOP_WAIT_US   10000

struct HarborI2CTransfer {
    UInt8 addr;
    const UInt8 *tx;
    UInt32 txLen;
    UInt8 *rx;
    UInt32 rxLen;
    UInt32 timeoutUs;
    IOOptionBits options;
};

static UInt32
readCell(IOService *provider, const char *key)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return 0;
    }
    return *(const UInt32 *)data->getBytesNoCopy();
}

// One SCL period is 4 * (PRESCALE + 1) + 3 input clocks when no slave
// stretches the clock. This gives the smallest PRESCALE that does not go
// faster than busHz. The caller clamps it to MAX_PRESCALE.
static UInt64
prescaleFor(UInt32 inputHz, UInt32 busHz)
{
    UInt64 cycles = ((UInt64)inputHz + busHz - 1) / busHz;
    if (cycles < 8) {
        return 0;
    }
    return cycles / 4 - 1;
}

UInt32
HarborI2C::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborI2C::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

bool
HarborI2C::init(OSDictionary *properties)
{
    if (!PDI2CController::init(properties)) {
        return false;
    }
    fProvider = NULL;
    fRegs = NULL;
    fGateAdded = false;
    fInterruptAdded = false;
    fInputHz = 0;
    fBusHz = 0;
    fPrescale = 0;
    fByteUs = 0;
    fInFlight = 0;
    fDone = false;
    fStopping = false;
    fBusOpen = false;
    return true;
}

void
HarborI2C::free(void)
{
    fInterrupt.reset();
    fGate.reset();
    fWorkLoop.reset();
    fMap.reset();
    PDI2CController::free();
}

bool
HarborI2C::start(IOService *provider)
{
    if (!PDI2CController::start(provider)) {
        return false;
    }
    fProvider = provider;

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_I2C_REG_SIZE) {
        IOLog("HarborI2C: %s has no register window\n", provider->getName());
        fMap.reset();
        return false;
    }

    fInputHz = readCell(provider, "harbor,input-clock-hz");
    if (fInputHz == 0) {
        IOLog("HarborI2C: %s has no harbor,input-clock-hz, the SCL rate is unknown\n", provider->getName());
        fMap.reset();
        return false;
    }
    fBusHz = readCell(provider, "clock-frequency");
    if (fBusHz == 0) {
        fBusHz = DEFAULT_BUS_HZ;
    } else if (fBusHz > MAX_BUS_HZ) {
        IOLog("HarborI2C: clock-frequency %u is too fast, %u is used\n", fBusHz, MAX_BUS_HZ);
        fBusHz = MAX_BUS_HZ;
    }
    UInt64 prescale = prescaleFor(fInputHz, fBusHz);
    if (prescale > MAX_PRESCALE) {
        IOLog("HarborI2C: %u Hz is too slow for a %u Hz input clock, prescale %u is used\n", fBusHz, fInputHz,
            MAX_PRESCALE);
        prescale = MAX_PRESCALE;
    }
    fPrescale = (UInt32)prescale;
    UInt64 period = 4 * ((UInt64)fPrescale + 1) + 3;
    fByteUs = (UInt32)((9 * period * 1000000 + fInputHz - 1) / fInputHz);

    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    if (readReg(HARBOR_I2C_STATUS) == 0xFFFFFFFF) {
        IOLog("HarborI2C: %s reads all ones, the link is down\n", provider->getName());
        teardown();
        return false;
    }
    writeReg(HARBOR_I2C_CTRL, 0);
    writeReg(HARBOR_I2C_PRESCALE, fPrescale);
    writeReg(HARBOR_I2C_STATUS, 0);

    fWorkLoop.reset(IOWorkLoop::workLoop(), OSNoRetain);
    if (!fWorkLoop) {
        IOLog("HarborI2C: no memory for the work loop\n");
        teardown();
        return false;
    }
    fGate.reset(IOCommandGate::commandGate(this), OSNoRetain);
    if (!fGate) {
        IOLog("HarborI2C: no memory for the command gate\n");
        teardown();
        return false;
    }
    if (fWorkLoop->addEventSource(fGate.get()) != kIOReturnSuccess) {
        IOLog("HarborI2C: could not add the command gate to the work loop\n");
        teardown();
        return false;
    }
    fGateAdded = true;

    bool irq = setupInterrupt();
    writeReg(HARBOR_I2C_CTRL, HARBOR_I2C_CTRL_ENABLE | (irq ? HARBOR_I2C_CTRL_IRQ : 0));

    registerService();
    UInt32 devices = publishDevices(provider);
    IOLog("HarborI2C: %u Hz bus from %u Hz, prescale %u, %s, %u device(s)\n", fBusHz, fInputHz, fPrescale,
        irq ? "interrupt driven" : "polled", devices);
    return true;
}

bool
HarborI2C::setupInterrupt(void)
{
    if (fProvider->getProperty(gIOInterruptSpecifiersKey) == NULL) {
        IOLog("HarborI2C: %s has no interrupt, polled\n", fProvider->getName());
        return false;
    }
    fInterrupt.reset(
        IOFilterInterruptEventSource::filterInterruptEventSource(this,
            OSMemberFunctionCast(IOInterruptEventSource::Action, this, &HarborI2C::interruptOccurred),
            OSMemberFunctionCast(IOFilterInterruptEventSource::Filter, this, &HarborI2C::interruptFilter),
            fProvider, 0),
        OSNoRetain);
    if (!fInterrupt) {
        IOLog("HarborI2C: could not register the interrupt of %s, polled\n", fProvider->getName());
        return false;
    }
    if (fWorkLoop->addEventSource(fInterrupt.get()) != kIOReturnSuccess) {
        IOLog("HarborI2C: could not add the interrupt to the work loop, polled\n");
        fInterrupt.reset();
        return false;
    }
    fInterruptAdded = true;
    fInterrupt->enable();
    return true;
}

// After this, no transfer or interrupt touches the registers.
void
HarborI2C::teardown(void)
{
    if (fGateAdded) {
        fGate->runAction(OSMemberFunctionCast(IOCommandGate::Action, this, &HarborI2C::gatedStop));
    } else if (fRegs != NULL) {
        writeReg(HARBOR_I2C_CTRL, 0);
        fRegs = NULL;
    }
    if (fInterruptAdded) {
        fInterrupt->disable();
        fWorkLoop->removeEventSource(fInterrupt.get());
        fInterruptAdded = false;
    }
    fInterrupt.reset();
    if (fGateAdded) {
        fWorkLoop->removeEventSource(fGate.get());
        fGateAdded = false;
    }
    fMap.reset();
}

void
HarborI2C::stop(IOService *provider)
{
    teardown();
    PDI2CController::stop(provider);
}

IOReturn
HarborI2C::gatedStop(void *arg0, void *arg1, void *arg2, void *arg3)
{
    (void)arg0;
    (void)arg1;
    (void)arg2;
    (void)arg3;

    fStopping = true;
    fGate->commandWakeup(&fDone);
    while (fInFlight != 0) {
        fGate->commandSleep(&fInFlight, THREAD_UNINT);
    }
    if (fRegs == NULL) {
        return kIOReturnSuccess;
    }

    // CTRL 0 releases SCL and SDA in the middle of a byte, so end the
    // command and close the bus first.
    UInt32 waitUs = 4 * fByteUs > STOP_WAIT_US ? 4 * fByteUs : STOP_WAIT_US;
    UInt32 status = pollIdle(waitUs);
    if (status != 0xFFFFFFFF && (status & HARBOR_I2C_STATUS_BUSY) != 0) {
        abortBus();
        status = readReg(HARBOR_I2C_STATUS);
    }
    if (status != 0xFFFFFFFF && (status & HARBOR_I2C_STATUS_BUSY) == 0 && fBusOpen) {
        writeReg(HARBOR_I2C_STATUS, 0);
        writeReg(HARBOR_I2C_CMD, HARBOR_I2C_CMD_STOP);
        status = pollIdle(waitUs);
        fBusOpen = false;
    }
    if (status != 0xFFFFFFFF && (status & HARBOR_I2C_STATUS_BUSY) != 0) {
        IOLog("HarborI2C: the controller is still busy at stop, the bus can stay held\n");
    }
    writeReg(HARBOR_I2C_CTRL, 0);
    fRegs = NULL;
    return kIOReturnSuccess;
}

// Runs at interrupt level. The interrupt is a level line from cmd_done and
// abort_done, so the filter clears both before the line is unmasked again.
// bus_stuck stays set for the thread that ran the abort.
bool
HarborI2C::interruptFilter(IOFilterInterruptEventSource *sender)
{
    (void)sender;

    volatile UInt8 *regs = fRegs;
    if (regs == NULL) {
        return false;
    }
    UInt32 status = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_I2C_STATUS));
    if (status == 0xFFFFFFFF || (status & (HARBOR_I2C_STATUS_DONE | HARBOR_I2C_STATUS_ABORT_DONE)) == 0) {
        return false;
    }
    *(volatile UInt32 *)(regs + HARBOR_I2C_STATUS) = OSSwapHostToLittleInt32(HARBOR_I2C_STATUS_ABORT_DONE);
    return true;
}

void
HarborI2C::interruptOccurred(IOInterruptEventSource *sender, int count)
{
    (void)sender;
    (void)count;

    fDone = true;
    fGate->commandWakeup(&fDone);
}

UInt32
HarborI2C::pollIdle(UInt32 timeoutUs)
{
    UInt32 status = readReg(HARBOR_I2C_STATUS);
    for (UInt32 waited = 0;
        status != 0xFFFFFFFF && (status & HARBOR_I2C_STATUS_BUSY) != 0 && waited < timeoutUs; waited++) {
        IODelay(1);
        status = readReg(HARBOR_I2C_STATUS);
    }
    return status;
}

// Stops the running command and lets the controller free the bus. Gives
// kIOReturnOffline when the bus is still stuck at the end. The abort does no
// arbitration, so it is not safe while another master uses the bus.
IOReturn
HarborI2C::abortBus(void)
{
    UInt32 waitUs = 40 * fByteUs > STOP_WAIT_US ? 40 * fByteUs : STOP_WAIT_US;

    writeReg(HARBOR_I2C_STATUS, HARBOR_I2C_STATUS_ABORT_DONE | HARBOR_I2C_STATUS_BUS_STUCK);
    writeReg(HARBOR_I2C_CMD, HARBOR_I2C_CMD_ABORT);
    UInt32 status = pollIdle(waitUs);
    fBusOpen = false;
    if (status == 0xFFFFFFFF) {
        return kIOReturnNotResponding;
    }
    if ((status & HARBOR_I2C_STATUS_BUSY) != 0) {
        // CTRL 0 cancels the command and lets go of both lines.
        writeReg(HARBOR_I2C_CTRL, 0);
        writeReg(HARBOR_I2C_CTRL, HARBOR_I2C_CTRL_ENABLE | (fInterruptAdded ? HARBOR_I2C_CTRL_IRQ : 0));
        writeReg(HARBOR_I2C_STATUS, HARBOR_I2C_STATUS_ABORT_DONE);
        return kIOReturnTimeout;
    }
    writeReg(HARBOR_I2C_STATUS, HARBOR_I2C_STATUS_ABORT_DONE);
    return (status & HARBOR_I2C_STATUS_BUS_STUCK) != 0 ? kIOReturnOffline : kIOReturnSuccess;
}

// Runs one CMD sequence and gives the STATUS it ended with. A command that
// does not finish in time is aborted, which also frees the bus.
IOReturn
HarborI2C::runCommand(UInt32 cmd, UInt32 timeoutUs, UInt32 *status)
{
    if (fStopping || fRegs == NULL) {
        return kIOReturnAborted;
    }
    writeReg(HARBOR_I2C_STATUS, 0);
    fDone = false;
    writeReg(HARBOR_I2C_CMD, cmd);

    UInt32 value = readReg(HARBOR_I2C_STATUS);
    if (value == 0xFFFFFFFF) {
        return kIOReturnNotResponding;
    }
    if ((value & HARBOR_I2C_STATUS_REJECTED) != 0) {
        writeReg(HARBOR_I2C_STATUS, 0);
        IOLog("HarborI2C: command 0x%02x was rejected, status 0x%02x\n", cmd, value);
        return kIOReturnIOError;
    }

    if (fInterruptAdded) {
        // An interrupt from an earlier command can set fDone late, so busy
        // decides if the command is done.
        AbsoluteTime deadline;
        clock_interval_to_deadline(timeoutUs, kMicrosecondScale, &deadline);
        while (value != 0xFFFFFFFF && (value & HARBOR_I2C_STATUS_BUSY) != 0 && !fStopping) {
            if (!fDone && fGate->commandSleep(&fDone, deadline, THREAD_UNINT) == THREAD_TIMED_OUT) {
                value = readReg(HARBOR_I2C_STATUS);
                break;
            }
            fDone = false;
            value = readReg(HARBOR_I2C_STATUS);
        }
        if (fStopping) {
            return kIOReturnAborted;
        }
    } else if (value != 0xFFFFFFFF && (value & HARBOR_I2C_STATUS_BUSY) != 0) {
        value = pollIdle(timeoutUs);
    }

    if (value == 0xFFFFFFFF) {
        return kIOReturnNotResponding;
    }
    if ((value & HARBOR_I2C_STATUS_BUSY) != 0) {
        IOReturn ret = abortBus();
        return ret == kIOReturnSuccess ? kIOReturnTimeout : ret;
    }
    writeReg(HARBOR_I2C_STATUS, 0);
    if ((value & HARBOR_I2C_STATUS_ARB_LOST) != 0) {
        // The controller let go of both lines and the other master has the bus.
        fBusOpen = false;
        return kIOReturnBusy;
    }
    if ((cmd & HARBOR_I2C_CMD_STOP) != 0) {
        fBusOpen = false;
    } else if ((cmd & HARBOR_I2C_CMD_START) != 0) {
        fBusOpen = true;
    }
    *status = value;
    return kIOReturnSuccess;
}

IOReturn
HarborI2C::sendByte(UInt32 cmd, UInt8 byte, UInt32 timeoutUs)
{
    UInt32 status = 0;

    if (fRegs == NULL) {
        return kIOReturnAborted;
    }
    writeReg(HARBOR_I2C_DATA, byte);
    IOReturn ret = runCommand(cmd, timeoutUs, &status);
    if (ret == kIOReturnSuccess && (status & HARBOR_I2C_STATUS_ACK) == 0) {
        ret = kIOReturnNoDevice;
    }
    return ret;
}

IOReturn
HarborI2C::closeBus(UInt32 timeoutUs)
{
    UInt32 status;
    IOReturn ret = runCommand(HARBOR_I2C_CMD_STOP, timeoutUs, &status);
    if (ret != kIOReturnSuccess && ret != kIOReturnAborted) {
        IOLog("HarborI2C: STOP failed, 0x%08x\n", ret);
    }
    return ret;
}

// Aborts a command that is still running or a stuck bus, then closes a bus
// that an earlier transfer left open.
IOReturn
HarborI2C::prepareBus(UInt32 timeoutUs)
{
    if (fStopping || fRegs == NULL) {
        return kIOReturnAborted;
    }
    UInt32 status = pollIdle(timeoutUs);
    if (status == 0xFFFFFFFF) {
        return kIOReturnNotResponding;
    }
    if ((status & (HARBOR_I2C_STATUS_BUSY | HARBOR_I2C_STATUS_BUS_STUCK)) != 0) {
        IOReturn ret = abortBus();
        if (ret != kIOReturnSuccess) {
            IOLog("HarborI2C: the bus is still stuck, 0x%08x\n", ret);
            return ret;
        }
    }
    writeReg(HARBOR_I2C_STATUS, 0);
    return fBusOpen ? closeBus(timeoutUs) : kIOReturnSuccess;
}

// A write sends the address and the tx bytes. A read sends a START (a
// repeated START after a write) with the read address, then takes rxLen
// bytes and gives a NACK to the last one. A transfer with no bytes sends
// only the write address, which finds out if a device is there.
IOReturn
HarborI2C::runTransfer(const void *transfer)
{
    const HarborI2CTransfer *t = (const HarborI2CTransfer *)transfer;
    UInt32 timeoutUs = t->timeoutUs > 4 * fByteUs ? t->timeoutUs : 4 * fByteUs;
    const char *phase = "address";
    UInt32 status;

    IOReturn ret = prepareBus(timeoutUs);
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    if (t->txLen == 0 && t->rxLen == 0) {
        ret = sendByte(HARBOR_I2C_CMD_START | HARBOR_I2C_CMD_WRITE | HARBOR_I2C_CMD_STOP,
            (UInt8)(t->addr << 1), timeoutUs);
    }
    if (t->txLen != 0) {
        ret = sendByte(HARBOR_I2C_CMD_START | HARBOR_I2C_CMD_WRITE, (UInt8)(t->addr << 1), timeoutUs);
        for (UInt32 i = 0; i < t->txLen && ret == kIOReturnSuccess; i++) {
            UInt32 cmd = HARBOR_I2C_CMD_WRITE;
            if (i == t->txLen - 1 && t->rxLen == 0) {
                cmd |= HARBOR_I2C_CMD_STOP;
            }
            phase = "write";
            ret = sendByte(cmd, t->tx[i], timeoutUs);
        }
    }
    if (t->rxLen != 0 && ret == kIOReturnSuccess) {
        phase = "address";
        ret = sendByte(HARBOR_I2C_CMD_START | HARBOR_I2C_CMD_WRITE, (UInt8)((t->addr << 1) | 1), timeoutUs);
        for (UInt32 i = 0; i < t->rxLen && ret == kIOReturnSuccess; i++) {
            UInt32 cmd = HARBOR_I2C_CMD_READ;
            if (i == t->rxLen - 1) {
                cmd |= HARBOR_I2C_CMD_NACK | HARBOR_I2C_CMD_STOP;
            }
            phase = "read";
            ret = runCommand(cmd, timeoutUs, &status);
            if (ret == kIOReturnSuccess) {
                t->rx[i] = (UInt8)readReg(HARBOR_I2C_DATA);
            }
        }
    }

    if (ret == kIOReturnSuccess || ret == kIOReturnAborted) {
        return ret;
    }
    if (ret != kIOReturnTimeout && ret != kIOReturnNotResponding && fBusOpen) {
        closeBus(timeoutUs);
    }
    if ((t->options & kPDI2CTransferQuiet) == 0) {
        const char *why = "failed";
        if (ret == kIOReturnNoDevice) {
            why = "got a NACK";
        } else if (ret == kIOReturnBusy) {
            why = "lost arbitration";
        } else if (ret == kIOReturnTimeout) {
            why = "timed out";
        } else if (ret == kIOReturnOffline) {
            why = "found a stuck bus";
        } else if (ret == kIOReturnNotResponding) {
            why = "read all ones, the link is down";
        }
        IOLog("HarborI2C: %s of 0x%02x %s\n", phase, t->addr, why);
    }
    return ret;
}

IOReturn
HarborI2C::gatedTransfer(void *arg0, void *arg1, void *arg2, void *arg3)
{
    (void)arg1;
    (void)arg2;
    (void)arg3;

    if (fStopping || fRegs == NULL) {
        return kIOReturnNotAttached;
    }
    fInFlight++;
    IOReturn ret = runTransfer(arg0);
    fInFlight--;
    if (fStopping) {
        fGate->commandWakeup(&fInFlight);
    }
    return ret;
}

IOReturn
HarborI2C::transferLocked(UInt8 addr, const UInt8 *tx, UInt32 txLen, UInt8 *rx, UInt32 rxLen,
    UInt32 timeoutUs, IOOptionBits options)
{
    if (addr > 0x7F || (txLen != 0 && tx == NULL) || (rxLen != 0 && rx == NULL)) {
        return kIOReturnBadArgument;
    }
    if (!fGate) {
        return kIOReturnNotReady;
    }
    HarborI2CTransfer t = { addr, tx, txLen, rx, rxLen, timeoutUs, options };
    return fGate->runAction(OSMemberFunctionCast(IOCommandGate::Action, this, &HarborI2C::gatedTransfer), &t);
}
