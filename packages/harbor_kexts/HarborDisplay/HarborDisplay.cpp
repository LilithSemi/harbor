// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOPlatformExpert.h>
#include <libkern/OSByteOrder.h>
#include <pexpert/pexpert.h>

#include "HarborDisplay.h"

// From com.apple.kpi.unsupported.
extern "C" int switch_to_video_console(void);
extern "C" void vc_progress_set(boolean_t enable, uint32_t vc_delay);

OSDefineMetaClassAndStructors(HarborDisplay, IOFramebuffer)

#define MODE_ID         1
#define DEPTH_INDEX     0
#define BYTES_PER_PIXEL 2
#define FORMAT_NAME     "r5g6b5"

// Encoding strings are a list that an empty string ends.
static const char sPixelFormats[] = "RRRRRGGGGGGBBBBB\0";

static UInt32
readCell(IORegistryEntry *entry, const char *key, UInt32 index = 0)
{
    OSData *data = OSDynamicCast(OSData, entry->getProperty(key));
    if (data == NULL || data->getLength() < (index + 1) * sizeof(UInt32)) {
        return 0;
    }
    return ((const UInt32 *)data->getBytesNoCopy())[index];
}

// Index of a string in a string list property, or -1.
static int
stringIndex(IOService *provider, const char *key, const char *want)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL) {
        return -1;
    }
    const char *s = (const char *)data->getBytesNoCopy();
    size_t len = data->getLength();
    int index = 0;
    for (size_t o = 0; o < len; index++) {
        size_t n = strnlen(s + o, len - o);
        if (n == strlen(want) && strncmp(s + o, want, n) == 0) {
            return index;
        }
        o += n + 1;
    }
    return -1;
}

// One reg field as the loader stores it: one cell is a u32, two or more cells
// end in one u64.
static UInt64
regField(const UInt8 *p, UInt32 cells)
{
    if (cells == 1) {
        return *(const UInt32 *)p;
    }
    UInt64 value;
    memcpy(&value, p + (cells - 2) * sizeof(UInt32), sizeof(value));
    return value;
}

// True when a reg range of a /reserved-memory child holds [base, base + size).
// Only these ranges are kept out of the RAM that XNU manages.
static bool
reservedCovers(UInt64 base, UInt64 size)
{
    IORegistryEntry *resmem = IORegistryEntry::fromPath("/reserved-memory", gIODTPlane);
    if (resmem == NULL) {
        IOLog("HarborDisplay: the device tree has no /reserved-memory node\n");
        return false;
    }
    UInt32 addrCells = 2;
    UInt32 sizeCells = 1;
    if (resmem->getProperty("#address-cells") != NULL) {
        addrCells = readCell(resmem, "#address-cells");
    }
    if (resmem->getProperty("#size-cells") != NULL) {
        sizeCells = readCell(resmem, "#size-cells");
    }
    UInt32 tupleBytes = (addrCells + sizeCells) * sizeof(UInt32);
    bool covered = false;
    OSIterator *children = resmem->getChildIterator(gIODTPlane);
    if (addrCells >= 1 && addrCells <= 4 && sizeCells >= 1 && sizeCells <= 4 && children != NULL) {
        IORegistryEntry *child;
        while (!covered && (child = OSDynamicCast(IORegistryEntry, children->getNextObject())) != NULL) {
            OSData *reg = OSDynamicCast(OSData, child->getProperty("reg"));
            if (reg == NULL) {
                continue;
            }
            const UInt8 *p = (const UInt8 *)reg->getBytesNoCopy();
            for (UInt32 o = 0; o + tupleBytes <= reg->getLength(); o += tupleBytes) {
                UInt64 start = regField(p + o, addrCells);
                UInt64 length = regField(p + o + addrCells * sizeof(UInt32), sizeCells);
                if (start <= base && base + size <= start + length) {
                    covered = true;
                    break;
                }
            }
        }
    }
    OSSafeReleaseNULL(children);
    resmem->release();
    if (!covered) {
        IOLog("HarborDisplay: no /reserved-memory child covers 0x%llx to 0x%llx, XNU can use those pages\n",
            base, base + size);
    }
    return covered;
}

UInt32
HarborDisplay::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

