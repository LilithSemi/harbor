# Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
# harborctl, built like the PureDarwin ioreg tool. Call it from a PureDarwin
# target package set, which gives the cross toolchain, IOKit and libSystem.
{
  lib,
  stdenv,
  darwinCrossToolchain,
  nativeLd,
  libSystem,
  iokit,
  appleSdk,
  targetTriple ? "x86_64-apple-darwin20.4",
}:
let
  fs = lib.fileset;
  root = ../packages/harbor_kexts;
in
stdenv.mkDerivation {
  pname = "harborctl-${lib.head (lib.splitString "-" targetTriple)}";
  version = "0.1";

  src = fs.toSource {
    inherit root;
    fileset = fs.unions [
      (root + "/HarborGPIO/HarborGPIOShared.h")
      (root + "/tools/harborctl")
    ];
  };

  dontConfigure = true;
  dontFixup = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild
    SDK="${appleSdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    ${darwinCrossToolchain}/bin/${targetTriple}-clang \
      -isysroot "$SDK" -mmacosx-version-min=26.5 -Wall -Werror \
      -IHarborGPIO -I${libSystem}/usr/include \
      -F$SDK/System/Library/Frameworks -F${iokit}/System/Library/Frameworks \
      -L${libSystem}/usr/lib \
      -fuse-ld=${nativeLd}/bin/ld -nostdlib \
      -Wl,-dylib_file,/usr/lib/system/libdyld.dylib:${libSystem}/usr/lib/system/libdyld.dylib \
      -Wl,-platform_version,macos,26.5,26.5 \
      tools/harborctl/harborctl.c -framework IOKit -lSystem -o harborctl
    runHook postBuild
  '';

  installPhase = ''
    install -Dm755 harborctl $out/usr/sbin/harborctl
  '';

  meta = {
    description = "Bring-up CLI for the Harbor GPIO kext";
    license = lib.licenses.bsd2;
    platforms = lib.platforms.unix;
  };
}
