// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_DISPLAY_H
#define _HARBOR_DISPLAY_H

#include <IOKit/graphics/IOFramebuffer.h>
#include <libkern/c++/OSSharedPtr.h>

// HarborScanoutDisplay registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_DISPLAY_CTRL        0x00
#define HARBOR_DISPLAY_STATUS      0x08
#define HARBOR_DISPLAY_FB_BASE     0x10
#define HARBOR_DISPLAY_FB_STRIDE   0x18
#define HARBOR_DISPLAY_H_ACTIVE    0x20
#define HARBOR_DISPLAY_H_TIMING    0x28
#define HARBOR_DISPLAY_V_ACTIVE    0x30
#define HARBOR_DISPLAY_V_TIMING    0x38
#define HARBOR_DISPLAY_PIXEL_CLOCK 0x50
#define HARBOR_DISPLAY_FORMAT      0x58
#define HARBOR_DISPLAY_FORMATS     0x60
#define HARBOR_DISPLAY_UNDERRUNS   0x68
#define HARBOR_DISPLAY_REG_SIZE    0x70

#define HARBOR_DISPLAY_CTRL_ENABLE           0x01
#define HARBOR_DISPLAY_STATUS_RUNNING        0x01
#define HARBOR_DISPLAY_STATUS_UPDATE_PENDING 0x02
#define HARBOR_DISPLAY_STATUS_UNDERRUN       0x04
#define HARBOR_DISPLAY_STATUS_BUS_ERROR      0x10

// Format codes, the bit order of FORMATS.
#define HARBOR_DISPLAY_FORMAT_RGB565 0

struct HarborDisplayTiming {
    UInt32 active;
    UInt32 frontPorch;
    UInt32 sync;
    UInt32 backPorch;
    UInt32 syncHigh;
};

// The console and graphics on the framebuffer that the firmware left on a
// Harbor scanout display.
class HarborDisplay : public IOFramebuffer
{
    OSDeclareDefaultStructors(HarborDisplay)

private:
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;

    HarborDisplayTiming fH;
    HarborDisplayTiming fV;
    UInt32 fPixelHz;
    UInt32 fStride;
    UInt64 fFbBase;
    UInt64 fFbBytes;
    bool fConsole;

    UInt32 readReg(UInt32 offset);
    bool readMode(IOService *provider);
    bool readFormat(IOService *provider);
    bool readFramebuffer(IOService *provider);
    UInt32 refreshRate(void);
    void takeConsole(void);

public:
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Woverloaded-virtual"
    virtual void close(void) APPLE_KEXT_OVERRIDE;
#pragma clang diagnostic pop

    virtual IOReturn enableController(void) APPLE_KEXT_OVERRIDE;
    virtual const char *getPixelFormats(void) APPLE_KEXT_OVERRIDE;
    virtual IOItemCount getDisplayModeCount(void) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getDisplayModes(IODisplayModeID *allDisplayModes) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getInformationForDisplayMode(
        IODisplayModeID displayMode, IODisplayModeInformation *info) APPLE_KEXT_OVERRIDE;
    virtual UInt64 getPixelFormatsForDisplayMode(
        IODisplayModeID displayMode, IOIndex depth) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getPixelInformation(IODisplayModeID displayMode, IOIndex depth, IOPixelAperture aperture,
        IOPixelInformation *pixelInfo) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getCurrentDisplayMode(IODisplayModeID *displayMode, IOIndex *depth) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setDisplayMode(IODisplayModeID displayMode, IOIndex depth) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getTimingInfoForDisplayMode(
        IODisplayModeID displayMode, IOTimingInformation *info) APPLE_KEXT_OVERRIDE;
    virtual IODeviceMemory *getApertureRange(IOPixelAperture aperture) APPLE_KEXT_OVERRIDE;
    virtual IODeviceMemory *getVRAMRange(void) APPLE_KEXT_OVERRIDE;
};

#endif
