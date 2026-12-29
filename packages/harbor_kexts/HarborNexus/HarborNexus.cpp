// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/pci/IOPCIFamilyDefinitions.h>
#include <libkern/OSAtomic.h>
#include <libkern/OSByteOrder.h>
#include <libkern/libkern.h>

#include "HarborDevice.h"
#include "HarborNexus.h"

OSDefineMetaClassAndStructors(HarborNexus, IOInterruptController)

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

void
HarborNexus::writeBar0(IOMemoryMap *map, UInt32 offset, UInt32 value)
{
    volatile UInt32 *reg = (volatile UInt32 *)(map->getVirtualAddress() + offset);
    *reg = OSSwapHostToLittleInt32(value);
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

    UInt32 line = irqInstance & 0xFF;
    if (line != HDEV_NO_IRQ) {
        if (!fIrqName || line >= fLines) {
            IOLog("HarborNexus: entry %u uses IRQ line %u, but the nexus has no route for it\n", index, line);
        } else if (!nub->setInterrupt(fIrqName.get())) {
            IOLog("HarborNexus: cannot set the interrupt of entry %u\n", index);
            return;
        }
    }

    char location[24];
    snprintf(location, sizeof(location), "%llx", (unsigned long long)offset);
    nub->setLocation(location);

    if (!nub->attach(this)) {
        IOLog("HarborNexus: cannot attach the device for entry %u\n", index);
        return;
    }
    IOLockLock(fNubLock);
    bool kept = fNubs && fNubs->setObject(nub.get());
    IOLockUnlock(fNubLock);
    if (!kept) {
        IOLog("HarborNexus: cannot keep the device for entry %u\n", index);
        nub->detach(this);
        return;
    }
    nub->registerService();
}

