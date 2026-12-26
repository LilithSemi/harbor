# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborSPI.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborSPI BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborSPI.kext PROPERTY OUTPUT_NAME HarborSPI)

target_sources(HarborSPI.kext PRIVATE HarborSPI.cpp)

target_include_directories(HarborSPI.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(HarborSPI.kext PRIVATE PDSPIFamilyHeaders xnu_kernel_private_headers)
set_property(TARGET HarborSPI.kext PROPERTY CXX_STANDARD 14)


install(TARGETS HarborSPI.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
