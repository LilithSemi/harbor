# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborGPIO.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborGPIO BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborGPIO.kext PROPERTY OUTPUT_NAME HarborGPIO)

target_sources(HarborGPIO.kext PRIVATE
    HarborGPIO.cpp
    HarborGPIOUserClient.cpp
)

target_include_directories(HarborGPIO.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborGPIO.kext PRIVATE xnu_kernel_private_headers)
set_property(TARGET HarborGPIO.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborGPIO.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
