#!/bin/sh
# Build the Ubuntu / Debian package: packaging/deb/build.sh <zigmol binary> <version> <out dir>
# Needs dpkg-deb (part of dpkg, always present on Debian-family systems).
set -eu
exe=$1
version=$2
out=$3
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
pkg="$stage/zigmol_${version}_amd64"

install -D -m 755 "$exe" "$pkg/usr/bin/zigmol"
install -D -m 644 "$here/zigmol.desktop" "$pkg/usr/share/applications/zigmol.desktop"
for size in 16 24 32 48 64 128 256 512; do
  install -D -m 644 "$root/assets/icons/zigmol-$size.png" "$pkg/usr/share/icons/hicolor/${size}x${size}/apps/zigmol.png"
done
install -D -m 644 "$root/LICENSE.md" "$pkg/usr/share/doc/zigmol/copyright"
install -D -m 644 "$root/THIRD_PARTY_NOTICES.md" "$pkg/usr/share/doc/zigmol/THIRD_PARTY_NOTICES.md"
install -D -m 644 "$root/README.md" "$pkg/usr/share/doc/zigmol/README.md"
install -D -m 644 "$root/README_jp.md" "$pkg/usr/share/doc/zigmol/README_jp.md"

mkdir -p "$pkg/DEBIAN"
size_kb=$(du -sk "$pkg/usr" | cut -f1)
cat > "$pkg/DEBIAN/control" <<EOF
Package: zigmol
Version: $version
Section: science
Priority: optional
Architecture: amd64
Installed-Size: $size_kb
Depends: libc6, libvulkan1
Recommends: zenity, ffmpeg
Maintainer: iwahibari <komadori0527@gmail.com>
Homepage: https://github.com/iwahibari/zigmol
Description: fast, light molecular structure viewer
 zigmol opens PDB, mmCIF, SDF and MOL2 structures and MD trajectories
 (DCD, XTC, NetCDF), draws cartoons, sticks, spheres and surfaces,
 and is driven by commands, the GUI or an LLM chat.
EOF

mkdir -p "$out"
dpkg-deb --build --root-owner-group "$pkg" "$out/zigmol_${version}_amd64.deb" > /dev/null
echo "$out/zigmol_${version}_amd64.deb"