void
HarborNexus::terminateNubs(void)
{
    IOLockLock(fNubLock);
    OSSharedPtr<OSArray> nubs(fNubs.detach(), OSNoRetain);
    IOLockUnlock(fNubLock);

    if (!nubs) {
        return;
    }
    for (unsigned int i = 0; i < nubs->getCount(); i++) {
        IOService *nub = OSDynamicCast(IOService, nubs->getObject(i));
        if (nub != NULL) {
            nub->terminate();
        }
    }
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
HarborNexus::init(OSDictionary *properties)
{
    if (!IOInterruptController::init(properties)) {
        return false;
    }
    fPci = NULL;
    fOpen = false;
    fIrqRegistered = false;
    fLines = 0;
    fEnabled = 0;
    fActive = 0;
    fMaskAll = false;
    fLinkDown = 0;
    fPciSourceCount = 0;
    vectors = NULL;
    fNubLock = IOLockAlloc();
    fIrqLock = IOSimpleLockAlloc();
    fLinkDownCall = thread_call_allocate(&HarborNexus::linkDownCall, this);
    return fNubLock != NULL && fIrqLock != NULL && fLinkDownCall != NULL;
}

void
HarborNexus::free(void)
{
    if (vectors != NULL) {
        for (UInt32 i = 0; i < HARBOR_MAX_LINES; i++) {
            if (vectors[i].interruptLock != NULL) {
                IOLockFree(vectors[i].interruptLock);
            }
        }
        IODelete(vectors, IOInterruptVector, HARBOR_MAX_LINES);
        vectors = NULL;
    }
    if (fLinkDownCall != NULL) {
        thread_call_free(fLinkDownCall);
        fLinkDownCall = NULL;
    }
    if (fIrqLock != NULL) {
        IOSimpleLockFree(fIrqLock);
        fIrqLock = NULL;
    }
    if (fNubLock != NULL) {
        IOLockFree(fNubLock);
        fNubLock = NULL;
    }
    fIrqName.reset();
    IOInterruptController::free();
}

// Call with fIrqLock held. A line in dispatch stays masked until its handler
// returns.
void
HarborNexus::writeMaskLocked(void)
{
    if (!fBar0Map) {
        return;
    }
    UInt32 lines = fMaskAll ? 0 : (fEnabled & ~fActive);
    writeBar0(fBar0Map.get(), HARBOR_REG_IRQ_MASK, lines << HARBOR_LINE_SHIFT);
}

// Call with fIrqLock held.
void
HarborNexus::setLineEnabledLocked(UInt32 line, bool enabled)
{
    if (line >= fLines) {
        return;
    }
    if (enabled) {
        // Clear a cause that latched while the line was off. The SoC ignores
        // this clear for a bit that it set after the last IRQ_CAUSE read. A
        // line that is still high sets the bit again.
        if (fBar0Map) {
            writeBar0(fBar0Map.get(), HARBOR_REG_IRQ_CAUSE, 1u << (HARBOR_LINE_SHIFT + line));
        }
        fEnabled |= 1u << line;
    } else {
        fEnabled &= ~(1u << line);
    }
    writeMaskLocked();
}

void
HarborNexus::setLineEnabled(UInt32 line, bool enabled)
{
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    setLineEnabledLocked(line, enabled);
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
}

bool
HarborNexus::addPciSource(int source, UInt32 lines)
{
    IOInterruptAction action = OSMemberFunctionCast(IOInterruptAction, this, &HarborNexus::handleInterrupt);
    if (fPci->registerInterrupt(source, this, action, (void *)(uintptr_t)lines) != kIOReturnSuccess) {
        IOLog("HarborNexus: cannot register PCI interrupt source %d\n", source);
        return false;
    }
    fPciSources[fPciSourceCount++] = source;
    return true;
}

// Vector 1 + i is line i when the PCI device has 1 + N MSI vectors. Else one
// vector, MSI vector 0 or INTx, reads IRQ_CAUSE and dispatches all lines.
bool
HarborNexus::setupInterrupts(void)
{
    UInt32 count = (readBar0(fBar0Map.get(), HARBOR_REG_CAPS) >> HARBOR_CAPS_VECTORS_SHIFT) & 0xF;
    fLines = count > HARBOR_MAX_LINES ? HARBOR_MAX_LINES : (count > 0 ? count - 1 : 0);

    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    writeMaskLocked();
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
    // This read lets the first enable of a line clear a cause from before.
    (void)readBar0(fBar0Map.get(), HARBOR_REG_IRQ_CAUSE);

    if (fLines == 0) {
        IOLog("HarborNexus: the SoC has no interrupt lines\n");
        return true;
    }

    int msi[HARBOR_MAX_LINES + 1];
    UInt32 msiCount = 0;
    int legacy = -1;
    int type;
    for (int source = 0; fPci->getInterruptType(source, &type) == kIOReturnSuccess; source++) {
        if ((type & kIOInterruptTypePCIMessaged) == 0) {
            if (legacy < 0) {
                legacy = source;
            }
        } else if (msiCount < HARBOR_MAX_LINES + 1) {
            msi[msiCount++] = source;
        }
    }
    if (msiCount == 0 && legacy < 0) {
        IOLog("HarborNexus: the PCI device has no interrupt, SoC interrupts are off\n");
        fLines = 0;
        return true;
    }

    vectors = IONewZero(IOInterruptVector, HARBOR_MAX_LINES);
    if (vectors == NULL) {
        return false;
    }
    for (UInt32 i = 0; i < HARBOR_MAX_LINES; i++) {
        vectors[i].interruptLock = IOLockAlloc();
        if (vectors[i].interruptLock == NULL) {
            return false;
        }
    }

    char name[40];
    snprintf(name, sizeof(name), "HarborNexus%016llX", (unsigned long long)getRegistryEntryID());
    fIrqName.reset(OSSymbol::withCString(name), OSNoRetain);
    if (!fIrqName) {
        return false;
    }
    getPlatform()->registerInterruptController((OSSymbol *)fIrqName.get(), this);
    fIrqRegistered = true;

    UInt32 all = (1u << fLines) - 1;
    const char *mode;
    if (msiCount >= 1 + fLines) {
        for (UInt32 i = 0; i < fLines; i++) {
            if (!addPciSource(msi[1 + i], 1u << i)) {
                return false;
            }
        }
        mode = "one MSI vector for each line";
    } else if (msiCount > 0) {
        if (!addPciSource(msi[0], all)) {
            return false;
        }
        mode = "MSI vector 0";
    } else {
        if (!addPciSource(legacy, all)) {
            return false;
        }
        mode = "INTx";
    }
    IOLog("HarborNexus: %u SoC lines on %s (%u MSI vectors)\n", fLines, mode, msiCount);
    return true;
}

// Stops all SoC interrupts. After this, no handler of the nexus runs.
void
HarborNexus::quiesceInterrupts(void)
{
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    fMaskAll = true;
    writeMaskLocked();
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);

    for (UInt32 i = 0; fPci != NULL && i < fPciSourceCount; i++) {
        fPci->disableInterrupt(fPciSources[i]);
    }
}

