// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_NEXUS_H
#define _HARBOR_NEXUS_H

#include <IOKit/IOInterruptController.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <kern/thread_call.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSSharedPtr.h>
#include <libkern/c++/OSSymbol.h>

// BAR0 of the Harbor PCIe DMA engine.
#define HARBOR_REG_ID        0x000
#define HARBOR_REG_CAPS      0x004
#define HARBOR_REG_IRQ_CAUSE 0x010
#define HARBOR_REG_IRQ_MASK  0x014
#define HARBOR_REG_INFO      0x100

#define HARBOR_ID             0x48444d41 // "HDMA"
#define HARBOR_INFO_MAX_WORDS 960

// CAPS bits 20-23 hold 1 + the number of SoC lines. SoC line i is IRQ_CAUSE
// and IRQ_MASK bit 8 + i, and MSI vector 1 + i.
#define HARBOR_CAPS_VECTORS_SHIFT 20
#define HARBOR_LINE_SHIFT         8
#define HARBOR_MAX_LINES          7

// HDEV device table in the INFO words.
#define HDEV_MAGIC        0x48444556 // "HDEV"
#define HDEV_VERSION      1
#define HDEV_HEADER_WORDS 5
#define HDEV_ENTRY_WORDS  6
#define HDEV_NO_IRQ       0xFF

// The PCI nexus of a Harbor SoC. It publishes one HarborDevice per entry of
// the HDEV table and is the interrupt controller of these devices.
class HarborNexus : public IOInterruptController
{
    OSDeclareDefaultStructors(HarborNexus)

private:
    IOPCIDevice *fPci;
    bool fOpen;
    OSSharedPtr<IOMemoryMap> fBar0Map;
    OSSharedPtr<OSArray> fNubs;
    IOLock *fNubLock;

    OSSharedPtr<const OSSymbol> fIrqName;
    bool fIrqRegistered;
    IOSimpleLock *fIrqLock;
    thread_call_t fLinkDownCall;
    UInt32 fLines;
    UInt32 fEnabled;
    UInt32 fActive;
    bool fMaskAll;
    volatile UInt32 fLinkDown;
    int fPciSources[HARBOR_MAX_LINES];
    UInt32 fPciSourceCount;

    static UInt32 readBar0(IOMemoryMap *map, UInt32 offset);
    static void writeBar0(IOMemoryMap *map, UInt32 offset, UInt32 value);
    static UInt32 readInfo(IOMemoryMap *map, UInt32 word);
    static bool checkTable(IOMemoryMap *bar0, UInt32 *count);
    static void linkDownCall(thread_call_param_t self, thread_call_param_t unused);

    void publishEntry(UInt32 index, UInt64 windowBase, IODeviceMemory *bar2);
    void terminateNubs(void);
    void closeProvider(void);

    bool setupInterrupts(void);
    bool addPciSource(int source, UInt32 lines);
    void quiesceInterrupts(void);
    void teardownInterrupts(void);
    void writeMaskLocked(void);
    void setLineEnabledLocked(UInt32 line, bool enabled);
    void setLineEnabled(UInt32 line, bool enabled);
    void linkDown(void);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;

    virtual IOService *probe(IOService *provider, SInt32 *score) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual bool willTerminate(IOService *provider, IOOptionBits options) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

    virtual IOReturn registerInterrupt(IOService *nub, int source, void *target, IOInterruptHandler handler,
        void *refCon) APPLE_KEXT_OVERRIDE;
    virtual IOReturn enableInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn disableInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn causeInterrupt(IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual IOReturn handleInterrupt(void *refCon, IOService *nub, int source) APPLE_KEXT_OVERRIDE;
    virtual bool vectorCanBeShared(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual int getVectorType(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual void disableVectorHard(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
    virtual void enableVector(
        IOInterruptVectorNumber vectorNumber, IOInterruptVector *vector) APPLE_KEXT_OVERRIDE;
};

#endif
