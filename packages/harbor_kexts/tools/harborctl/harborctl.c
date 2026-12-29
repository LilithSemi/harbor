// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IOKitLib.h>
#include <ctype.h>
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "HarborGPIOShared.h"

static void __dead2
usage(void)
{
    fprintf(stderr,
        "usage: harborctl gpio <pin> get\n"
        "       harborctl gpio <pin> set 0|1\n"
        "       harborctl gpio <pin> dir in|out\n"
        "       harborctl gpio <pin> irq rise|fall|both|off|count\n");
    exit(2);
}

static int
parsePin(const char *text, uint64_t *pin)
{
    // strtoull accepts spaces and a minus sign, thus the first character
    // must be a digit.
    char *end;
    errno = 0;
    unsigned long long value = strtoull(text, &end, 0);
    if (!isdigit((unsigned char)text[0]) || errno != 0 || *end != '\0') {
        fprintf(stderr, "harborctl: pin \"%s\" is not a number of 0 or more\n", text);
        return -1;
    }
    *pin = value;
    return 0;
}

static io_connect_t
openGPIO(void)
{
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("HarborGPIO"));
    if (service == IO_OBJECT_NULL) {
        fprintf(stderr, "harborctl: no HarborGPIO controller\n");
        exit(1);
    }
    io_connect_t connect = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &connect);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "harborctl: cannot open HarborGPIO: 0x%08x\n", kr);
        exit(1);
    }
    return connect;
}

static uint64_t
call(io_connect_t connect, uint32_t selector, uint64_t pin, uint64_t arg, int hasArg, int hasOut)
{
    uint64_t in[2] = { pin, arg };
    uint64_t out = 0;
    uint32_t outCount = hasOut ? 1 : 0;
    kern_return_t kr = IOConnectCallScalarMethod(
        connect, selector, in, hasArg ? 2 : 1, hasOut ? &out : NULL, hasOut ? &outCount : NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "harborctl: pin %llu: %s\n", (unsigned long long)pin, mach_error_string(kr));
        IOServiceClose(connect);
        exit(1);
    }
    return out;
}

int
main(int argc, char **argv)
{
    uint64_t pin;
    if (argc < 4 || strcmp(argv[1], "gpio") != 0 || parsePin(argv[2], &pin) != 0) {
        usage();
    }
    const char *verb = argv[3];
    const char *arg = argc > 4 ? argv[4] : NULL;
    if (argc > 5 || (strcmp(verb, "get") == 0) != (arg == NULL)) {
        usage();
    }

    uint32_t selector;
    uint64_t value = 0;
    int hasArg = 1;
    int hasOut = 0;
    if (strcmp(verb, "get") == 0) {
        selector = kHarborGPIOReadPin;
        hasArg = 0;
        hasOut = 1;
    } else if (strcmp(verb, "set") == 0) {
        selector = kHarborGPIOWritePin;
        if (strcmp(arg, "0") == 0) {
            value = 0;
        } else if (strcmp(arg, "1") == 0) {
            value = 1;
        } else {
            usage();
        }
    } else if (strcmp(verb, "dir") == 0) {
        selector = kHarborGPIOSetDirection;
        if (strcmp(arg, "in") == 0) {
            value = 0;
        } else if (strcmp(arg, "out") == 0) {
            value = 1;
        } else {
            usage();
        }
    } else if (strcmp(verb, "irq") == 0) {
        selector = kHarborGPIOSetIrq;
        if (strcmp(arg, "rise") == 0) {
            value = kHarborGPIOIrqRise;
        } else if (strcmp(arg, "fall") == 0) {
            value = kHarborGPIOIrqFall;
        } else if (strcmp(arg, "both") == 0) {
            value = kHarborGPIOIrqBoth;
        } else if (strcmp(arg, "off") == 0) {
            value = kHarborGPIOIrqOff;
        } else if (strcmp(arg, "count") == 0) {
            selector = kHarborGPIOTakeIrqCount;
            hasArg = 0;
            hasOut = 1;
        } else {
            usage();
        }
    } else {
        usage();
    }

    io_connect_t connect = openGPIO();
    uint64_t out = call(connect, selector, pin, value, hasArg, hasOut);
    if (hasOut) {
        printf("%llu\n", (unsigned long long)out);
    }
    IOServiceClose(connect);
    return 0;
}
