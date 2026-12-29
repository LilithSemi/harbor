// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_GPIO_H
#define _HARBOR_GPIO_H

#include <IOKit/IOInterruptController.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSSharedPtr.h>
#include <libkern/c++/OSSymbol.h>

// HarborGpio registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_GPIO_INPUT      0x00
#define HARBOR_GPIO_OUTPUT     0x08
#define HARBOR_GPIO_DIR        0x10
#define HARBOR_GPIO_IRQ_EN     0x18
#define HARBOR_GPIO_IRQ_STATUS 0x20
#define HARBOR_GPIO_IRQ_EDGE   0x28
#define HARBOR_GPIO_IRQ_FALL   0x30
#define HARBOR_GPIO_REG_SIZE   0x38

#define HARBOR_GPIO_MAX_PINS 32

// The GPIO controller of a Harbor SoC. It is the interrupt controller of its
// pins and gives pin access to HarborGPIOUserClient.
class HarborGPIO : public IOInterruptController
{
    OSDeclareDefaultStructors(HarborGPIO)

private:
    IOService *fProvider;
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;
    UInt32 fPins;
    IOSimpleLock *fLock;
    OSSharedPtr<const OSSymbol> fName;
    bool fIrqRegistered;
    bool fControllerRegistered;

    // Pin bit masks. All change under fLock.
    UInt32 fClaimed;
    UInt32 fLevel;
    UInt32 fVectorEnabled;
    UInt32 fUserIrq;
    UInt32 fActive;
    UInt32 fCount[HARBOR_GPIO_MAX_PINS];
    UInt8 fTrigger[HARBOR_GPIO_MAX_PINS];

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    void setBitLocked(UInt32 offset, UInt32 pin, bool set);
    void writeEnableLocked(void);
    void setTriggerLocked(UInt32 pin, bool edge, bool fall);
    void setPinEnabled(UInt32 pin, bool enabled);
    bool pinOfSource(IOService *nub, int source, UInt32 *pin);
    IOReturn parseSpecifier(IOService *nub, int source, UInt32 *pin, UInt32 *trigger);
    void teardown(void);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

    virtual IOReturn registerInterrupt(IOService *nub, int source, void *target, IOInterruptHandler handler,
        void *refCon) APPLE_KEXT_OVERRIDE;
    virtual IOReturn unregisterInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getInterruptType(IOService *nub, int source, int *interruptType) APPLE_KEXT_OVERRIDE;
    virtual IOReturn enableInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn disableInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn causeInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn handleInterrupt(void *refCon, IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual bool vectorCanBeShared(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual void initVector(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual void disableVectorHard(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual void enableVector(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;

    // Calls from HarborGPIOUserClient.
    IOReturn userReadPin(UInt32 pin, UInt32 *value);
    IOReturn userWritePin(UInt32 pin, UInt32 value);
    IOReturn userSetDirection(UInt32 pin, UInt32 output);
    IOReturn userSetIrq(UInt32 pin, UInt32 mode);
    IOReturn userTakeIrqCount(UInt32 pin, UInt32 *count);
};

#endif
