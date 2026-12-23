#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Put the Harbor drivers into a kernel tree as drivers/harbor:
#   sh install-intree.sh <kernel-src>
# A second run gives the same tree.

set -eu

die() {
	echo "install-intree: $*" >&2
	exit 1
}

[ $# -eq 1 ] || die "usage: install-intree.sh <kernel-src>"

ksrc=$1
here=$(cd "$(dirname "$0")" && pwd)
kmod=$(dirname "$here")
kconfig=$ksrc/drivers/Kconfig
kmake=$ksrc/drivers/Makefile
dest=$ksrc/drivers/harbor

[ -f "$kconfig" ] || die "$kconfig not found"
[ -f "$kmake" ] || die "$kmake not found"
grep -q '^endmenu' "$kconfig" || die "no endmenu in $kconfig"

sources=$(sed -n 's|^obj-\$(CONFIG_HARBOR_[A-Z0-9_]*)[[:space:]]*+=[[:space:]]*\(.*\)\.o$|\1.c|p' "$here/Makefile")
[ -n "$sources" ] || die "no drivers in $here/Makefile"

# Each driver in harbor_kmod must have a symbol.
for c in "$kmod"/*/*.c; do
	rel=${c#"$kmod"/}
	echo "$sources" | grep -qxF "$rel" || die "$rel has no line in $here/Makefile"
done
for sym in $(sed -n 's|^obj-\$(CONFIG_\(HARBOR_[A-Z0-9_]*\)).*|\1|p' "$here/Makefile"); do
	grep -qx "config $sym" "$here/Kconfig" || die "$sym is not in $here/Kconfig"
done

rm -rf "$dest"
mkdir -p "$dest"
cp "$here/Kconfig" "$here/Makefile" "$dest/"
for rel in $sources; do
	[ -f "$kmod/$rel" ] || die "$kmod/$rel not found"
	mkdir -p "$dest/$(dirname "$rel")"
	cp "$kmod/$rel" "$dest/$rel"
done

hook='source "drivers/harbor/Kconfig"'
if ! grep -qxF "$hook" "$kconfig"; then
	last=$(grep -n '^endmenu' "$kconfig" | tail -n 1 | cut -d: -f1)
	awk -v n="$last" -v hook="$hook" 'NR == n { print hook; print "" } { print }' \
		"$kconfig" >"$kconfig.harbor"
	mv "$kconfig.harbor" "$kconfig"
fi

rule='obj-$(CONFIG_HARBOR)		+= harbor/'
if ! grep -qxF "$rule" "$kmake"; then
	printf '%s\n' "$rule" >>"$kmake"
fi
