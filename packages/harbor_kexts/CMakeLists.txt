# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
# This file replaces src/Kernel/Extensions/CMakeLists.txt in the PureDarwin tree.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../xnu/pd_apple_builtins.h")
    add_compile_options(-include "${CMAKE_CURRENT_SOURCE_DIR}/../xnu/pd_apple_builtins.h")
endif()

add_compile_definitions(XNU_PLATFORM_MacOSX=1)

if(PUREDARWIN_ARCH STREQUAL "x86_64" OR PUREDARWIN_ARM64)
    add_subdirectory(HarborGPIO)
    add_subdirectory(HarborNexus)
endif()
