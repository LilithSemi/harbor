// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOLib.h>

#include "HarborGPIO.h"
#include "HarborGPIOShared.h"
#include "HarborGPIOUserClient.h"

OSDefineMetaClassAndStructors(HarborGPIOUserClient, IOUserClient)

bool
HarborGPIOUserClient::initWithTask(task_t owningTask, void *securityID, UInt32 type)
{
    fGPIO = NULL;
    if (clientHasPrivilege(owningTask, kIOClientPrivilegeAdministrator) != kIOReturnSuccess) {
        return false;
    }
    return IOUserClient::initWithTask(owningTask, securityID, type);
}

bool
HarborGPIOUserClient::start(IOService *provider)
{
    fGPIO = OSDynamicCast(HarborGPIO, provider);
    if (fGPIO == NULL) {
        return false;
    }
    // A method call can come after the provider stops, so keep it alive.
    fGPIO->retain();
    return IOUserClient::start(provider);
}

void
HarborGPIOUserClient::free(void)
{
    if (fGPIO != NULL) {
        fGPIO->release();
        fGPIO = NULL;
    }
    IOUserClient::free();
}

IOReturn
HarborGPIOUserClient::clientClose(void)
{
    terminate();
    return kIOReturnSuccess;
}

IOReturn
HarborGPIOUserClient::readPin(OSObject *target, void *reference, IOExternalMethodArguments *args)
{
    (void)reference;
    HarborGPIOUserClient *self = (HarborGPIOUserClient *)target;
    UInt32 value = 0;
    IOReturn ret = self->fGPIO->userReadPin((UInt32)args->scalarInput[0], &value);
    args->scalarOutput[0] = value;
    return ret;
}

IOReturn
HarborGPIOUserClient::writePin(OSObject *target, void *reference, IOExternalMethodArguments *args)
{
    (void)reference;
    HarborGPIOUserClient *self = (HarborGPIOUserClient *)target;
    if (args->scalarInput[1] > 1) {
        return kIOReturnBadArgument;
    }
    return self->fGPIO->userWritePin((UInt32)args->scalarInput[0], (UInt32)args->scalarInput[1]);
}

IOReturn
HarborGPIOUserClient::setDirection(OSObject *target, void *reference, IOExternalMethodArguments *args)
{
    (void)reference;
    HarborGPIOUserClient *self = (HarborGPIOUserClient *)target;
    if (args->scalarInput[1] > 1) {
        return kIOReturnBadArgument;
    }
    return self->fGPIO->userSetDirection((UInt32)args->scalarInput[0], (UInt32)args->scalarInput[1]);
}

IOReturn
HarborGPIOUserClient::setIrq(OSObject *target, void *reference, IOExternalMethodArguments *args)
{
    (void)reference;
    HarborGPIOUserClient *self = (HarborGPIOUserClient *)target;
    if (args->scalarInput[1] > kHarborGPIOIrqBoth) {
        return kIOReturnBadArgument;
    }
    return self->fGPIO->userSetIrq((UInt32)args->scalarInput[0], (UInt32)args->scalarInput[1]);
}

IOReturn
HarborGPIOUserClient::takeIrqCount(OSObject *target, void *reference, IOExternalMethodArguments *args)
{
    (void)reference;
    HarborGPIOUserClient *self = (HarborGPIOUserClient *)target;
    UInt32 count = 0;
    IOReturn ret = self->fGPIO->userTakeIrqCount((UInt32)args->scalarInput[0], &count);
    args->scalarOutput[0] = count;
    return ret;
}

IOReturn
HarborGPIOUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *args,
    IOExternalMethodDispatch *dispatch, OSObject *target, void *reference)
{
    (void)dispatch;
    (void)target;
    // Each entry: function, scalar in, struct in, scalar out, struct out.
    static const IOExternalMethodDispatch methods[kHarborGPIOMethodCount] = {
        { &HarborGPIOUserClient::readPin, 1, 0, 1, 0 },
        { &HarborGPIOUserClient::writePin, 2, 0, 0, 0 },
        { &HarborGPIOUserClient::setDirection, 2, 0, 0, 0 },
        { &HarborGPIOUserClient::setIrq, 2, 0, 0, 0 },
        { &HarborGPIOUserClient::takeIrqCount, 1, 0, 1, 0 },
    };
    if (selector >= kHarborGPIOMethodCount) {
        return kIOReturnUnsupported;
    }
    if (fGPIO == NULL || isInactive() || fGPIO->isInactive()) {
        return kIOReturnNotAttached;
    }
    // The pin is a 64-bit scalar. A value above 32 bits must not wrap to a
    // valid pin.
    if (args->scalarInputCount >= 1 && args->scalarInput[0] > 0xFFFFFFFFull) {
        return kIOReturnBadArgument;
    }
    return IOUserClient::externalMethod(
        selector, args, (IOExternalMethodDispatch *)&methods[selector], this, reference);
}