// The registers give the mode the hardware scans. The node gives the same
// mode, and a difference is logged and the register value is used.
static void
checkField(const char *name, UInt32 node, UInt32 hw)
{
    if (node != hw) {
        IOLog("HarborDisplay: %s is %u in the device tree and %u in the registers, %u is used\n", name, node,
            hw, hw);
    }
}

static void
splitTiming(UInt32 word, HarborDisplayTiming *t)
{
    t->frontPorch = word & 0x3FF;
    t->sync = (word >> 10) & 0x3FF;
    t->backPorch = (word >> 20) & 0x3FF;
    t->syncHigh = (word >> 30) & 1;
}

bool
HarborDisplay::readMode(IOService *provider)
{
    fH.active = readReg(HARBOR_DISPLAY_H_ACTIVE);
    fV.active = readReg(HARBOR_DISPLAY_V_ACTIVE);
    splitTiming(readReg(HARBOR_DISPLAY_H_TIMING), &fH);
    splitTiming(readReg(HARBOR_DISPLAY_V_TIMING), &fV);
    fPixelHz = readReg(HARBOR_DISPLAY_PIXEL_CLOCK);

    checkField("harbor,hactive", readCell(provider, "harbor,hactive"), fH.active);
    checkField("harbor,hfront-porch", readCell(provider, "harbor,hfront-porch"), fH.frontPorch);
    checkField("harbor,hsync-len", readCell(provider, "harbor,hsync-len"), fH.sync);
    checkField("harbor,hback-porch", readCell(provider, "harbor,hback-porch"), fH.backPorch);
    checkField("harbor,hsync-active", readCell(provider, "harbor,hsync-active"), fH.syncHigh);
    checkField("harbor,vactive", readCell(provider, "harbor,vactive"), fV.active);
    checkField("harbor,vfront-porch", readCell(provider, "harbor,vfront-porch"), fV.frontPorch);
    checkField("harbor,vsync-len", readCell(provider, "harbor,vsync-len"), fV.sync);
    checkField("harbor,vback-porch", readCell(provider, "harbor,vback-porch"), fV.backPorch);
    checkField("harbor,vsync-active", readCell(provider, "harbor,vsync-active"), fV.syncHigh);
    checkField("harbor,pixel-clock-hz", readCell(provider, "harbor,pixel-clock-hz"), fPixelHz);

    // IOFramebuffer does not set up a console under 128 pixels.
    if (fH.active < 128 || fV.active == 0 || fH.active > 8192 || fV.active > 8192 || fPixelHz == 0) {
        IOLog("HarborDisplay: mode %ux%u at %u Hz is not usable\n", fH.active, fV.active, fPixelHz);
        return false;
    }
    return true;
}

// Only rgb565 is supported. The stride is the one the hardware uses for it.
bool
HarborDisplay::readFormat(IOService *provider)
{
    UInt32 formats = readReg(HARBOR_DISPLAY_FORMATS);
    UInt32 format = readReg(HARBOR_DISPLAY_FORMAT);
    int index = stringIndex(provider, "harbor,formats", FORMAT_NAME);
    if ((formats & (1u << HARBOR_DISPLAY_FORMAT_RGB565)) == 0) {
        IOLog("HarborDisplay: FORMATS 0x%x has no rgb565\n", formats);
        return false;
    }
    if (index < 0) {
        IOLog("HarborDisplay: harbor,formats has no %s, FORMATS 0x%x is used\n", FORMAT_NAME, formats);
    }
    if (format != HARBOR_DISPLAY_FORMAT_RGB565) {
        IOLog("HarborDisplay: the display shows format %u, only rgb565 is supported\n", format);
        return false;
    }

    // FB_STRIDE is read only and gives the stride of the format in use.
    fStride = readReg(HARBOR_DISPLAY_FB_STRIDE);
    if (index >= 0) {
        checkField("harbor,strides", readCell(provider, "harbor,strides", (UInt32)index), fStride);
    }
    if (fStride < fH.active * BYTES_PER_PIXEL || (fStride % 4) != 0) {
        IOLog("HarborDisplay: stride %u does not hold %u pixels\n", fStride, fH.active);
        return false;
    }
    return true;
}

