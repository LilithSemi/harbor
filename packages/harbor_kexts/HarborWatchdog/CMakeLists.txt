# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborWatchdog.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborWatchdog BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborWatchdog.kext PROPERTY OUTPUT_NAME HarborWatchdog)

target_sources(HarborWatchdog.kext PRIVATE HarborWatchdog.cpp HarborCardWatchdog.cpp HarborWdtCore.cpp)

target_include_directories(HarborWatchdog.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborWatchdog.kext PRIVATE xnu_kernel_private_headers)
set_property(TARGET HarborWatchdog.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborWatchdog.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
