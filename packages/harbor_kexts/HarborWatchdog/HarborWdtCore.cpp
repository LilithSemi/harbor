// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <kern/clock.h>
#include <libkern/OSByteOrder.h>

#include "HarborWdtCore.h"

OSDefineMetaClassAndStructors(HarborWdtCore, OSObject)

#define MAX_COUNTER_WIDTH  32
#define NSEC_PER_SEC_64    1000000000ULL
#define MIN_KICK_PERIOD_MS 1000

static UInt32
readCell(IOService *provider, const char *key)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return 0;
    }
    return *(const UInt32 *)data->getBytesNoCopy();
}

UInt32
HarborWdtCore::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborWdtCore::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

// A kick sets COUNT to 0 and clears the expired flag.
void
HarborWdtCore::kick(void)
{
    writeReg(HARBOR_WDT_KICK, HARBOR_WDT_KICK_MAGIC);
}

// The read also pushes the posted writes before it to the SoC.
void
HarborWdtCore::checkLink(void)
{
    if (readReg(HARBOR_WDT_STATUS) == 0xFFFFFFFF && !fLoggedLink) {
        IOLog("HarborWatchdog: %s reads all ones, the link is down\n", fOwner->getProvider()->getName());
        fLoggedLink = true;
    }
}

bool
HarborWdtCore::init(void)
{
    if (!OSObject::init()) {
        return false;
    }
    fOwner = NULL;
    fHaltNotifier = NULL;
    fRegs = NULL;
    fClockHz = 0;
    fMaxTicks = 0;
    fKickMs = 0;
    fDisarmOnSleep = false;
    fDeadline = 0;
    fArmed = false;
    fLoggedLink = false;
    fRegsLock = IOLockAlloc();
    if (fRegsLock == NULL) {
        IOLog("HarborWatchdog: no memory for the register lock\n");
        return false;
    }
    return true;
}

void
HarborWdtCore::free(void)
{
    fTimer.reset();
    fWorkLoop.reset();
    fMap.reset();
    if (fRegsLock != NULL) {
        IOLockFree(fRegsLock);
        fRegsLock = NULL;
    }
    OSObject::free();
}

bool
HarborWdtCore::attach(IOService *owner, IOService *provider, bool disarmOnSleep)
{
    fOwner = owner;
    fDisarmOnSleep = disarmOnSleep;

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_WDT_REG_SIZE) {
        IOLog("HarborWatchdog: %s has no register window\n", provider->getName());
        fMap.reset();
        return false;
    }

    fClockHz = readCell(provider, "clock-frequency");
    if (fClockHz == 0) {
        IOLog("HarborWatchdog: %s has no clock-frequency, the tick rate is unknown\n", provider->getName());
        fMap.reset();
        return false;
    }

    volatile UInt8 *regs = (volatile UInt8 *)fMap->getVirtualAddress();
    if (OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_WDT_STATUS)) == 0xFFFFFFFF) {
        IOLog("HarborWatchdog: %s reads all ones, the link is down\n", provider->getName());
        fMap.reset();
        return false;
    }

    UInt32 width = readCell(provider, "harbor,counter-width");
    if (width == 0 || width > MAX_COUNTER_WIDTH) {
        // A nexus nub has no width. With the counter stopped, TIMEOUT reads
        // back only the bits the counter has.
        volatile UInt32 *timeout = (volatile UInt32 *)(regs + HARBOR_WDT_TIMEOUT);
        UInt32 old = OSSwapLittleToHostInt32(*timeout);
        *(volatile UInt32 *)(regs + HARBOR_WDT_CTRL) = 0;
        *timeout = OSSwapHostToLittleInt32(0xFFFFFFFF);
        UInt32 back = OSSwapLittleToHostInt32(*timeout);
        *timeout = OSSwapHostToLittleInt32(old);
        width = 0;
        while (back != 0) {
            width++;
            back >>= 1;
        }
        if (width == 0) {
            width = MAX_COUNTER_WIDTH;
        }
    }
    fMaxTicks = (1ULL << width) - 1;
    // The timer kicks twice in each hardware period, so one kick can come
    // late. Below MIN_KICK_PERIOD_MS the timer latency is too near the
    // period, and only timeouts that fit in the counter are accepted.
    UInt64 periodMs = fMaxTicks * 1000 / fClockHz;
    if (periodMs >= MIN_KICK_PERIOD_MS) {
        fKickMs = periodMs / 2 > 0xFFFFFFFF ? 0xFFFFFFFF : (UInt32)(periodMs / 2);
    } else {
        fKickMs = 0;
    }

    fWorkLoop.reset(IOWorkLoop::workLoop(), OSNoRetain);
    if (!fWorkLoop) {
        IOLog("HarborWatchdog: no memory for the work loop\n");
        fMap.reset();
        return false;
    }
    fTimer.reset(IOTimerEventSource::timerEventSource(this,
                     OSMemberFunctionCast(IOTimerEventSource::Action, this, &HarborWdtCore::timerFired)),
        OSNoRetain);
    if (!fTimer) {
        IOLog("HarborWatchdog: no memory for the kick timer\n");
        fMap.reset();
        return false;
    }
    if (fWorkLoop->addEventSource(fTimer.get()) != kIOReturnSuccess) {
        IOLog("HarborWatchdog: cannot add the kick timer to the work loop\n");
        fTimer.reset();
        fMap.reset();
        return false;
    }

    fHaltNotifier = registerPrioritySleepWakeInterest(&HarborWdtCore::haltHandler, this, NULL);
    if (fHaltNotifier == NULL) {
        IOLog("HarborWatchdog: cannot register for the shutdown notice\n");
        fWorkLoop->removeEventSource(fTimer.get());
        fTimer.reset();
        fMap.reset();
        return false;
    }

    IOLockLock(fRegsLock);
    fRegs = regs;
    IOLockUnlock(fRegsLock);

    IOLog("HarborWatchdog: %u Hz tick, %u bit counter, %llu ms in hardware, %s\n", fClockHz, width, periodMs,
        fKickMs != 0 ? "longer timeouts are kicked" : "no longer timeouts");
    return true;
}

