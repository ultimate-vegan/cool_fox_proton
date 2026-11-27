#!/usr/bin/env bash
# Builds <your GE-Proton>-victory, e.g. GE-Proton11-13-victory: your installed
# GE-Proton with a wineserver that keeps a process's memory views in a tree
# (patches/wineserver-view-tree.patch, see docs/linux.md). Only the wineserver
# is built (a few minutes), from the same GE source as your copy; everything
# else is copied from it. scripts/play-proton.sh uses the result when it is
# there.
#
#   scripts/build-patched-proton.sh
#
# Needs: git, gcc, make, flex, bison, autoconf, perl, python3.
#   Arch:   sudo pacman -S --needed base-devel git flex bison autoconf perl python
#   Fedora: sudo dnf install gcc make git flex bison autoconf perl python3
#
# GE_PROTON_DIR: the GE-Proton to build from (else the newest one where Steam
# and umu keep them; scripts/play-proton.sh has umu download one on its first
# run). VICTORY_PROTON_BUILD: work folder (default
# ~/.cache/victory/proton-build). Untested end to end.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
patch=$root/patches/wineserver-view-tree.patch
# Where Steam (native or Flatpak) and umu keep compatibility tools.
places=(${STEAM_COMPAT_TOOLS:+"$STEAM_COMPAT_TOOLS"} "$HOME/.local/share/Steam/compatibilitytools.d"
    "$HOME/.steam/steam/compatibilitytools.d" "$HOME/.steam/root/compatibilitytools.d"
    "$HOME/.var/app/com.valvesoftware.Steam/data/Steam/compatibilitytools.d"
    "$HOME/.local/share/umu/compatibilitytools")
work=${VICTORY_PROTON_BUILD:-${XDG_CACHE_HOME:-$HOME/.cache}/victory/proton-build}
mkdir -p "$work"

for tool in git gcc make flex bison autoreconf perl python3 patch; do
    command -v "$tool" >/dev/null || { echo "Missing $tool: see the top of this script." >&2; exit 2; }
done

# 1. The GE-Proton to copy: the one asked for, else the newest installed
#    (not one of ours).
ge=${GE_PROTON_DIR:-}
if [[ -z $ge ]]; then
    ge=$(for dir in "${places[@]}"; do
            for candidate in "$dir"/GE-Proton*; do
                if [[ -x $candidate/proton && $candidate != *-victory ]]; then printf '%s\n' "$candidate"; fi
            done
        done | awk -F/ '{print $NF "\t" $0}' | sort -V -k1,1 | tail -n 1 | cut -f2)
fi
[[ -n $ge ]] || {
    echo "No GE-Proton found in:" >&2
    printf '  %s\n' "${places[@]}" >&2
    echo "Set GE_PROTON_DIR to yours, or run scripts/play-proton.sh once (umu downloads the newest)." >&2
    exit 2
}
ge=$(realpath "$ge")
[[ -x $ge/files/bin/wineserver ]] || { echo "$ge has no files/bin/wineserver: not a GE-Proton build?" >&2; exit 2; }
# Its release name, from its own version file ("<time> GE-ProtonX-Y") if it
# has one, else its folder's less an architecture (GE-Proton11-14-x86_64).
name=$(basename "$ge")
tag=$(sed -E 's/-(x86_64|amd64|arm64|aarch64)$//' <<<"$name")
if [[ -f $ge/version ]]; then
    named=$(awk '{print $2}' "$ge/version")
    [[ $named == GE-Proton* ]] && tag=$named
fi
git ls-remote --exit-code --tags https://github.com/GloriousEggroll/proton-ge-custom "refs/tags/$tag" >/dev/null || {
    echo "$ge says it is $tag, which has no tag in GE's repository: set GE_PROTON_DIR to a GE-Proton release." >&2
    exit 2
}
# Beside it, where Steam and play-proton.sh look.
out=$(dirname "$ge")/$tag-victory
echo "Base: $ge ($tag)" >&2

# 2. The same Wine source GE built it from: the release's wine and wine-staging
#    submodules, with the WINE PATCHING part of GE's protonprep script (its
#    patches change the wineserver protocol: a plain Wine's would not do).
src=$work/$tag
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

# What Proton's own build makes next (its Makefile.in, .wine-post-source):
# the Vulkan headers and thunks, which Valve's Wine does not keep in its tree
# (configure's makedep stops at a missing wine/vulkan.h without them), then
# the spec files. make_vulkan reads the vk.xml and video.xml beside it.
echo "Generating Wine's Vulkan headers" >&2
(cd "$src/wine" && XDG_CACHE_HOME=$work python3 dlls/winevulkan/make_vulkan -x vk.xml -X video.xml) \
    > "$work/make_vulkan.log" 2>&1 || { echo "make_vulkan failed: see $work/make_vulkan.log" >&2; exit 1; }
[[ -f $src/wine/include/wine/vulkan.h ]] || { echo "make_vulkan made no include/wine/vulkan.h: see $work/make_vulkan.log" >&2; exit 1; }
(cd "$src/wine" && tools/make_specfiles) > "$work/make_specfiles.log" 2>&1 || true

# 3. The view-tree patch, then only the wineserver.
patch -d "$src/wine" -p1 --forward --dry-run < "$patch" >/dev/null || {
    echo "wineserver-view-tree.patch does not apply to $tag's Wine (it was made for GE-Proton11-14)." >&2
    exit 1
}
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

# 4. A copy of the GE-Proton with that wineserver, under its own name so
#    Steam lists both.
rm -rf "$out"
cp -a "$ge" "$out"
install -m 755 "$build/server/wineserver" "$out/files/bin/wineserver"
if [[ -f $out/compatibilitytool.vdf ]]; then
    sed -i -e "s/\"$name\"/\"$tag-victory\"/g" -e "s/\"$tag\"/\"$tag-victory\"/g" "$out/compatibilitytool.vdf"
fi
echo "Installed $out" >&2
echo "scripts/play-proton.sh uses it from now on. If the title does not start" >&2
echo "(\"version mismatch\" in PROTON_LOG=1's log), remove that folder and tell us." >&2
