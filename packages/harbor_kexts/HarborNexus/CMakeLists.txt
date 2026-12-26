# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborNexus.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborNexus BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborNexus.kext PROPERTY OUTPUT_NAME HarborNexus)

target_sources(HarborNexus.kext PRIVATE
    HarborDevice.cpp
    HarborNexus.cpp
)

target_include_directories(HarborNexus.kext PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/../Platform/IOPCIFamily/include
)
target_link_libraries(HarborNexus.kext PRIVATE xnu_kernel_private_headers)
set_property(TARGET HarborNexus.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborNexus.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
