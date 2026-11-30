#!/bin/sh
# Build both installers from Linux into dist/:
#   dist/zigmol_<version>_amd64.deb      (Ubuntu / Debian; needs dpkg-deb)
#   dist/zigmol-<version>-setup.exe      (Windows; needs makensis, e.g. `apt install nsis`
#                                         or `conda create -n pack -c conda-forge nsis`)
# The version comes from build.zig.zon. MAKENSIS=path overrides the makensis binary.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
version=$(sed -n 's/^ *\.version = "\(.*\)",/\1/p' build.zig.zon)
makensis=${MAKENSIS:-makensis}
dist="$root/dist"
mkdir -p "$dist"

echo "== zigmol $version: Linux build"
zig build -Doptimize=ReleaseFast --prefix zig-out/linux
echo "== Windows build"
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast --prefix zig-out/windows

echo "== .deb"
sh packaging/deb/build.sh zig-out/linux/bin/zigmol "$version" "$dist"

echo "== Windows installer"
if command -v "$makensis" > /dev/null 2>&1; then
  "$makensis" -V2 -DVERSION="$version" -DEXE="$root/zig-out/windows/bin/zigmol.exe" -DOUT="$dist/zigmol-$version-setup.exe" packaging/windows/zigmol.nsi
  echo "$dist/zigmol-$version-setup.exe"
else
  echo "makensis not found: skipped the Windows installer (the exe is zig-out/windows/bin/zigmol.exe)" >&2
fi
ls -l "$dist"
