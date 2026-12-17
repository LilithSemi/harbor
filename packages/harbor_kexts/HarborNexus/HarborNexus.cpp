// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <libkern/OSByteOrder.h>
#include <libkern/libkern.h>

#include "HarborDevice.h"
#include "HarborNexus.h"

OSDefineMetaClassAndStructors(HarborNexus, IOService)

struct HarborKind {
    UInt32 fourcc;
    const char *compatible;
    const char *paramKey;
};

// Add one line here for each new driver type.
static const HarborKind kHarborKinds[] = {
    { 0x4750494F, "harbor,gpio", "ngpios" },
    { 0x49324320, "harbor,i2c", "harbor,input-clock-hz" },
    { 0x53504920, "harbor,spi", "clock-frequency" },
    { 0x57445420, "harbor,watchdog", "clock-frequency" },
    { 0x54454D50, "harbor,temp-sensor", NULL },
};

static const HarborKind *
findKind(UInt32 fourcc)
{
    for (size_t i = 0; i < sizeof(kHarborKinds) / sizeof(kHarborKinds[0]); i++) {
        if (kHarborKinds[i].fourcc == fourcc) {
            return &kHarborKinds[i];
        }
    }
    return NULL;
}

UInt32
HarborNexus::readBar0(IOMemoryMap *map, UInt32 offset)
{
    volatile UInt32 *reg = (volatile UInt32 *)(map->getVirtualAddress() + offset);
    return OSSwapLittleToHostInt32(*reg);
}

UInt32
HarborNexus::readInfo(IOMemoryMap *map, UInt32 word)
{
    return readBar0(map, HARBOR_REG_INFO + word * 4);
}

bool
HarborNexus::checkTable(IOMemoryMap *bar0, UInt32 *count)
{
    if (bar0->getLength() < HARBOR_REG_INFO + HARBOR_INFO_MAX_WORDS * 4) {
        IOLog("HarborNexus: BAR0 is 0x%llx bytes, too small for the INFO words\n",
            (unsigned long long)bar0->getLength());
        return false;
    }

    UInt32 id = readBar0(bar0, HARBOR_REG_ID);
    if (id == 0xFFFFFFFF) {
        IOLog("HarborNexus: BAR0 reads all ones, the link is down\n");
        return false;
    }
    if (id != HARBOR_ID) {
        IOLog("HarborNexus: BAR0 ID is 0x%08x, not 0x%08x\n", id, HARBOR_ID);
        return false;
    }

    UInt32 magic = readInfo(bar0, 0);
    if (magic == 0xFFFFFFFF) {
        IOLog("HarborNexus: INFO reads all ones, the link is down\n");
        return false;
    }
    if (magic != HDEV_MAGIC) {
        IOLog("HarborNexus: INFO magic is 0x%08x, not 0x%08x\n", magic, HDEV_MAGIC);
        return false;
    }

    UInt32 version = readInfo(bar0, 1);
    if (version != HDEV_VERSION) {
        IOLog("HarborNexus: HDEV version %u is not supported\n", version);
        return false;
    }

    UInt32 entries = readInfo(bar0, 2);
    if (entries > (HARBOR_INFO_MAX_WORDS - HDEV_HEADER_WORDS) / HDEV_ENTRY_WORDS) {
        IOLog("HarborNexus: HDEV count %u does not fit in %u INFO words\n", entries, HARBOR_INFO_MAX_WORDS);
        return false;
    }

    *count = entries;
    return true;
}

IOService *
HarborNexus::probe(IOService *provider, SInt32 *score)
{
    IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
    if (pci == NULL) {
        return NULL;
    }

    pci->setMemoryEnable(true);
    OSSharedPtr<IOMemoryMap> bar0(pci->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0), OSNoRetain);
    if (!bar0) {
        IOLog("HarborNexus: cannot map BAR0\n");
        return NULL;
    }

    UInt32 count;
    if (!checkTable(bar0.get(), &count)) {
        return NULL;
    }
    return IOService::probe(provider, score);
}