void
HarborNexus::teardownInterrupts(void)
{
    quiesceInterrupts();
    for (UInt32 i = 0; fPci != NULL && i < fPciSourceCount; i++) {
        fPci->unregisterInterrupt(fPciSources[i]);
    }
    fPciSourceCount = 0;
    if (fIrqRegistered) {
        getPlatform()->deregisterInterruptController((OSSymbol *)fIrqName.get());
        fIrqRegistered = false;
    }
}

// Runs in the interrupt handler. The nub teardown runs later in a thread.
void
HarborNexus::linkDown(void)
{
    if (!OSCompareAndSwap(0, 1, &fLinkDown)) {
        return;
    }
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    fMaskAll = true;
    writeMaskLocked();
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);

    retain();
    if (thread_call_enter(fLinkDownCall)) {
        release();
    }
}

void
HarborNexus::linkDownCall(thread_call_param_t self, thread_call_param_t unused)
{
    (void)unused;
    HarborNexus *nexus = (HarborNexus *)self;
    IOLog("HarborNexus: IRQ_CAUSE reads all ones, the link is down. All lines are masked and the devices "
          "stop\n");
    nexus->terminateNubs();
    nexus->release();
}

IOReturn
HarborNexus::handleInterrupt(void *refCon, IOService *nub, int source)
{
    (void)nub;
    (void)source;
    IOMemoryMap *bar0 = fBar0Map.get();
    if (bar0 == NULL || fLinkDown) {
        return kIOReturnSuccess;
    }

    // This read also makes sure that the SoC writes before the MSI are done.
    UInt32 cause = readBar0(bar0, HARBOR_REG_IRQ_CAUSE);
    if (cause == 0xFFFFFFFF) {
        linkDown();
        return kIOReturnSuccess;
    }

    // A line in fActive stays masked, and disableInterrupt waits until its
    // bit is clear.
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    UInt32 take = (cause >> HARBOR_LINE_SHIFT) & (UInt32)(uintptr_t)refCon & fEnabled & ~fActive;
    if (take != 0) {
        fActive |= take;
        writeMaskLocked();
    }
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
    if (take == 0) {
        return kIOReturnSuccess;
    }

    for (UInt32 pending = take; pending != 0; pending &= pending - 1) {
        UInt32 line = (UInt32)__builtin_ctz(pending);
        IOInterruptVector *vector = &vectors[line];
        vector->interruptActive = 1;
        // OSMemoryBarrier is private KPI. This is the same full fence.
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        if (!vector->interruptDisabledSoft && vector->interruptRegistered) {
            vector->handler(vector->target, vector->refCon, vector->nub, vector->source);
        } else {
            is = IOSimpleLockLockDisableInterrupt(fIrqLock);
            if (vector->interruptDisabledSoft || !vector->interruptRegistered) {
                vector->interruptDisabledHard = 1;
                setLineEnabledLocked(line, false);
            }
            IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
        }
        vector->interruptActive = 0;
    }

    // Clear the cause after the handlers. A line that is still high sets it
    // again, and the unmask then sends a new MSI.
    is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    fActive &= ~take;
    writeBar0(bar0, HARBOR_REG_IRQ_CAUSE, take << HARBOR_LINE_SHIFT);
    writeMaskLocked();
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
    return kIOReturnSuccess;
}

IOReturn
HarborNexus::registerInterrupt(
    IOService *nub, int source, void *target, IOInterruptHandler handler, void *refCon)
{
    OSArray *specs = OSDynamicCast(OSArray, nub->getProperty(gIOInterruptSpecifiersKey));
    OSData *spec = specs != NULL ? OSDynamicCast(OSData, specs->getObject((unsigned int)source)) : NULL;
    if (spec == NULL || spec->getLength() < sizeof(UInt32) || vectors == NULL) {
        return kIOReturnNoInterrupt;
    }
    UInt32 line = *(const UInt32 *)spec->getBytesNoCopy();
    if (line >= fLines) {
        IOLog("HarborNexus: %s asked for line %u of %u\n", nub->getName(), line, fLines);
        return kIOReturnNoInterrupt;
    }
    return IOInterruptController::registerInterrupt(nub, source, target, handler, refCon);
}

