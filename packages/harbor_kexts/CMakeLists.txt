# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
# This file replaces src/Kernel/Extensions/CMakeLists.txt in the PureDarwin tree.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../xnu/pd_apple_builtins.h")
    add_compile_options(-include "${CMAKE_CURRENT_SOURCE_DIR}/../xnu/pd_apple_builtins.h")
endif()

add_compile_definitions(XNU_PLATFORM_MacOSX=1)

# The riscv64 kernel uses the soft-float lp64 ABI and the medany code model.
if(PUREDARWIN_RISCV64)
    add_compile_options(-march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany)
endif()

if(PUREDARWIN_ARCH STREQUAL "x86_64" OR PUREDARWIN_ARM64 OR PUREDARWIN_RISCV64)
    # PureDarwin builds and ships the families. Only their headers are used here.
    set(PUREDARWIN_KEXT_HEADERS_ONLY ON)
    add_subdirectory(Bus/PDI2CFamily)
    add_subdirectory(Bus/PDSPIFamily)
    if(PUREDARWIN_RISCV64)
        add_subdirectory(Storage/IOStorageFamily)
    endif()
    unset(PUREDARWIN_KEXT_HEADERS_ONLY)

    add_subdirectory(HarborGPIO)
    add_subdirectory(HarborI2C)
    # On riscv64 the device tree gives the nubs, so the PCI nexus is not built.
    if(NOT PUREDARWIN_RISCV64)
        add_subdirectory(HarborNexus)
    endif()
    # The SD host, the Ethernet MAC and the display need a DMA path to memory,
    # which the PCI nexus does not give.
    if(PUREDARWIN_RISCV64)
        add_subdirectory(HarborDisplay)
        add_subdirectory(HarborEthernet)
        add_subdirectory(HarborSdio)
    endif()
    add_subdirectory(HarborSPI)
    add_subdirectory(HarborTemp)
    add_subdirectory(HarborWatchdog)
endif()
