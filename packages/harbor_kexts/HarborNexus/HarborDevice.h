// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_DEVICE_H
#define _HARBOR_DEVICE_H

#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOService.h>
#include <libkern/c++/OSSharedPtr.h>
#include <libkern/c++/OSSymbol.h>

// One peripheral from the HDEV table. Its memory is a slice of BAR2.
class HarborDevice : public IOService
{
    OSDeclareDefaultStructors(HarborDevice)

private:
    OSSharedPtr<IODeviceMemory> fMemory;
    UInt8 fIrqLine;
    UInt8 fInstance;

public:
    // paramKey can be NULL. Then the device gets no parameter property.
    virtual bool initWithEntry(const char *compatible, const char *paramKey, UInt32 param,
        IODeviceMemory *memory, UInt8 irqLine, UInt8 instance);

    virtual IOItemCount getDeviceMemoryCount(void) APPLE_KEXT_OVERRIDE;
    virtual IODeviceMemory *getDeviceMemoryWithIndex(unsigned int index) APPLE_KEXT_OVERRIDE;

    // Publishes the SoC line as interrupt source 0 of the controller.
    bool setInterrupt(const OSSymbol *controller);

    // The SoC interrupt line, or 0xFF for none.
    UInt8 getIrqLine(void) const;
    UInt8 getInstance(void) const;
};

#endif
