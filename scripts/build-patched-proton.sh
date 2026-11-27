#!/usr/bin/env bash
# Builds GE-Proton11-14-victory: GE-Proton11-14 with a wineserver that keeps a
# process's memory views in a tree (patches/wineserver-view-tree.patch, see
# docs/linux.md). Only the wineserver is built (a few minutes); everything
# else is copied from your GE-Proton11-14. scripts/play-proton.sh uses the
# result when it is there.
#
#   scripts/build-patched-proton.sh
#
# Needs: git, gcc, make, flex, bison, autoconf, perl, python3, curl.
#   Arch:   sudo pacman -S --needed base-devel git flex bison autoconf perl python curl
#   Fedora: sudo dnf install gcc make git flex bison autoconf perl python3 curl
#
# GE_PROTON_DIR: your GE-Proton11-14 (else looked for where Steam and umu keep
# it, else downloaded from its GitHub release). VICTORY_PROTON_BUILD: work
# folder (default ~/.cache/victory/proton-build). Untested end to end.
set -euo pipefail

tag=GE-Proton11-14
root=$(cd "$(dirname "$0")/.." && pwd)
patch=$root/patches/wineserver-view-tree.patch
tools=${STEAM_COMPAT_TOOLS:-$HOME/.local/share/Steam/compatibilitytools.d}
out=$tools/$tag-victory
work=${VICTORY_PROTON_BUILD:-${XDG_CACHE_HOME:-$HOME/.cache}/victory/proton-build}
mkdir -p "$work" "$tools"

for tool in git gcc make flex bison autoreconf perl python3 curl patch; do
    command -v "$tool" >/dev/null || { echo "Missing $tool: see the top of this script." >&2; exit 2; }
done

# 1. The GE-Proton11-14 to copy.
ge=${GE_PROTON_DIR:-}
if [[ -z $ge ]]; then
    for candidate in "$tools/$tag" "$HOME/.steam/root/compatibilitytools.d/$tag" \
        "$HOME/.local/share/umu/compatibilitytools/$tag"; do
        [[ -x $candidate/proton ]] && { ge=$candidate; break; }
    done
fi
if [[ -z $ge ]]; then
    echo "No $tag found: downloading its release." >&2
    url=https://github.com/GloriousEggroll/proton-ge-custom/releases/download/$tag
    (cd "$work" && curl -fL --retry 3 -O "$url/$tag.tar.gz" -O "$url/$tag.sha512sum" && sha512sum -c "$tag.sha512sum")
    tar -xzf "$work/$tag.tar.gz" -C "$tools"
    ge=$tools/$tag
fi
[[ -x $ge/files/bin/wineserver ]] || { echo "$ge has no files/bin/wineserver: not a GE-Proton build?" >&2; exit 2; }
echo "Base: $ge" >&2

# 2. The same Wine source GE built it from: the release's wine and wine-staging
#    submodules, with the WINE PATCHING part of GE's protonprep script (its
#    patches change the wineserver protocol: a plain Wine's would not do).
src=$work/proton-ge-custom
if [[ ! -d $src/.git ]]; then
    git clone --depth 1 --branch "$tag" https://github.com/GloriousEggroll/proton-ge-custom "$src"
fi
fetch_submodule() {
    local path=$1 url commit
    url=$(git -C "$src" config -f .gitmodules "submodule.$path.url")
    commit=$(git -C "$src" ls-tree HEAD "$path" | awk '{print $3}')
    if [[ $(git -C "$src/$path" rev-parse HEAD 2>/dev/null) != "$commit" ]]; then
        rm -rf "${src:?}/$path"
        git init -q "$src/$path"
        git -C "$src/$path" remote add origin "$url"
        git -C "$src/$path" fetch --depth 1 origin "$commit"
        git -C "$src/$path" checkout -q FETCH_HEAD
    fi
}
fetch_submodule wine
fetch_submodule wine-staging
# GE's prep reverts this commit of Valve's: it and its parent are needed.
git -C "$src/wine" fetch -q --depth 2 origin e813ca5771658b00875924ab88d525322e50d39f

prep=$work/wineprep.sh
{
    sed -n '1,/^### (1) PREP SECTION ###/p' "$src/patches/protonprep-valve-staging.sh"
    sed -n '/^### (2) WINE PATCHING ###/,/^### END WINE PATCHING ###/p' "$src/patches/protonprep-valve-staging.sh"
} > "$prep"
grep -q 'pushd wine' "$prep" || { echo "GE's protonprep script changed shape: no WINE PATCHING section." >&2; exit 1; }
echo "Applying GE's Wine patches (log: $work/wineprep.log)" >&2
# (Its revert needs a git identity; the prep resets the tree first, so a
# second run starts clean.)
(cd "$src" && GIT_AUTHOR_NAME=build GIT_AUTHOR_EMAIL=build@localhost \
    GIT_COMMITTER_NAME=build GIT_COMMITTER_EMAIL=build@localhost bash "$prep") > "$work/wineprep.log" 2>&1 || {
    echo "GE's Wine patches failed: see $work/wineprep.log" >&2; exit 1; }
if grep -qE '^[0-9]+ out of [0-9]+ hunks? FAILED' "$work/wineprep.log"; then
    echo "Some of GE's patches did not apply: see $work/wineprep.log" >&2; exit 1
fi

# 3. The view-tree patch, then only the wineserver.
patch -d "$src/wine" -p1 --forward < "$patch"
build=$work/wine-build
rm -rf "$build" && mkdir -p "$build"
echo "Configuring (log: $build/configure.log)" >&2
(cd "$build" && "$src/wine/configure" --enable-win64 --without-mingw --without-x --without-freetype \
    --without-wayland --without-vulkan --without-gstreamer --without-alsa --without-pulse --without-cups \
    --without-dbus --without-gnutls --without-sdl --without-udev --without-usb --without-v4l2 --without-pcap \
    --without-krb5 --without-netapi --without-opencl --without-sane --without-gphoto --without-oss \
    --without-capi --without-unwind --without-pcsclite --without-fontconfig --disable-tests \
    > configure.log 2>&1) || { echo "configure failed: see $build/configure.log" >&2; exit 1; }
echo "Building the wineserver" >&2
make -C "$build" -j"$(nproc)" server/wineserver > "$build/make.log" 2>&1 || {
    echo "Build failed: see $build/make.log" >&2; exit 1; }

# 4. A copy of GE-Proton11-14 with that wineserver, under its own name so
#    Steam lists both.
rm -rf "$out"
cp -a "$ge" "$out"
install -m 755 "$build/server/wineserver" "$out/files/bin/wineserver"
if [[ -f $out/compatibilitytool.vdf ]]; then
    sed -i "s/\"$tag\"/\"$tag-victory\"/g" "$out/compatibilitytool.vdf"
fi
echo "Installed $out" >&2
echo "scripts/play-proton.sh uses it from now on. If the title does not start" >&2
echo "(\"version mismatch\" in PROTON_LOG=1's log), remove that folder and tell us." >&2