void
HarborNexus::publishEntry(UInt32 index, UInt64 windowBase, IODeviceMemory *bar2)
{
    IOMemoryMap *bar0 = fBar0Map.get();
    UInt32 word = HDEV_HEADER_WORDS + index * HDEV_ENTRY_WORDS;
    UInt32 fourcc = readInfo(bar0, word);
    UInt64 base = readInfo(bar0, word + 1) | ((UInt64)readInfo(bar0, word + 2) << 32);
    UInt32 size = readInfo(bar0, word + 3);
    UInt32 irqInstance = readInfo(bar0, word + 4);
    UInt32 param = readInfo(bar0, word + 5);

    const HarborKind *kind = findKind(fourcc);
    if (kind == NULL) {
        IOLog("HarborNexus: entry %u has the unknown type 0x%08x, skipped\n", index, fourcc);
        return;
    }

    if (bar2 == NULL) {
        IOLog("HarborNexus: entry %u needs BAR2 but it is absent, skipped\n", index);
        return;
    }

    UInt64 windowSize = bar2->getLength();
    UInt64 offset = base - windowBase;
    if (size == 0 || base < windowBase || offset >= windowSize || size > windowSize - offset) {
        IOLog("HarborNexus: entry %u at 0x%llx size 0x%x is outside the BAR2 window, skipped\n", index,
            (unsigned long long)base, size);
        return;
    }

    OSSharedPtr<IODeviceMemory> slice(IODeviceMemory::withSubRange(bar2, offset, size), OSNoRetain);
    OSSharedPtr<HarborDevice> nub(OSTypeAlloc(HarborDevice), OSNoRetain);
    if (!slice || !nub
        || !nub->initWithEntry(kind->compatible, kind->paramKey, param, slice.get(),
            (UInt8)(irqInstance & 0xFF), (UInt8)((irqInstance >> 8) & 0xFF))) {
        IOLog("HarborNexus: cannot make the device for entry %u\n", index);
        return;
    }

    char location[24];
    snprintf(location, sizeof(location), "%llx", (unsigned long long)offset);
    nub->setLocation(location);

    if (!nub->attach(this)) {
        IOLog("HarborNexus: cannot attach the device for entry %u\n", index);
        return;
    }
    if (!fNubs->setObject(nub.get())) {
        IOLog("HarborNexus: cannot keep the device for entry %u\n", index);
        nub->detach(this);
        return;
    }
    nub->registerService();
}

void
HarborNexus::terminateNubs(void)
{
    if (!fNubs) {
        return;
    }
    for (unsigned int i = 0; i < fNubs->getCount(); i++) {
        IOService *nub = OSDynamicCast(IOService, fNubs->getObject(i));
        if (nub != NULL) {
            nub->terminate();
        }
    }
    fNubs.reset();
}

void
HarborNexus::closeProvider(void)
{
    if (fPci != NULL && fOpen) {
        fOpen = false;
        fPci->close(this);
    }
}

bool
HarborNexus::willTerminate(IOService *provider, IOOptionBits options)
{
    terminateNubs();
    closeProvider();
    return IOService::willTerminate(provider, options);
}

bool
HarborNexus::start(IOService *provider)
{
    if (!IOService::start(provider)) {
        return false;
    }

    fPci = OSDynamicCast(IOPCIDevice, provider);
    fOpen = false;
    if (fPci == NULL || !fPci->open(this)) {
        IOLog("HarborNexus: cannot open the PCI device\n");
        fPci = NULL;
        return false;
    }
    fOpen = true;
    fPci->setMemoryEnable(true);

    UInt32 count = 0;
    fBar0Map.reset(fPci->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0), OSNoRetain);
    if (!fBar0Map) {
        IOLog("HarborNexus: cannot map BAR0\n");
    } else if (checkTable(fBar0Map.get(), &count)) {
        IODeviceMemory *bar2 = fPci->getDeviceMemoryWithRegister(kIOPCIConfigBaseAddress2);
        fNubs.reset(OSArray::withCapacity(count > 0 ? count : 1), OSNoRetain);
        if (!fNubs) {
            IOLog("HarborNexus: cannot allocate the device list\n");
        } else {
            UInt64 windowBase = readInfo(fBar0Map.get(), 3) | ((UInt64)readInfo(fBar0Map.get(), 4) << 32);
            for (UInt32 i = 0; i < count; i++) {
                publishEntry(i, windowBase, bar2);
            }
            registerService();
            return true;
        }
    }

    fNubs.reset();
    fBar0Map.reset();
    closeProvider();
    fPci = NULL;
    return false;
}

void
HarborNexus::stop(IOService *provider)
{
    terminateNubs();
    fBar0Map.reset();
    closeProvider();
    fPci = NULL;
    IOService::stop(provider);
}
