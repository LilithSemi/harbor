// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_I2C_H
#define _HARBOR_I2C_H

#include <IOKit/IOCommandGate.h>
#include <IOKit/IOFilterInterruptEventSource.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOWorkLoop.h>
#include <libkern/c++/OSSharedPtr.h>

#include "PDI2CController.h"

// HarborI2cController registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_I2C_CTRL     0x00
#define HARBOR_I2C_STATUS   0x08
#define HARBOR_I2C_DATA     0x10
#define HARBOR_I2C_PRESCALE 0x20
#define HARBOR_I2C_CMD      0x28
#define HARBOR_I2C_REG_SIZE 0x30

#define HARBOR_I2C_CTRL_ENABLE 0x01
#define HARBOR_I2C_CTRL_IRQ    0x02

#define HARBOR_I2C_STATUS_BUSY       0x01
#define HARBOR_I2C_STATUS_ACK        0x02
#define HARBOR_I2C_STATUS_ARB_LOST   0x04
#define HARBOR_I2C_STATUS_DONE       0x20
#define HARBOR_I2C_STATUS_REJECTED   0x40
#define HARBOR_I2C_STATUS_ABORT_DONE 0x80
#define HARBOR_I2C_STATUS_BUS_STUCK  0x100

#define HARBOR_I2C_CMD_START 0x01
#define HARBOR_I2C_CMD_STOP  0x02
#define HARBOR_I2C_CMD_WRITE 0x04
#define HARBOR_I2C_CMD_READ  0x08
#define HARBOR_I2C_CMD_NACK  0x10
#define HARBOR_I2C_CMD_ABORT 0x20

// The I2C master of a Harbor SoC.
class HarborI2C : public PDI2CController
{
    OSDeclareDefaultStructors(HarborI2C)

private:
    IOService *fProvider;
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;
    // The gate and the interrupt use a private work loop. A client can call
    // transfer from the work loop of PDI2CController and its wakeup comes
    // from this loop.
    OSSharedPtr<IOWorkLoop> fWorkLoop;
    OSSharedPtr<IOCommandGate> fGate;
    OSSharedPtr<IOFilterInterruptEventSource> fInterrupt;
    bool fGateAdded;
    bool fInterruptAdded;
    UInt32 fInputHz;
    UInt32 fBusHz;
    UInt32 fPrescale;
    UInt32 fByteUs;

    // These change only with the gate closed.
    UInt32 fInFlight;
    bool fDone;
    bool fStopping;
    bool fBusOpen;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    bool setupInterrupt(void);
    void teardown(void);
    bool interruptFilter(IOFilterInterruptEventSource *sender);
    void interruptOccurred(IOInterruptEventSource *sender, int count);
    IOReturn gatedStop(void *arg0, void *arg1, void *arg2, void *arg3);
    IOReturn gatedTransfer(void *arg0, void *arg1, void *arg2, void *arg3);
    IOReturn runTransfer(const void *transfer);
    UInt32 pollIdle(UInt32 timeoutUs);
    IOReturn abortBus(void);
    IOReturn prepareBus(UInt32 timeoutUs);
    IOReturn runCommand(UInt32 cmd, UInt32 timeoutUs, UInt32 *status);
    IOReturn sendByte(UInt32 cmd, UInt8 byte, UInt32 timeoutUs);
    IOReturn closeBus(UInt32 timeoutUs);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

protected:
    virtual IOReturn transferLocked(UInt8 addr, const UInt8 *tx, UInt32 txLen, UInt8 *rx, UInt32 rxLen,
        UInt32 timeoutUs, IOOptionBits options) APPLE_KEXT_OVERRIDE;
};

#endif
