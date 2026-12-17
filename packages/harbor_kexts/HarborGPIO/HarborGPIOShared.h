// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_GPIO_SHARED_H
#define _HARBOR_GPIO_SHARED_H

// Selectors of the HarborGPIO user client. All arguments are scalars, and the
// first input is the pin.
enum {
    kHarborGPIOReadPin = 0,       // out: the level on the pin
    kHarborGPIOWritePin = 1,      // in: 0 or 1
    kHarborGPIOSetDirection = 2,  // in: 0 input, 1 output
    kHarborGPIOSetIrq = 3,        // in: a kHarborGPIOIrq value
    kHarborGPIOTakeIrqCount = 4,  // out: the IRQ count, which then goes to 0
    kHarborGPIOMethodCount = 5,
};

enum {
    kHarborGPIOIrqOff = 0,
    kHarborGPIOIrqRise = 1,
    kHarborGPIOIrqFall = 2,
    kHarborGPIOIrqBoth = 3,
};

#endif
