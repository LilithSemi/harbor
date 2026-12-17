// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>

#include "HarborCardWatchdog.h"

OSDefineMetaClassAndStructors(HarborCardWatchdog, IOService)

bool
HarborCardWatchdog::init(OSDictionary *properties)
{
    if (!IOService::init(properties)) {
        return false;
    }
    fCore.reset(OSTypeAlloc(HarborWdtCore), OSNoRetain);
    if (!fCore || !fCore->init()) {
        IOLog("HarborCardWatchdog: no memory for the watchdog core\n");
        fCore.reset();
        return false;
    }
    return true;
}

void
HarborCardWatchdog::free(void)
{
    fCore.reset();
    IOService::free();
}

bool
HarborCardWatchdog::start(IOService *provider)
{
    if (!IOService::start(provider)) {
        return false;
    }
    if (!fCore->attach(this, provider, true)) {
        return false;
    }
    setProperty("IOWatchDogEnabled", kOSBooleanFalse);
    (void)fCore->arm(0);
    IOLog("HarborCardWatchdog: %s is a card watchdog, not the system watchdog\n", provider->getName());
    registerService();
    return true;
}

void
HarborCardWatchdog::stop(IOService *provider)
{
    fCore->detach();
    IOService::stop(provider);
}

IOReturn
HarborCardWatchdog::setProperties(OSObject *properties)
{
    return fCore->setTimeout(properties);
}
