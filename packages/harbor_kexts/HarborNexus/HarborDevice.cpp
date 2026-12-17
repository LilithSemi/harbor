// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <libkern/c++/OSData.h>
#include <string.h>

#include "HarborDevice.h"

OSDefineMetaClassAndStructors(HarborDevice, IOService)

bool
HarborDevice::initWithEntry(const char *compatible, const char *paramKey, UInt32 param,
    IODeviceMemory *memory, UInt8 irqLine, UInt8 instance)
{
    if (!IOService::init()) {
        return false;
    }

    // The same strings and cells as the node in the Harbor device tree.
    OSSharedPtr<OSData> compat(
        OSData::withBytes(compatible, (unsigned int)strlen(compatible) + 1), OSNoRetain);
    if (!compat) {
        return false;
    }
    setProperty("compatible", compat.get());
    setProperty("name", compat.get());
    setName(compatible);

    if (paramKey != NULL && param != 0) {
        OSSharedPtr<OSData> cell(OSData::withBytes(&param, sizeof(param)), OSNoRetain);
        if (!cell) {
            return false;
        }
        setProperty(paramKey, cell.get());
    }

    fMemory.reset(memory, OSRetain);
    fIrqLine = irqLine;
    fInstance = instance;
    return true;
}

IOItemCount
HarborDevice::getDeviceMemoryCount(void)
{
    return fMemory ? 1 : 0;
}

IODeviceMemory *
HarborDevice::getDeviceMemoryWithIndex(unsigned int index)
{
    if (index != 0) {
        return NULL;
    }
    return fMemory.get();
}

UInt8
HarborDevice::getIrqLine(void) const
{
    return fIrqLine;
}

UInt8
HarborDevice::getInstance(void) const
{
    return fInstance;
}
