// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOPlatformExpert.h>
#include <libkern/OSByteOrder.h>
#include <libkern/libkern.h>

#include "HarborGPIO.h"
#include "HarborGPIOShared.h"

OSDefineMetaClassAndStructors(HarborGPIO, IOInterruptController)

// Trigger cells of an interrupt specifier, as in the device tree.
#define TRIGGER_RISE       1
#define TRIGGER_FALL       2
#define TRIGGER_LEVEL_HIGH 4
#define TRIGGER_LEVEL_LOW  8

static int
getTriggerType(UInt32 trigger)
{
    return (trigger & (TRIGGER_RISE | TRIGGER_FALL)) != 0 ? kIOInterruptTypeEdge : kIOInterruptTypeLevel;
}

UInt32
HarborGPIO::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborGPIO::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

// The set and clear helpers below need fLock and a mapped fRegs.
void
HarborGPIO::setBitLocked(UInt32 offset, UInt32 pin, bool set)
{
    UInt32 value = readReg(offset);
    value = set ? (value | (1u << pin)) : (value & ~(1u << pin));
    writeReg(offset, value);
}

void
HarborGPIO::writeEnableLocked(void)
{
    writeReg(HARBOR_GPIO_IRQ_EN, fVectorEnabled | fUserIrq);
}

// The SoC can latch a status bit while the trigger changes. Thus clear the
// status after the change.
void
HarborGPIO::setTriggerLocked(UInt32 pin, bool edge, bool fall)
{
    setBitLocked(HARBOR_GPIO_IRQ_EDGE, pin, edge);
    setBitLocked(HARBOR_GPIO_IRQ_FALL, pin, fall);
    writeReg(HARBOR_GPIO_IRQ_STATUS, 1u << pin);
}

void
HarborGPIO::setPinEnabled(UInt32 pin, bool enabled)
{
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (enabled) {
        fVectorEnabled |= 1u << pin;
    } else {
        fVectorEnabled &= ~(1u << pin);
    }
    if (fRegs != NULL) {
        writeEnableLocked();
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
}

bool
HarborGPIO::pinOfSource(IOService *nub, int source, UInt32 *pin)
{
    OSData *data = nub->_interruptSources[source].vectorData;
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return false;
    }
    *pin = *(const UInt32 *)data->getBytesNoCopy();
    return *pin < fPins;
}

// Gives the pin and trigger of a consumer interrupt. A missing or 0 trigger
// cell is a high level, which is the reset default of the SoC.
IOReturn
HarborGPIO::parseSpecifier(IOService *nub, int source, UInt32 *pin, UInt32 *trigger)
{
    OSArray *specs = OSDynamicCast(OSArray, nub->getProperty(gIOInterruptSpecifiersKey));
    OSData *spec = specs != NULL ? OSDynamicCast(OSData, specs->getObject((unsigned int)source)) : NULL;
    if (spec == NULL || spec->getLength() < sizeof(UInt32) || vectors == NULL) {
        return kIOReturnNoInterrupt;
    }
    const UInt32 *cells = (const UInt32 *)spec->getBytesNoCopy();
    *pin = cells[0];
    *trigger = spec->getLength() >= 2 * sizeof(UInt32) ? cells[1] : TRIGGER_LEVEL_HIGH;
    if (*pin >= fPins) {
        IOLog("HarborGPIO: %s asked for pin %u of %u\n", nub->getName(), *pin, fPins);
        return kIOReturnNoInterrupt;
    }
    if ((*trigger & TRIGGER_LEVEL_LOW) != 0) {
        IOLog("HarborGPIO: %s asked for a low level on pin %u, the SoC has no low level trigger\n",
            nub->getName(), *pin);
        return kIOReturnUnsupported;
    }
    if ((*trigger & (TRIGGER_RISE | TRIGGER_FALL | TRIGGER_LEVEL_HIGH)) == 0) {
        *trigger = TRIGGER_LEVEL_HIGH;
    }
    return kIOReturnSuccess;
}

