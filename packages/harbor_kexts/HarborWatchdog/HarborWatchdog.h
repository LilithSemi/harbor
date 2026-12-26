// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_WATCHDOG_H
#define _HARBOR_WATCHDOG_H

#include <IOKit/system_management/IOWatchDogTimer.h>
#include <libkern/c++/OSSharedPtr.h>

#include "HarborWdtCore.h"

// The watchdog of a Harbor SoC that is the host, from a device tree nub. It is
// the system IOWatchDogTimer. The card in a host uses HarborCardWatchdog.
class HarborWatchdog : public IOWatchDogTimer
{
    OSDeclareDefaultStructors(HarborWatchdog)

private:
    OSSharedPtr<HarborWdtCore> fCore;

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual IOService *probe(IOService *provider, SInt32 *score) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void setWatchDogTimer(UInt32 timeOut) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setProperties(OSObject *properties) APPLE_KEXT_OVERRIDE;
};

#endif
