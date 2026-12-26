// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_TEMP_H
#define _HARBOR_TEMP_H

#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOService.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <libkern/c++/OSSharedPtr.h>

// HarborTemperatureSensor registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_TEMP_CTRL       0x00
#define HARBOR_TEMP_STATUS     0x08
#define HARBOR_TEMP_C          0x18
#define HARBOR_TEMP_ALARM_HI   0x20
#define HARBOR_TEMP_ALARM_LO   0x28
#define HARBOR_TEMP_INT_STATUS 0x30
#define HARBOR_TEMP_INT_ENABLE 0x38
#define HARBOR_TEMP_REG_SIZE   0x40

#define HARBOR_TEMP_CTRL_ENABLE     0x01
#define HARBOR_TEMP_CTRL_CONTINUOUS 0x02

#define HARBOR_TEMP_STATUS_VALID 0x01

// The on-die temperature sensor of a Harbor SoC. It is polled. On a Harbor
// card in a host, it publishes card keys and leaves MaxTemperature alone.
class HarborTemp : public IOService
{
    OSDeclareDefaultStructors(HarborTemp)

private:
    OSSharedPtr<IOMemoryMap> fMap;
    OSSharedPtr<IOWorkLoop> fWorkLoop;
    OSSharedPtr<IOTimerEventSource> fTimer;
    // These change only on the work loop or with the timer removed.
    volatile UInt8 *fRegs;
    bool fLoggedLink;
    bool fCard;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    void linkDown(void);
    void poll(IOTimerEventSource *sender);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
};

#endif