// The vector state changes under fIrqLock, so enable and disable on two CPUs
// cannot leave the line masked while it is enabled.
IOReturn
HarborNexus::enableInterrupt(IOService *nub, int source)
{
    IOInterruptVectorNumber line
        = *(const IOInterruptVectorNumber *)nub->_interruptSources[source].vectorData->getBytesNoCopy();
    if (vectors == NULL || line >= fLines) {
        return kIOReturnNoInterrupt;
    }
    IOInterruptVector *vector = &vectors[line];
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    if (vector->interruptDisabledSoft) {
        vector->interruptDisabledSoft = 0;
        if (vector->interruptDisabledHard) {
            vector->interruptDisabledHard = 0;
            setLineEnabledLocked(line, true);
        }
    }
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
    return kIOReturnSuccess;
}

// This masks the line at once. At thread level it also waits until the
// handler of the line is not in dispatch, so the caller can free the handler.
IOReturn
HarborNexus::disableInterrupt(IOService *nub, int source)
{
    IOInterruptVectorNumber line
        = *(const IOInterruptVectorNumber *)nub->_interruptSources[source].vectorData->getBytesNoCopy();
    if (vectors == NULL || line >= fLines) {
        return kIOReturnNoInterrupt;
    }
    IOInterruptVector *vector = &vectors[line];
    IOInterruptState is = IOSimpleLockLockDisableInterrupt(fIrqLock);
    vector->interruptDisabledSoft = 1;
    vector->interruptDisabledHard = 1;
    setLineEnabledLocked(line, false);
    IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);

    if (getPlatform()->atInterruptLevel()) {
        return kIOReturnSuccess;
    }
    // The dispatch runs on a different CPU and needs fIrqLock to clear
    // fActive. Thus release the lock between the reads.
    for (;;) {
        is = IOSimpleLockLockDisableInterrupt(fIrqLock);
        bool active = (fActive & (1u << line)) != 0;
        IOSimpleLockUnlockEnableInterrupt(fIrqLock, is);
        if (!active) {
            return kIOReturnSuccess;
        }
    }
}

IOReturn
HarborNexus::causeInterrupt(IOService *nub, int source)
{
    (void)nub;
    (void)source;
    return kIOReturnUnsupported;
}

bool
HarborNexus::vectorCanBeShared(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vectorNumber;
    (void)vector;
    return false;
}

int
HarborNexus::getVectorType(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vectorNumber;
    (void)vector;
    return kIOInterruptTypeLevel;
}

void
HarborNexus::disableVectorHard(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vector;
    setLineEnabled((UInt32)vectorNumber, false);
}

void
HarborNexus::enableVector(IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector)
{
    (void)vector;
    setLineEnabled((UInt32)vectorNumber, true);
}

bool
HarborNexus::willTerminate(IOService *provider, IOOptionBits options)
{
    terminateNubs();
    quiesceInterrupts();
    closeProvider();
    return IOInterruptController::willTerminate(provider, options);
}

bool
HarborNexus::start(IOService *provider)
{
    if (!IOInterruptController::start(provider)) {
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
    } else if (!checkTable(fBar0Map.get(), &count)) {
        // checkTable logs the cause.
    } else if (!setupInterrupts()) {
        IOLog("HarborNexus: cannot set up the SoC interrupts\n");
    } else {
        IODeviceMemory *bar2 = fPci->getDeviceMemoryWithRegister(kIOPCIConfigBaseAddress2);
        fNubs.reset(OSArray::withCapacity(count > 0 ? count : 1), OSNoRetain);
        if (!fNubs) {
            IOLog("HarborNexus: cannot allocate the device list\n");
        } else {
            UInt64 windowBase = readInfo(fBar0Map.get(), 3) | ((UInt64)readInfo(fBar0Map.get(), 4) << 32);
            for (UInt32 i = 0; i < count; i++) {
                publishEntry(i, windowBase, bar2);
            }
            for (UInt32 i = 0; i < fPciSourceCount; i++) {
                fPci->enableInterrupt(fPciSources[i]);
            }
            registerService();
            return true;
        }
    }

    terminateNubs();
    teardownInterrupts();
    fBar0Map.reset();
    closeProvider();
    fPci = NULL;
    return false;
}

void
HarborNexus::stop(IOService *provider)
{
    terminateNubs();
    teardownInterrupts();
    fBar0Map.reset();
    closeProvider();
    fPci = NULL;
    IOInterruptController::stop(provider);
}
