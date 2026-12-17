// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_SPI_H
#define _HARBOR_SPI_H

#include <IOKit/IOFilterInterruptEventSource.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOWorkLoop.h>
#include <libkern/c++/OSSharedPtr.h>

#include "PDSPIController.h"

// HarborSpiController registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_SPI_CTRL     0x00
#define HARBOR_SPI_STATUS   0x08
#define HARBOR_SPI_DATA     0x10
#define HARBOR_SPI_DIVIDER  0x18
#define HARBOR_SPI_CS       0x20
#define HARBOR_SPI_IRQ_EN   0x40
#define HARBOR_SPI_REG_SIZE 0x48

#define HARBOR_SPI_CTRL_ENABLE 0x01
#define HARBOR_SPI_CTRL_CPOL   0x02
#define HARBOR_SPI_CTRL_CPHA   0x04

#define HARBOR_SPI_STATUS_BUSY     0x01
#define HARBOR_SPI_STATUS_RX_READY 0x04

#define HARBOR_SPI_IRQ_RX_READY 0x04

#define HARBOR_SPI_MAX_CS 4

// The SPI master of a Harbor SoC. A byte that takes longer than a short poll
// is waited for with the rx_ready interrupt when the SoC has one.
class HarborSPI : public PDSPIController
{
    OSDeclareDefaultStructors(HarborSPI)

private:
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;
    IOLock *fRegsLock;
    UInt32 fInputHz;
    UInt32 fChipSelects;
    OSSharedPtr<IOWorkLoop> fWorkLoop;
    OSSharedPtr<IOFilterInterruptEventSource> fInterrupt;
    bool fInterruptAdded;
    bool fStopping;

    // These change only with fRegsLock held.
    UInt32 fCtrl;
    UInt32 fDivider;
    UInt32 fSelected;
    bool fHaveSetup;
    bool fWake;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    void deselect(void);
    IOReturn waitInterrupt(UInt32 timeoutUs, UInt32 *status);
    bool setupInterrupt(IOService *provider);
    bool interruptFilter(IOFilterInterruptEventSource *sender);
    void interruptOccurred(IOInterruptEventSource *sender, int count);
    IOReturn waitIdle(UInt32 timeoutUs, UInt32 *status);
    IOReturn runTransfer(UInt8 chipSelect, const Device *device, const UInt8 *tx, UInt8 *rx, UInt32 length,
        IOOptionBits options);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

protected:
    virtual IOReturn transferLocked(UInt8 chipSelect, const Device *device, const UInt8 *tx, UInt8 *rx,
        UInt32 length, IOOptionBits options) APPLE_KEXT_OVERRIDE;
};

#endif