bool
HarborGPIO::init(OSDictionary *properties)
{
    if (!IOInterruptController::init(properties)) {
        return false;
    }
    fProvider = NULL;
    fRegs = NULL;
    fPins = 0;
    fIrqRegistered = false;
    fControllerRegistered = false;
    fClaimed = 0;
    fLevel = 0;
    fVectorEnabled = 0;
    fUserIrq = 0;
    fActive = 0;
    bzero(fCount, sizeof(fCount));
    bzero(fTrigger, sizeof(fTrigger));
    vectors = NULL;
    fLock = IOSimpleLockAlloc();
    return fLock != NULL;
}

void
HarborGPIO::free(void)
{
    if (vectors != NULL) {
        for (UInt32 i = 0; i < HARBOR_GPIO_MAX_PINS; i++) {
            if (vectors[i].interruptLock != NULL) {
                IOLockFree(vectors[i].interruptLock);
            }
        }
        IODelete(vectors, IOInterruptVector, HARBOR_GPIO_MAX_PINS);
        vectors = NULL;
    }
    if (fLock != NULL) {
        IOSimpleLockFree(fLock);
        fLock = NULL;
    }
    fName.reset();
    IOInterruptController::free();
}

bool
HarborGPIO::start(IOService *provider)
{
    if (!IOInterruptController::start(provider)) {
        return false;
    }
    fProvider = provider;

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_GPIO_REG_SIZE) {
        IOLog("HarborGPIO: %s has no register window\n", provider->getName());
        fMap.reset();
        return false;
    }

    OSData *ngpios = OSDynamicCast(OSData, provider->getProperty("ngpios"));
    fPins = HARBOR_GPIO_MAX_PINS;
    if (ngpios != NULL && ngpios->getLength() >= sizeof(UInt32)) {
        fPins = *(const UInt32 *)ngpios->getBytesNoCopy();
    } else {
        IOLog("HarborGPIO: no ngpios property, %u pins are used\n", fPins);
    }
    if (fPins == 0 || fPins > HARBOR_GPIO_MAX_PINS) {
        IOLog("HarborGPIO: ngpios %u is not in the range 1 to %u\n", fPins, HARBOR_GPIO_MAX_PINS);
        fMap.reset();
        return false;
    }

    vectors = IONewZero(IOInterruptVector, HARBOR_GPIO_MAX_PINS);
    if (vectors == NULL) {
        fMap.reset();
        return false;
    }
    for (UInt32 i = 0; i < HARBOR_GPIO_MAX_PINS; i++) {
        vectors[i].interruptLock = IOLockAlloc();
        if (vectors[i].interruptLock == NULL) {
            fMap.reset();
            return false;
        }
    }

    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    writeEnableLocked();
    writeReg(HARBOR_GPIO_IRQ_STATUS, 0xFFFFFFFF);
    IOSimpleLockUnlockEnableInterrupt(fLock, is);

    IOInterruptAction action = OSMemberFunctionCast(IOInterruptAction, this, &HarborGPIO::handleInterrupt);
    if (provider->registerInterrupt(0, this, action, NULL) == kIOReturnSuccess) {
        fIrqRegistered = true;
    } else {
        IOLog("HarborGPIO: %s has no interrupt, pin interrupts are off\n", provider->getName());
    }

    if (fIrqRegistered) {
        // A device tree node has a phandle name, which its consumers use.
        if (provider->getProperty(gIODTPHandleKey) != NULL) {
            fName.reset(IODTInterruptControllerName(provider), OSNoRetain);
        }
        if (!fName) {
            char name[40];
            snprintf(name, sizeof(name), "HarborGPIO%016llX", (unsigned long long)getRegistryEntryID());
            fName.reset(OSSymbol::withCString(name), OSNoRetain);
        }
        if (!fName) {
            teardown();
            return false;
        }
        setProperty("InterruptControllerName", (OSObject *)fName.get());
        getPlatform()->registerInterruptController((OSSymbol *)fName.get(), this);
        fControllerRegistered = true;
        publishResource(fName.get(), this);
        provider->enableInterrupt(0);
    }

    setProperty("IOUserClientClass", "HarborGPIOUserClient");
    registerService();
    IOLog("HarborGPIO: %u pins%s\n", fPins, fIrqRegistered ? ", with interrupts" : "");
    return true;
}

