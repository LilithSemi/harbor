// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>

#include "HarborWatchdog.h"

OSDefineMetaClassAndStructors(HarborWatchdog, IOWatchDogTimer)

bool
HarborWatchdog::init(OSDictionary *properties)
{
    if (!IOWatchDogTimer::init(properties)) {
        return false;
    }
    fCore.reset(OSTypeAlloc(HarborWdtCore), OSNoRetain);
    if (!fCore || !fCore->init()) {
        IOLog("HarborWatchdog: no memory for the watchdog core\n");
        fCore.reset();
        return false;
    }
    return true;
}

void
HarborWatchdog::free(void)
{
    fCore.reset();
    IOWatchDogTimer::free();
}

// A nub from the PCI nexus is a card, and HarborCardWatchdog takes it.
IOService *
HarborWatchdog::probe(IOService *provider, SInt32 *score)
{
    if (provider->metaCast("HarborDevice") != NULL) {
        return NULL;
    }
    return IOWatchDogTimer::probe(provider, score);
}

bool
HarborWatchdog::start(IOService *provider)
{
    if (!fCore->attach(this, provider, false)) {
        return false;
    }
    // This disables the watchdog and calls registerService.
    if (!IOWatchDogTimer::start(provider)) {
        fCore->detach();
        return false;
    }
    return true;
}

// The xnu stop sets a zero timeout, which disables the counter.
void
HarborWatchdog::stop(IOService *provider)
{
    IOWatchDogTimer::stop(provider);
    fCore->detach();
}

void
HarborWatchdog::setWatchDogTimer(UInt32 timeOut)
{
    (void)fCore->arm(timeOut);
}

// The xnu setProperties gives success after setWatchDogTimer, which has no
// error path. This one gives the error of a refused timeout.
IOReturn
HarborWatchdog::setProperties(OSObject *properties)
{
    return fCore->setTimeout(properties);
}