// The firmware leaves the display on with a reserved framebuffer. The kext
// shows that buffer and does not write FB_BASE.
bool
HarborDisplay::readFramebuffer(IOService *provider)
{
    UInt32 ctrl = readReg(HARBOR_DISPLAY_CTRL);
    UInt32 status = readReg(HARBOR_DISPLAY_STATUS);
    fFbBase = readReg(HARBOR_DISPLAY_FB_BASE);
    fFbBytes = (UInt64)fStride * fV.active;
    if ((ctrl & HARBOR_DISPLAY_CTRL_ENABLE) == 0 || fFbBase == 0) {
        IOLog("HarborDisplay: the firmware left no framebuffer, CTRL 0x%x FB_BASE 0x%llx\n", ctrl, fFbBase);
        return false;
    }
    // FB_BASE reads the buffer in use. A write that waits for the frame start
    // is not in it yet.
    if ((status & HARBOR_DISPLAY_STATUS_UPDATE_PENDING) != 0) {
        IOLog("HarborDisplay: an FB_BASE or CTRL update waits for a frame start, STATUS 0x%x, FB_BASE 0x%llx "
              "can "
              "be old\n",
            status, fFbBase);
        return false;
    }
    if ((fFbBase & PAGE_MASK) != 0) {
        IOLog(
            "HarborDisplay: framebuffer 0x%llx is not page aligned, a map would show other data\n", fFbBase);
        return false;
    }

    // harbor,scanout-memory is <base size>, with one or two cells for each.
    OSData *span = OSDynamicCast(OSData, provider->getProperty("harbor,scanout-memory"));
    UInt64 spanBase = 0;
    UInt64 spanSize = 0;
    if (span != NULL && span->getLength() == 2 * sizeof(UInt32)) {
        spanBase = readCell(provider, "harbor,scanout-memory", 0);
        spanSize = readCell(provider, "harbor,scanout-memory", 1);
    } else if (span != NULL && span->getLength() == 4 * sizeof(UInt32)) {
        spanBase = (UInt64)readCell(provider, "harbor,scanout-memory", 0) << 32
            | readCell(provider, "harbor,scanout-memory", 1);
        spanSize = (UInt64)readCell(provider, "harbor,scanout-memory", 2) << 32
            | readCell(provider, "harbor,scanout-memory", 3);
    }
    if (spanSize != 0 && (fFbBase < spanBase || fFbBase + fFbBytes > spanBase + spanSize)) {
        IOLog(
            "HarborDisplay: framebuffer 0x%llx to 0x%llx is not in harbor,scanout-memory 0x%llx to 0x%llx\n",
            fFbBase, fFbBase + fFbBytes, spanBase, spanBase + spanSize);
        return false;
    }
    // A map covers whole pages, so the last page must be reserved too.
    if (!reservedCovers(fFbBase, round_page(fFbBytes))) {
        return false;
    }
    if ((status & HARBOR_DISPLAY_STATUS_RUNNING) == 0) {
        IOLog("HarborDisplay: CTRL is set but the display does not run yet, STATUS 0x%x\n", status);
    }
    return true;
}

UInt32
HarborDisplay::refreshRate(void)
{
    UInt64 h = (UInt64)fH.active + fH.frontPorch + fH.sync + fH.backPorch;
    UInt64 v = (UInt64)fV.active + fV.frontPorch + fV.sync + fV.backPorch;
    return (UInt32)(((UInt64)fPixelHz << 16) / (h * v));
}

