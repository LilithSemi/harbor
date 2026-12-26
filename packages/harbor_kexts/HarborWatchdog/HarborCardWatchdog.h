// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_CARD_WATCHDOG_H
#define _HARBOR_CARD_WATCHDOG_H

#include <IOKit/IOService.h>
#include <libkern/c++/OSSharedPtr.h>

#include "HarborWdtCore.h"

// The watchdog of a Harbor card in a host, from a nub of the PCI nexus. An
// expiry resets the card and not the host, so this is not an
// IOWatchDogTimer. A client arms it with setProperties and an OSNumber of
// seconds, in the same way as the system watchdog.
class HarborCardWatchdog : public IOService
{
    OSDeclareDefaultStructors(HarborCardWatchdog)

private:
    OSSharedPtr<HarborWdtCore> fCore;

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setProperties(OSObject *properties) APPLE_KEXT_OVERRIDE;
};

#endif
