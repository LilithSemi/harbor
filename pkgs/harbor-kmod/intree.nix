# Returns a kernelPatch that adds the Harbor drivers as drivers/harbor.
# The patch is made against the drivers/Kconfig and drivers/Makefile of src,
# so it applies cleanly to that kernel. Set CONFIG_HARBOR and the
# CONFIG_HARBOR_* symbols to enable the drivers.
#
#   kernelPatches = [
#     (pkgs.callPackage "${harbor}/pkgs/harbor-kmod/intree.nix" { } {
#       inherit (pkgs.linux_6_18) src;
#     })
#   ];
{
  lib,
  runCommand,
}:
{ src }:
let
  kmod = ../../packages/harbor_kmod;
  drivers = lib.fileset.toSource {
    root = kmod;
    fileset = lib.fileset.unions [
      (kmod + "/intree")
      (lib.fileset.fileFilter (file: file.hasExt "c") kmod)
    ];
  };
in
{
  name = "harbor-drivers";
  patch = runCommand "harbor-drivers.patch" { } ''
    mkdir -p a/drivers
    if [ -d ${src} ]; then
      cp ${src}/drivers/Kconfig ${src}/drivers/Makefile a/drivers/
    else
      tar -xf ${src} -C a --strip-components=1 --wildcards \
        '*/drivers/Kconfig' '*/drivers/Makefile'
    fi
    chmod -R u+w a
    cp -r a b
    sh ${drivers}/intree/install-intree.sh b
    find a b -exec touch -h -d @1 {} +
    diff -urN a b >$out && exit 1
    [ $? -eq 1 ]
  '';
}