bool
HarborDisplay::start(IOService *provider)
{
    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_DISPLAY_REG_SIZE) {
        IOLog("HarborDisplay: %s has no register window\n", provider->getName());
        return false;
    }
    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();
    if (readReg(HARBOR_DISPLAY_STATUS) == 0xFFFFFFFF) {
        IOLog("HarborDisplay: %s reads all ones, the link is down\n", provider->getName());
        return false;
    }
    if (!readMode(provider) || !readFormat(provider) || !readFramebuffer(provider)) {
        return false;
    }

    UInt32 status = readReg(HARBOR_DISPLAY_STATUS);
    UInt32 underruns = readReg(HARBOR_DISPLAY_UNDERRUNS) & 0xFFFF;
    setProperty("HarborDisplayFramebuffer", fFbBase, 64);
    setProperty("HarborDisplayStride", fStride, 32);
    setProperty("HarborDisplayUnderruns", underruns, 32);

    // IOFramebuffer::start registers the service.
    if (!IOFramebuffer::start(provider)) {
        return false;
    }

    UInt32 hz = refreshRate();
    IOLog("HarborDisplay: %ux%u rgb565 at %u.%02u Hz, stride %u, framebuffer 0x%llx\n", fH.active, fV.active,
        hz >> 16, ((hz & 0xFFFF) * 100) >> 16, fStride, fFbBase);
    if ((status & (HARBOR_DISPLAY_STATUS_UNDERRUN | HARBOR_DISPLAY_STATUS_BUS_ERROR)) != 0
        || underruns != 0) {
        IOLog("HarborDisplay: STATUS 0x%x, underrun %u, bus error %u, %u underruns since reset\n", status,
            (status & HARBOR_DISPLAY_STATUS_UNDERRUN) != 0, (status & HARBOR_DISPLAY_STATUS_BUS_ERROR) != 0,
            underruns);
    }
    takeConsole();
    return true;
}

// IOFramebuffer gives the console only to a framebuffer under an IOPCIDevice,
// so the kext moves the text console to this screen itself.
void
HarborDisplay::takeConsole(void)
{
    IOPlatformExpert *pe = getPlatform();
    if (pe == NULL) {
        IOLog("HarborDisplay: no platform expert, the console stays on serial\n");
        return;
    }
    PE_Video video;
    bzero(&video, sizeof(video));
    // Bit 0 marks a physical address. The console maps it itself.
    video.v_baseAddr = (unsigned long)fFbBase | 1;
    video.v_rowBytes = fStride;
    video.v_width = fH.active;
    video.v_height = fV.active;
    video.v_depth = 16;
    video.v_display = kPEGraphicsMode;
    video.v_scale = kPEScaleFactor1x;

    vc_progress_set(FALSE, 0);
    pe->setConsoleInfo(&video, kPEReleaseScreen);
    pe->setConsoleInfo(NULL, kPETextMode);
    pe->setConsoleInfo(NULL, kPEAcquireScreen);
    pe->setConsoleInfo(NULL, kPEEnableScreen);
    switch_to_video_console();
    // The release step can bring back a paused progress bar over the text.
    vc_progress_set(FALSE, 0);
    fConsole = true;
    IOLog("HarborDisplay: the text console is on this display\n");
}

// A server client such as neuswc moves the console to serial when it opens,
// and its close does not move it back. With no server client left, the text
// console comes back to this display.
void
HarborDisplay::close(void)
{
    IOFramebuffer::close();
    if (fConsole && fServerConnect == NULL) {
        takeConsole();
    }
}

// The scanout stays on with the same buffer, so the last console text stays
// on the screen. kPEDisableScreen moves the console back to serial.
void
HarborDisplay::stop(IOService *provider)
{
    if (fConsole) {
        IOPlatformExpert *pe = getPlatform();
        if (pe != NULL) {
            pe->setConsoleInfo(NULL, kPEDisableScreen);
        }
        fConsole = false;
    }
    IOFramebuffer::stop(provider);
}

void
HarborDisplay::free(void)
{
    fRegs = NULL;
    fMap.reset();
    IOFramebuffer::free();
}

IOReturn
HarborDisplay::enableController(void)
{
    return kIOReturnSuccess;
}

const char *
HarborDisplay::getPixelFormats(void)
{
    return sPixelFormats;
}

IOItemCount
HarborDisplay::getDisplayModeCount(void)
{
    return 1;
}

IOReturn
HarborDisplay::getDisplayModes(IODisplayModeID *allDisplayModes)
{
    allDisplayModes[0] = MODE_ID;
    return kIOReturnSuccess;
}

IOReturn
HarborDisplay::getInformationForDisplayMode(IODisplayModeID displayMode, IODisplayModeInformation *info)
{
    if (displayMode != MODE_ID) {
        return kIOReturnUnsupportedMode;
    }
    bzero(info, sizeof(*info));
    info->nominalWidth = fH.active;
    info->nominalHeight = fV.active;
    info->refreshRate = refreshRate();
    info->maxDepthIndex = DEPTH_INDEX;
    info->flags = kDisplayModeValidFlag | kDisplayModeSafeFlag | kDisplayModeDefaultFlag;
    return kIOReturnSuccess;
}

