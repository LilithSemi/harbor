// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_WDT_CORE_H
#define _HARBOR_WDT_CORE_H

#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOService.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <libkern/c++/OSSharedPtr.h>

// HarborWatchdog registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_WDT_CTRL     0x00
#define HARBOR_WDT_STATUS   0x08
#define HARBOR_WDT_TIMEOUT  0x10
#define HARBOR_WDT_WINDOW   0x18
#define HARBOR_WDT_KICK     0x20
#define HARBOR_WDT_COUNT    0x28
#define HARBOR_WDT_REG_SIZE 0x30

#define HARBOR_WDT_CTRL_ENABLE   0x01
#define HARBOR_WDT_CTRL_RESET_EN 0x02

#define HARBOR_WDT_STATUS_RUNNING 0x01
#define HARBOR_WDT_STATUS_EXPIRED 0x02

#define HARBOR_WDT_KICK_MAGIC 0x4B494B

// The watchdog hardware of a Harbor SoC, used by HarborWatchdog and
// HarborCardWatchdog. An expiry asserts the SoC reset.
class HarborWdtCore : public OSObject
{
    OSDeclareDefaultStructors(HarborWdtCore)

private:
    IOService *fOwner;
    OSSharedPtr<IOMemoryMap> fMap;
    OSSharedPtr<IOWorkLoop> fWorkLoop;
    OSSharedPtr<IOTimerEventSource> fTimer;
    IONotifier *fHaltNotifier;
    volatile UInt8 *fRegs;
    IOLock *fRegsLock;
    UInt32 fClockHz;
    UInt64 fMaxTicks;
    UInt32 fKickMs;
    bool fDisarmOnSleep;

    // These change only with fRegsLock held. fDeadline is 0 when the
    // hardware timeout holds the full period.
    UInt64 fDeadline;
    bool fArmed;
    bool fLoggedLink;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    void kick(void);
    void checkLink(void);
    void timerFired(IOTimerEventSource *sender);
    static IOReturn haltHandler(void *target, void *refCon, UInt32 messageType, IOService *provider,
        void *messageArgument, vm_size_t argSize);

public:
    virtual bool init(void) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;

    // Maps the registers and makes the kick timer. The owner receives the
    // shutdown notice. With disarmOnSleep, a system sleep also disarms the
    // watchdog.
    bool attach(IOService *owner, IOService *provider, bool disarmOnSleep);

    // Disarms the hardware and ends the kick timer.
    void detach(void);

    // A timeout in seconds arms the watchdog and starts the period again.
    // Zero disables it. A timeout that does not fit gives kIOReturnUnsupported
    // and leaves the watchdog as it was. The armed state after the call goes
    // to armed, when it is not NULL.
    IOReturn arm(UInt32 timeOut, bool *armed = NULL);

    // Takes an OSNumber of seconds from an administrator and arms with it.
    // IOWatchDogEnabled on the owner follows the result.
    IOReturn setTimeout(OSObject *properties);
};

#endif
