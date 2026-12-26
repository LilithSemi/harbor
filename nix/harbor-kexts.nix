# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
# The Harbor kexts, built with the PureDarwin kext builder. The source is the
# kext-only slice of the PureDarwin tree with packages/harbor_kexts put in
# src/Kernel/Extensions, so its CMakeLists.txt sets which kexts get built.
{
  lib,
  system,
  pure-darwin,
  arch,
  # The PCI nexus is for x86_64 and aarch64 hosts. A riscv64 SoC gets its
  # nubs from the device tree, and only there the SD host, the Ethernet MAC
  # and the display have a DMA path.
  kexts ? [
    "HarborGPIO"
    "HarborI2C"
    "HarborSPI"
    "HarborTemp"
    "HarborWatchdog"
  ]
  ++ lib.optional (arch != "riscv64") "HarborNexus"
  ++ lib.optionals (arch == "riscv64") [
    "HarborDisplay"
    "HarborEthernet"
    "HarborSdio"
  ],
}:
let
  fs = lib.fileset;
  # fileset takes a path, and the input is already in the store
  pdRoot = /. + builtins.unsafeDiscardStringContext pure-darwin.outPath;

  # sourceWith is not used by kextsOnlyFiles or xnuHeadersSource.
  pdSources = import "${pure-darwin}/nix/sources.nix" {
    inherit lib;
    sourceWith = _: _: null;
    sourceWithExtraFilter =
      _: _: _:
      null;
    frameworkHeadersOnly = _: _: true;
    libSystemSourcePaths = [ ];
  };

  src = fs.toSource {
    root = pdRoot;
    fileset = fs.unions [
      pdSources.kextsOnlyFiles
      (pdRoot + "/src/Kernel/Extensions/Platform/IOPCIFamily/include")
      (pdRoot + "/src/Kernel/Extensions/Storage/IOStorageFamily/CMakeLists.txt")
      (pdRoot + "/src/Kernel/Extensions/Storage/IOStorageFamily/include")
      (pdRoot + "/src/Kernel/Extensions/Network/IONetworkingFamily/include")
      (pdRoot + "/src/Kernel/Extensions/Bus/PDI2CFamily/CMakeLists.txt")
      (pdRoot + "/src/Kernel/Extensions/Bus/PDI2CFamily/include")
      (pdRoot + "/src/Kernel/Extensions/Bus/PDSPIFamily/CMakeLists.txt")
      (pdRoot + "/src/Kernel/Extensions/Bus/PDSPIFamily/include")
      (pdRoot + "/src/Kernel/Extensions/Graphics/IOGraphicsFamily/IOKit")
      (pdRoot + "/src/Kernel/Extensions/Input/IOHIDFamily/IOHIDSystem/IOKit")
    ];
  };

  pdKexts = pure-darwin.legacyPackages.${system}.kernel;

  # PureDarwin exports no riscv64 xnu headers and builds its riscv64 kexts
  # with the full kernel tree. The same build, changed to install only the
  # headers, gives them, as PureDarwin does for x86_64 and arm64.
  xnuHeadersRiscv64 =
    (pdKexts.kexts-riscv64.override {
      pname = "harbor-xnu-headers-riscv64";
      src = pdSources.xnuHeadersSource;
      buildTargets = [ "xnu_headers.extproj" ];
      installKexts = false;
      installKextNames = [ ];
      installXnuHeaders = true;
      xnuKernelConfig = "RELEASE";
      enableIOGraphicsFamily = false;
    }).overrideAttrs
      (old: {
        # The denylist check reads .c files that the headers source does not have.
        postPatch = (old.postPatch or "") + ''
          printf '#!/bin/sh\nexit 0\n' > src/Kernel/xnu/san/tools/validate_denylist.sh
        '';
      });

  # A PureDarwin kext build of the arch carries its toolchain and the prebuilt
  # xnu headers. Its arguments are changed to build the Harbor kexts.
  pdKext =
    {
      x86_64 = pdKexts.kexts-ms9133;
      aarch64 = pdKexts.kexts-arm64;
      riscv64 = pdKexts.kexts-riscv64.override {
        enableTools = false;
        enableIOGraphicsFamily = false;
        extraCmakeFlags = [
          "-DPUREDARWIN_KEXTS_ONLY=ON"
          "-DPUREDARWIN_PREBUILT_XNU_HEADERS=${xnuHeadersRiscv64}"
        ];
      };
    }
    .${arch};
  bundles = map (k: "${k}.kext") kexts;
in
(pdKext.override {
  pname = "harbor-kexts-${arch}";
  inherit src;
  buildTargets = bundles;
  installKextNames = bundles;
}).overrideAttrs
  (old: {
    postPatch = ''
      mkdir -p src/Kernel/Extensions
      cp -r ${../packages/harbor_kexts}/. src/Kernel/Extensions/
      chmod -R u+w src/Kernel/Extensions
    '';

    meta = old.meta // {
      license = lib.licenses.bsd2;
    };
  })
