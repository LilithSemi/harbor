// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_GPIO_USER_CLIENT_H
#define _HARBOR_GPIO_USER_CLIENT_H

#include <IOKit/IOUserClient.h>

class HarborGPIO;

// Pin access for an administrator task. The selectors are in
// HarborGPIOShared.h.
class HarborGPIOUserClient : public IOUserClient
{
    OSDeclareDefaultStructors(HarborGPIOUserClient)

private:
    HarborGPIO *fGPIO;

    static IOReturn readPin(OSObject *target, void *reference, IOExternalMethodArguments *args);
    static IOReturn writePin(OSObject *target, void *reference, IOExternalMethodArguments *args);
    static IOReturn setDirection(OSObject *target, void *reference, IOExternalMethodArguments *args);
    static IOReturn setIrq(OSObject *target, void *reference, IOExternalMethodArguments *args);
    static IOReturn takeIrqCount(OSObject *target, void *reference, IOExternalMethodArguments *args);

public:
    virtual bool initWithTask(task_t owningTask, void *securityID, UInt32 type) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual IOReturn clientClose(void) APPLE_KEXT_OVERRIDE;
    virtual IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args,
        IOExternalMethodDispatch *dispatch, OSObject *target, void *reference) APPLE_KEXT_OVERRIDE;
};

#endif
