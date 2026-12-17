# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborTemp.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborTemp BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborTemp.kext PROPERTY OUTPUT_NAME HarborTemp)

target_sources(HarborTemp.kext PRIVATE HarborTemp.cpp)

target_include_directories(HarborTemp.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborTemp.kext PRIVATE xnu_kernel_private_headers)
set_property(TARGET HarborTemp.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborTemp.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
