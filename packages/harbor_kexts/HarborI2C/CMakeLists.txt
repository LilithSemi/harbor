# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborI2C.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborI2C BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborI2C.kext PROPERTY OUTPUT_NAME HarborI2C)

target_sources(HarborI2C.kext PRIVATE HarborI2C.cpp)

target_include_directories(HarborI2C.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborI2C.kext PRIVATE PDI2CFamilyHeaders xnu_kernel_private_headers)
set_property(TARGET HarborI2C.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborI2C.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
