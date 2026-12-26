# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborSdio.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborSdio BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborSdio.kext PROPERTY OUTPUT_NAME HarborSdio)

target_sources(HarborSdio.kext PRIVATE HarborSdio.cpp)

target_include_directories(HarborSdio.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborSdio.kext PRIVATE IOStorageFamilyHeaders xnu_kernel_private_headers)
set_property(TARGET HarborSdio.kext PROPERTY CXX_STANDARD 14)

install(TARGETS HarborSdio.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
