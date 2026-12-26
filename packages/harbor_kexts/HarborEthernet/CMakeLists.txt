# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
add_kext_bundle(HarborEthernet.kext INFO_PLIST Info.plist KERNEL_PRIVATE
    BUNDLE_IDENTIFIER com.lilithsemi.driver.HarborEthernet BUNDLE_VERSION 1.0.0)
set_property(TARGET HarborEthernet.kext PROPERTY OUTPUT_NAME HarborEthernet)

target_sources(HarborEthernet.kext PRIVATE HarborEthernet.cpp)

target_include_directories(HarborEthernet.kext PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/../Network/IONetworkingFamily/include)
target_link_libraries(HarborEthernet.kext PRIVATE xnu_kernel_private_headers)
# IONetworkingFamily is built with the private SPI, which changes its class layout.
target_compile_definitions(HarborEthernet.kext PRIVATE __PRIVATE_SPI__)
set_property(TARGET HarborEthernet.kext PROPERTY CXX_STANDARD 14)

install(TARGETS HarborEthernet.kext DESTINATION System/Library/Extensions COMPONENT BaseSystem)
