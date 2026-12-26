# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborDisplay.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborDisplay BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborDisplay.kext PROPERTY OUTPUT_NAME HarborDisplay)

target_sources(HarborDisplay.kext PRIVATE HarborDisplay.cpp)

# IOFramebuffer.h is in the IOGraphicsFamily tree, IOHIDTypes.h in IOHIDSystem.
target_include_directories(HarborDisplay.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/../Graphics/IOGraphicsFamily
    ${CMAKE_CURRENT_SOURCE_DIR}/../Input/IOHIDFamily/IOHIDSystem)
target_link_libraries(HarborDisplay.kext PRIVATE xnu_kernel_private_headers)
set_property(TARGET HarborDisplay.kext PROPERTY CXX_STANDARD 14)

install(TARGETS HarborDisplay.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