// After this, no handler of this controller runs and no register access
// takes place.
void
HarborGPIO::teardown(void)
{
    if (fIrqRegistered) {
        fProvider->disableInterrupt(0);
        fProvider->unregisterInterrupt(0);
        fIrqRegistered = false;
    }
    if (fControllerRegistered) {
        getResourceService()->removeProperty(fName.get());
        getPlatform()->deregisterInterruptController((OSSymbol *)fName.get());
        fControllerRegistered = false;
    }

    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs != NULL) {
        writeReg(HARBOR_GPIO_IRQ_EN, 0);
        fRegs = NULL;
    }
    fVectorEnabled = 0;
    fUserIrq = 0;
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    fMap.reset();
}

void
HarborGPIO::stop(IOService *provider)
{
    teardown();
    IOInterruptController::stop(provider);
}

// Runs in the interrupt handler of the provider. Edge pins are cleared
// before their handler runs so that a new edge is not lost. Level pins are
// cleared after it, so the pin sets its status again if it is still high.
IOReturn
HarborGPIO::handleInterrupt(void *refCon, IOService *nub, int source)
{
    (void)refCon;
    (void)nub;
    (void)source;

    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs == NULL) {
        IOSimpleLockUnlockEnableInterrupt(fLock, is);
        return kIOReturnSuccess;
    }
    UInt32 status = readReg(HARBOR_GPIO_IRQ_STATUS);
    UInt32 user = status & fUserIrq;
    UInt32 take = status & fVectorEnabled & ~fActive;
    for (UInt32 pending = user; pending != 0; pending &= pending - 1) {
        UInt32 pin = (UInt32)__builtin_ctz(pending);
        if (fCount[pin] != 0xFFFFFFFF) {
            fCount[pin]++;
        }
    }
    fActive |= take;
    UInt32 early = (user | take) & ~fLevel;
    if (early != 0) {
        writeReg(HARBOR_GPIO_IRQ_STATUS, early);
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);

    for (UInt32 pending = take; pending != 0; pending &= pending - 1) {
        UInt32 pin = (UInt32)__builtin_ctz(pending);
        IOInterruptVector *vector = &vectors[pin];
        vector->interruptActive = 1;
        // OSMemoryBarrier is private KPI. This is the same full fence.
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        if (!vector->interruptDisabledSoft && vector->interruptRegistered) {
            vector->handler(vector->target, vector->refCon, vector->nub, vector->source);
        } else {
            is = IOSimpleLockLockDisableInterrupt(fLock);
            if (vector->interruptDisabledSoft || !vector->interruptRegistered) {
                vector->interruptDisabledHard = 1;
                fVectorEnabled &= ~(1u << pin);
                if (fRegs != NULL) {
                    writeEnableLocked();
                }
            }
            IOSimpleLockUnlockEnableInterrupt(fLock, is);
        }
        vector->interruptActive = 0;
    }

    if (take != 0) {
        is = IOSimpleLockLockDisableInterrupt(fLock);
        fActive &= ~take;
        UInt32 late = take & fLevel;
        if (late != 0 && fRegs != NULL) {
            writeReg(HARBOR_GPIO_IRQ_STATUS, late);
        }
        IOSimpleLockUnlockEnableInterrupt(fLock, is);
    }
    return kIOReturnSuccess;
}

