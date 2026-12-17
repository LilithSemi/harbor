# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
# The Harbor kexts, built with the PureDarwin kext builder. The source is the
# kext-only slice of the PureDarwin tree with packages/harbor_kexts put in
# src/Kernel/Extensions, so its CMakeLists.txt sets which kexts get built.
{
  lib,
  pkgs,
  system,
  pure-darwin,
  arch,
  kexts ? [
    "HarborGPIO"
    "HarborI2C"
    "HarborNexus"
    "HarborSPI"
  ],
}:
let
  fs = lib.fileset;
  # fileset takes a path, and the input is already in the store
  pdRoot = /. + builtins.unsafeDiscardStringContext pure-darwin.outPath;

  # sourceWith is not used by kextsOnlyFiles.
  pdSources = import "${pure-darwin}/nix/sources.nix" {
    inherit pkgs;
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
      (pdRoot + "/src/Kernel/Extensions/IOPCIFamily/include")
      (pdRoot + "/src/Kernel/Extensions/PDI2CFamily/CMakeLists.txt")
      (pdRoot + "/src/Kernel/Extensions/PDI2CFamily/include")
      (pdRoot + "/src/Kernel/Extensions/PDSPIFamily/CMakeLists.txt")
      (pdRoot + "/src/Kernel/Extensions/PDSPIFamily/include")
    ];
  };

  # A PureDarwin kext build of the arch carries its toolchain and the prebuilt
  # xnu headers. Its arguments are changed to build the Harbor kexts.
  pdKexts = pure-darwin.legacyPackages.${system}.kernel;
  pdKext =
    {
      x86_64 = pdKexts.kexts-ms9133;
      aarch64 = pdKexts.kexts-arm64;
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