UInt64
HarborDisplay::getPixelFormatsForDisplayMode(IODisplayModeID displayMode, IOIndex depth)
{
    return 0;
}

// Little endian 16-bit pixels, red in bits 15:11, green in 10:5, blue in 4:0.
IOReturn
HarborDisplay::getPixelInformation(
    IODisplayModeID displayMode, IOIndex depth, IOPixelAperture aperture, IOPixelInformation *pixelInfo)
{
    if (displayMode != MODE_ID || depth != DEPTH_INDEX || aperture != kIOFBSystemAperture) {
        return kIOReturnUnsupportedMode;
    }
    bzero(pixelInfo, sizeof(*pixelInfo));
    pixelInfo->activeWidth = fH.active;
    pixelInfo->activeHeight = fV.active;
    pixelInfo->bytesPerRow = fStride;
    strlcpy(pixelInfo->pixelFormat, sPixelFormats, sizeof(pixelInfo->pixelFormat));
    pixelInfo->pixelType = kIORGBDirectPixels;
    pixelInfo->componentMasks[0] = 0xF800;
    pixelInfo->componentMasks[1] = 0x07E0;
    pixelInfo->componentMasks[2] = 0x001F;
    pixelInfo->bitsPerPixel = 16;
    pixelInfo->componentCount = 3;
    // Green has 6 bits. IOFramebuffer reads this only when it is above 8, as
    // the console depth, so 5 keeps the depth at bitsPerPixel.
    pixelInfo->bitsPerComponent = 5;
    return kIOReturnSuccess;
}

IOReturn
HarborDisplay::getCurrentDisplayMode(IODisplayModeID *displayMode, IOIndex *depth)
{
    *displayMode = MODE_ID;
    *depth = DEPTH_INDEX;
    return kIOReturnSuccess;
}

IOReturn
HarborDisplay::setDisplayMode(IODisplayModeID displayMode, IOIndex depth)
{
    if (displayMode != MODE_ID || depth != DEPTH_INDEX) {
        return kIOReturnUnsupportedMode;
    }
    return kIOReturnSuccess;
}

IOReturn
HarborDisplay::getTimingInfoForDisplayMode(IODisplayModeID displayMode, IOTimingInformation *info)
{
    if (displayMode != MODE_ID) {
        return kIOReturnUnsupportedMode;
    }
    bzero(info, sizeof(*info));
    info->appleTimingID = kIOTimingIDInvalid;
    info->flags = kIODetailedTimingValid;
    IODetailedTimingInformationV2 *t = &info->detailedInfo.v2;
    t->signalConfig = kIODigitalSignal;
    t->pixelClock = fPixelHz;
    t->minPixelClock = fPixelHz;
    t->maxPixelClock = fPixelHz;
    t->horizontalActive = fH.active;
    t->horizontalBlanking = fH.frontPorch + fH.sync + fH.backPorch;
    t->horizontalSyncOffset = fH.frontPorch;
    t->horizontalSyncPulseWidth = fH.sync;
    t->verticalActive = fV.active;
    t->verticalBlanking = fV.frontPorch + fV.sync + fV.backPorch;
    t->verticalSyncOffset = fV.frontPorch;
    t->verticalSyncPulseWidth = fV.sync;
    t->horizontalSyncConfig = fH.syncHigh ? kIOSyncPositivePolarity : 0;
    t->verticalSyncConfig = fV.syncHigh ? kIOSyncPositivePolarity : 0;
    t->numLinks = 1;
    return kIOReturnSuccess;
}

IODeviceMemory *
HarborDisplay::getApertureRange(IOPixelAperture aperture)
{
    if (aperture != kIOFBSystemAperture) {
        return NULL;
    }
    return IODeviceMemory::withRange(fFbBase, fFbBytes);
}

IODeviceMemory *
HarborDisplay::getVRAMRange(void)
{
    return getApertureRange(kIOFBSystemAperture);
}
