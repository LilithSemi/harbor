// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <libkern/c++/OSArray.h>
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

bool
HarborDevice::setInterrupt(const OSSymbol *controller)
{
    UInt32 line = fIrqLine;
    const OSObject *name = controller;
    OSSharedPtr<OSArray> controllers(OSArray::withObjects(&name, 1), OSNoRetain);
    OSSharedPtr<OSData> spec(OSData::withBytes(&line, sizeof(line)), OSNoRetain);
    if (!controllers || !spec) {
        return false;
    }
    const OSObject *cell = spec.get();
    OSSharedPtr<OSArray> specs(OSArray::withObjects(&cell, 1), OSNoRetain);
    if (!specs) {
        return false;
    }
    setProperty(gIOInterruptControllersKey, controllers.get());
    setProperty(gIOInterruptSpecifiersKey, specs.get());
    return true;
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
