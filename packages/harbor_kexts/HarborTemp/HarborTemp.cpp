// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <libkern/OSByteOrder.h>

#include "HarborTemp.h"

OSDefineMetaClassAndStructors(HarborTemp, IOService)

#define POLL_MS 1000

// A temperature from the PCI nexus is the die of a Harbor card in a host.
// A system policy must not read it as the temperature of the host.
static bool
onCard(IOService *provider)
{
    return provider->metaCast("HarborDevice") != NULL;
}

UInt32
HarborTemp::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborTemp::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

bool
HarborTemp::init(OSDictionary *properties)
{
    if (!IOService::init(properties)) {
        return false;
    }
    fRegs = NULL;
    fLoggedLink = false;
    fCard = false;
    return true;
}

void
HarborTemp::free(void)
{
    fTimer.reset();
    fWorkLoop.reset();
    fMap.reset();
    IOService::free();
}

bool
HarborTemp::start(IOService *provider)
{
    if (!IOService::start(provider)) {
        return false;
    }

    fCard = onCard(provider);
    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_TEMP_REG_SIZE) {
        IOLog("HarborTemp: %s has no register window\n", provider->getName());
        fMap.reset();
        return false;
    }
    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    if (readReg(HARBOR_TEMP_STATUS) == 0xFFFFFFFF) {
        IOLog("HarborTemp: %s reads all ones, the link is down\n", provider->getName());
        fRegs = NULL;
        fMap.reset();
        return false;
    }

    fWorkLoop.reset(IOWorkLoop::workLoop(), OSNoRetain);
    if (!fWorkLoop) {
        IOLog("HarborTemp: no memory for the work loop\n");
        fRegs = NULL;
        fMap.reset();
        return false;
    }
    fTimer.reset(IOTimerEventSource::timerEventSource(
                     this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &HarborTemp::poll)),
        OSNoRetain);
    if (!fTimer) {
        IOLog("HarborTemp: no memory for the poll timer\n");
        fRegs = NULL;
        fMap.reset();
        return false;
    }
    if (fWorkLoop->addEventSource(fTimer.get()) != kIOReturnSuccess) {
        IOLog("HarborTemp: cannot add the poll timer to the work loop\n");
        fRegs = NULL;
        fMap.reset();
        return false;
    }

    writeReg(HARBOR_TEMP_INT_ENABLE, 0);
    writeReg(HARBOR_TEMP_CTRL, HARBOR_TEMP_CTRL_ENABLE | HARBOR_TEMP_CTRL_CONTINUOUS);
    fTimer->setTimeoutMS(POLL_MS);

    registerService();
    IOLog("HarborTemp: %s, polled every %u ms\n", fCard ? "card keys" : "system keys", POLL_MS);
    return true;
}

void
HarborTemp::stop(IOService *provider)
{
    if (fTimer) {
        fTimer->cancelTimeout();
        // This waits for a poll that runs now.
        fWorkLoop->removeEventSource(fTimer.get());
    }
    if (fRegs != NULL) {
        writeReg(HARBOR_TEMP_CTRL, 0);
        fRegs = NULL;
    }
    fMap.reset();
    IOService::stop(provider);
}

// A dead link reads all ones. The old reading is removed and polling stops,
// so a policy does not act on a value the sensor did not give.
void
HarborTemp::linkDown(void)
{
    removeProperty("HarborCardTemperature");
    removeProperty("Temperatures");
    removeProperty("MaxTemperature");
    if (!fLoggedLink) {
        IOLog("HarborTemp: %s reads all ones, the link is down, polling stops\n", getProvider()->getName());
        fLoggedLink = true;
    }
}

void
HarborTemp::poll(IOTimerEventSource *sender)
{
    if (fRegs == NULL || isInactive()) {
        return;
    }
    UInt32 status = readReg(HARBOR_TEMP_STATUS);
    if (status == 0xFFFFFFFF) {
        linkDown();
        return;
    }

    if ((status & HARBOR_TEMP_STATUS_VALID) != 0) {
        // TEMP_C is signed millidegrees C for every source.
        SInt32 milliC = (SInt32)readReg(HARBOR_TEMP_C);
        if (readReg(HARBOR_TEMP_STATUS) == 0xFFFFFFFF) {
            linkDown();
            return;
        }
        OSNumber *number = OSNumber::withNumber((unsigned long long)(SInt64)milliC, 32);
        OSArray *temps = OSArray::withCapacity(1);
        if (number == NULL || temps == NULL || !temps->setObject(number)) {
            IOLog("HarborTemp: no memory for the temperature properties\n");
        } else if (fCard) {
            setProperty("HarborCardTemperature", number);
        } else {
            setProperty("Temperatures", temps);
            setProperty("MaxTemperature", number);
        }
        OSSafeReleaseNULL(number);
        OSSafeReleaseNULL(temps);
    }
    sender->setTimeoutMS(POLL_MS);
}