void
HarborWdtCore::detach(void)
{
    if (fHaltNotifier != NULL) {
        fHaltNotifier->remove();
        fHaltNotifier = NULL;
    }
    (void)arm(0);
    IOLockLock(fRegsLock);
    fRegs = NULL;
    fDeadline = 0;
    IOLockUnlock(fRegsLock);
    if (fTimer) {
        fTimer->cancelTimeout();
        // This waits for a timerFired that runs now.
        fWorkLoop->removeEventSource(fTimer.get());
        fTimer.reset();
    }
    fMap.reset();
}

IOReturn
HarborWdtCore::arm(UInt32 timeOut, bool *armed)
{
    IOLockLock(fRegsLock);
    if (fRegs == NULL) {
        IOLockUnlock(fRegsLock);
        return kIOReturnNotAttached;
    }

    UInt64 ticks = (UInt64)timeOut * fClockHz;
    if (timeOut != 0 && ticks > fMaxTicks && fKickMs == 0) {
        IOLog("HarborWatchdog: %u s does not fit in the %llu ms counter, the watchdog %s\n", timeOut,
            fMaxTicks * 1000 / fClockHz, fArmed ? "keeps its old timeout" : "stays disabled");
        if (armed != NULL) {
            *armed = fArmed;
        }
        IOLockUnlock(fRegsLock);
        return kIOReturnUnsupported;
    }

    fDeadline = 0;
    fTimer->cancelTimeout();
    // CTRL = 0 stops the counter and clears reset_en and window_en before
    // the kick, so a latched expired cannot reset the SoC here, and the old
    // TIMEOUT cannot expire while the new one goes in.
    writeReg(HARBOR_WDT_CTRL, 0);
    kick();

    if (timeOut == 0) {
        writeReg(HARBOR_WDT_CTRL, HARBOR_WDT_CTRL_RESET_EN);
    } else {
        if (ticks > fMaxTicks) {
            UInt64 deadline;
            clock_interval_to_deadline(timeOut, NSEC_PER_SEC, &deadline);
            fDeadline = deadline;
            ticks = fMaxTicks;
            fTimer->setTimeoutMS(fKickMs);
        }
        writeReg(HARBOR_WDT_TIMEOUT, (UInt32)ticks);
        writeReg(HARBOR_WDT_CTRL, HARBOR_WDT_CTRL_ENABLE | HARBOR_WDT_CTRL_RESET_EN);
    }
    fArmed = timeOut != 0;
    if (armed != NULL) {
        *armed = fArmed;
    }
    checkLink();
    IOLockUnlock(fRegsLock);
    return kIOReturnSuccess;
}

IOReturn
HarborWdtCore::setTimeout(OSObject *properties)
{
    IOReturn ret = IOUserClient::clientHasPrivilege(current_task(), kIOClientPrivilegeAdministrator);
    if (ret != kIOReturnSuccess) {
        return kIOReturnNotPrivileged;
    }
    OSNumber *number = OSDynamicCast(OSNumber, properties);
    if (number == NULL) {
        return kIOReturnBadArgument;
    }
    bool armed = false;
    ret = arm(number->unsigned32BitValue(), &armed);
    fOwner->setProperty("IOWatchDogEnabled", armed ? kOSBooleanTrue : kOSBooleanFalse);
    return ret;
}

void
HarborWdtCore::timerFired(IOTimerEventSource *sender)
{
    (void)sender;

    IOLockLock(fRegsLock);
    if (fRegs == NULL || fDeadline == 0) {
        IOLockUnlock(fRegsLock);
        return;
    }

    UInt64 now;
    UInt64 leftNs = 0;
    clock_get_uptime(&now);
    if (fDeadline > now) {
        absolutetime_to_nanoseconds(fDeadline - now, &leftNs);
    }
    UInt64 leftTicks
        = (leftNs / NSEC_PER_SEC_64) * fClockHz + (leftNs % NSEC_PER_SEC_64) * fClockHz / NSEC_PER_SEC_64;

    kick();
    if (leftTicks <= fMaxTicks) {
        writeReg(HARBOR_WDT_TIMEOUT, leftTicks == 0 ? 1 : (UInt32)leftTicks);
        fDeadline = 0;
    } else {
        fTimer->setTimeoutMS(fKickMs);
    }
    checkLink();
    IOLockUnlock(fRegsLock);
}

// A clean power off or restart must not end in a watchdog reset.
IOReturn
HarborWdtCore::haltHandler(void *target, void *refCon, UInt32 messageType, IOService *provider,
    void *messageArgument, vm_size_t argSize)
{
    (void)refCon;
    (void)provider;
    (void)argSize;

    HarborWdtCore *self = (HarborWdtCore *)target;
    bool halt = messageType == kIOMessageSystemWillPowerOff || messageType == kIOMessageSystemWillRestart;
    bool sleep = self->fDisarmOnSleep && messageType == kIOMessageSystemWillSleep;
    if (!halt && !sleep) {
        return kIOReturnUnsupported;
    }
    self->fOwner->setProperty("IOWatchDogEnabled", kOSBooleanFalse);
    (void)self->arm(0);
    if (sleep) {
        sleepWakeNote *note = (sleepWakeNote *)messageArgument;
        note->returnValue = 0;
        acknowledgeSleepWakeNotification(note->powerRef);
    }
    return kIOReturnSuccess;
}
