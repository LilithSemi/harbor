// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_NEXUS_H
#define _HARBOR_NEXUS_H

#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOService.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSSharedPtr.h>

// BAR0 of the Harbor PCIe DMA engine.
#define HARBOR_REG_ID        0x000
#define HARBOR_REG_IRQ_CAUSE 0x010
#define HARBOR_REG_IRQ_MASK  0x014
#define HARBOR_REG_INFO      0x100

#define HARBOR_ID             0x48444d41 // "HDMA"
#define HARBOR_INFO_MAX_WORDS 960

// HDEV device table in the INFO words.
#define HDEV_MAGIC        0x48444556 // "HDEV"
#define HDEV_VERSION      1
#define HDEV_HEADER_WORDS 5
#define HDEV_ENTRY_WORDS  6
#define HDEV_NO_IRQ       0xFF

// The PCI nexus of a Harbor SoC. It publishes one HarborDevice per entry of
// the HDEV table.
class HarborNexus : public IOService
{
    OSDeclareDefaultStructors(HarborNexus)

private:
    IOPCIDevice *fPci;
    bool fOpen;
    OSSharedPtr<IOMemoryMap> fBar0Map;
    OSSharedPtr<OSArray> fNubs;

    static UInt32 readBar0(IOMemoryMap *map, UInt32 offset);
    static UInt32 readInfo(IOMemoryMap *map, UInt32 word);
    static bool checkTable(IOMemoryMap *bar0, UInt32 *count);

    void publishEntry(UInt32 index, UInt64 windowBase, IODeviceMemory *bar2);
    void terminateNubs(void);
    void closeProvider(void);

public:
    virtual IOService *probe(IOService *provider, SInt32 *score) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual bool willTerminate(IOService *provider, IOOptionBits options) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
};

#endif
