#!/bin/sh
set -eu

version=0.17.0
case "$(uname -m)" in
x86_64)
    arch=x86_64
    sha256=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
    ;;
aarch64 | arm64)
    arch=aarch64
    sha256=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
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
        if curl -fsSL --connect-timeout 10 --max-time 300 -o "$tarball" "$mirror/$name.tar.xz?source=jig-buildkite" &&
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
export PATH="$dir/$name:$PATH"
zig version
