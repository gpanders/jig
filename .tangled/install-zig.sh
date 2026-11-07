#!/bin/sh
set -eu

version=0.17.1
case "$(uname -m)" in
x86_64)
    arch=x86_64
    sha256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
    ;;
aarch64 | arm64)
    arch=aarch64
    sha256=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
    ;;
*)
    echo "no Zig build for $(uname -m)" >&2
    exit 1
    ;;
esac

name="zig-$arch-linux-$version"
dir="${XDG_CACHE_HOME:-$HOME/.cache}/zig-toolchains"
tarball="$dir/$name.tar.xz"
if [ ! -x "$dir/$name/zig" ]; then
    mkdir -p "$dir"
    # Mirrors in random order, then ziglang.org. The pinned hash makes an
    # untrusted mirror safe.
    {
        curl -fsSL --connect-timeout 10 https://ziglang.org/download/community-mirrors.txt | sort -R || true
        echo "https://ziglang.org/download/$version"
    } | while read -r mirror; do
        if curl -fsSL --connect-timeout 10 --max-time 300 -o "$tarball" "$mirror/$name.tar.xz?source=jig-ci" &&
            echo "$sha256  $tarball" | sha256sum -c --status -; then
            break
        fi
        echo "no valid $name.tar.xz from $mirror" >&2
        rm -f "$tarball"
    done
    if [ ! -f "$tarball" ]; then
        echo "could not download $name" >&2
        exit 1
    fi
    tar -xJf "$tarball" -C "$dir"
    rm "$tarball"
fi
ln -sf "$dir/$name/zig" /usr/local/bin/zig
zig version