IOReturn
HarborGPIO::registerInterrupt(
    IOService *nub, int source, void *target, IOInterruptHandler handler, void *refCon)
{
    UInt32 pin;
    UInt32 trigger;
    IOReturn ret = parseSpecifier(nub, source, &pin, &trigger);
    if (ret != kIOReturnSuccess) {
        return ret;
    }

    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    bool busy = ((fUserIrq | fClaimed) & (1u << pin)) != 0;
    if (!busy) {
        fClaimed |= 1u << pin;
        fTrigger[pin] = (UInt8)trigger;
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    if (busy) {
        IOLog("HarborGPIO: pin %u is in use, %s cannot have it\n", pin, nub->getName());
        return kIOReturnBusy;
    }

    ret = IOInterruptController::registerInterrupt(nub, source, target, handler, refCon);
    if (ret != kIOReturnSuccess) {
        is = IOSimpleLockLockDisableInterrupt(fLock);
        fClaimed &= ~(1u << pin);
        IOSimpleLockUnlockEnableInterrupt(fLock, is);
    }
    return ret;
}

// A consumer that registerInterrupt refused also comes here when it frees.
// It must not remove the vector of the pin owner.
IOReturn
HarborGPIO::unregisterInterrupt(IOService *nub, int source)
{
    UInt32 pin;
    if (vectors == NULL || !pinOfSource(nub, source, &pin)) {
        return kIOReturnNoInterrupt;
    }
    IOInterruptVector *vector = &vectors[pin];
    IOLockLock(vector->interruptLock);
    bool owner = vector->interruptRegistered && vector->nub == nub && vector->source == source;
    IOLockUnlock(vector->interruptLock);
    if (!owner) {
        return kIOReturnSuccess;
    }
    IOReturn ret = IOInterruptController::unregisterInterrupt(nub, source);
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    fClaimed &= ~(1u << pin);
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return ret;
}

IOReturn
HarborGPIO::getInterruptType(IOService *nub, int source, int *interruptType)
{
    if (interruptType == NULL) {
        return kIOReturnBadArgument;
    }
    UInt32 pin;
    UInt32 trigger;
    IOReturn ret = parseSpecifier(nub, source, &pin, &trigger);
    if (ret == kIOReturnSuccess) {
        *interruptType = getTriggerType(trigger);
    }
    return ret;
}

// The vector state changes under fLock, so enable and disable on two CPUs
// cannot leave the pin off while it is enabled.
IOReturn
HarborGPIO::enableInterrupt(IOService *nub, int source)
{
    UInt32 pin;
    if (vectors == NULL || !pinOfSource(nub, source, &pin)) {
        return kIOReturnNoInterrupt;
    }
    IOInterruptVector *vector = &vectors[pin];
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (vector->interruptDisabledSoft) {
        vector->interruptDisabledSoft = 0;
        if (vector->interruptDisabledHard) {
            vector->interruptDisabledHard = 0;
            fVectorEnabled |= 1u << pin;
            if (fRegs != NULL) {
                writeEnableLocked();
            }
        }
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return kIOReturnSuccess;
}

// This turns the pin off at once. At thread level it also waits until the
// handler of the pin is not in dispatch, so the caller can free the handler.
IOReturn
HarborGPIO::disableInterrupt(IOService *nub, int source)
{
    UInt32 pin;
    if (vectors == NULL || !pinOfSource(nub, source, &pin)) {
        return kIOReturnNoInterrupt;
    }
    IOInterruptVector *vector = &vectors[pin];
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    vector->interruptDisabledSoft = 1;
    vector->interruptDisabledHard = 1;
    fVectorEnabled &= ~(1u << pin);
    if (fRegs != NULL) {
        writeEnableLocked();
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);

    if (getPlatform()->atInterruptLevel()) {
        return kIOReturnSuccess;
    }
    // The dispatch runs on a different CPU and needs fLock to clear fActive.
    // Thus release the lock between the reads.
    for (;;) {
        is = IOSimpleLockLockDisableInterrupt(fLock);
        bool active = (fActive & (1u << pin)) != 0;
        IOSimpleLockUnlockEnableInterrupt(fLock, is);
        if (!active) {
            return kIOReturnSuccess;
        }
    }
}

IOReturn
HarborGPIO::causeInterrupt(IOService *nub, int source)
{
    (void)nub;
    (void)source;
    return kIOReturnUnsupported;
}

bool
HarborGPIO::vectorCanBeShared(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vectorNumber;
    (void)vector;
    return false;
}

void
HarborGPIO::initVector(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vector;
    UInt32 pin = (UInt32)vectorNumber;
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    UInt32 trigger = fTrigger[pin];
    bool level = (trigger & (TRIGGER_RISE | TRIGGER_FALL)) == 0;
    if (level) {
        fLevel |= 1u << pin;
    } else {
        fLevel &= ~(1u << pin);
    }
    if (fRegs != NULL) {
        setTriggerLocked(pin, (trigger & TRIGGER_RISE) != 0, (trigger & TRIGGER_FALL) != 0);
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
}

void
HarborGPIO::disableVectorHard(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vector;
    setPinEnabled((UInt32)vectorNumber, false);
}

void
HarborGPIO::enableVector(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vector;
    setPinEnabled((UInt32)vectorNumber, true);
}

IOReturn
HarborGPIO::userReadPin(UInt32 pin, UInt32 *value)
{
    if (pin >= fPins) {
        return kIOReturnBadArgument;
    }
    IOReturn ret = kIOReturnNotAttached;
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs != NULL) {
        *value = (readReg(HARBOR_GPIO_INPUT) >> pin) & 1;
        ret = kIOReturnSuccess;
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return ret;
}

IOReturn
HarborGPIO::userWritePin(UInt32 pin, UInt32 value)
{
    if (pin >= fPins || value > 1) {
        return kIOReturnBadArgument;
    }
    IOReturn ret = kIOReturnNotAttached;
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs != NULL) {
        setBitLocked(HARBOR_GPIO_OUTPUT, pin, value != 0);
        ret = kIOReturnSuccess;
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return ret;
}

IOReturn
HarborGPIO::userSetDirection(UInt32 pin, UInt32 output)
{
    if (pin >= fPins || output > 1) {
        return kIOReturnBadArgument;
    }
    IOReturn ret = kIOReturnNotAttached;
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs != NULL) {
        setBitLocked(HARBOR_GPIO_DIR, pin, output != 0);
        ret = kIOReturnSuccess;
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return ret;
}

// A pin with a kernel consumer is not available here. The setting stays
// after the client closes, so a later client can read the count.
IOReturn
HarborGPIO::userSetIrq(UInt32 pin, UInt32 mode)
{
    if (pin >= fPins || mode > kHarborGPIOIrqBoth) {
        return kIOReturnBadArgument;
    }
    if (mode != kHarborGPIOIrqOff && !fIrqRegistered) {
        return kIOReturnNoInterrupt;
    }
    IOReturn ret = kIOReturnSuccess;
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    if (fRegs == NULL) {
        ret = kIOReturnNotAttached;
    } else if ((fClaimed & (1u << pin)) != 0) {
        ret = kIOReturnBusy;
    } else {
        fUserIrq &= ~(1u << pin);
        writeEnableLocked();
        if (mode != kHarborGPIOIrqOff) {
            setTriggerLocked(pin, (mode & kHarborGPIOIrqRise) != 0, (mode & kHarborGPIOIrqFall) != 0);
            fLevel &= ~(1u << pin);
            fCount[pin] = 0;
            fUserIrq |= 1u << pin;
            writeEnableLocked();
        }
    }
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return ret;
}

IOReturn
HarborGPIO::userTakeIrqCount(UInt32 pin, UInt32 *count)
{
    if (pin >= fPins) {
        return kIOReturnBadArgument;
    }
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fLock);
    *count = fCount[pin];
    fCount[pin] = 0;
    IOSimpleLockUnlockEnableInterrupt(fLock, is);
    return kIOReturnSuccess;
}
