#!/bin/sh
set -eu

version=0.17.0
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
install_dir="$repo_root/.tools/zig-$version"

if [ -x "$install_dir/zig" ]; then
    actual_version=$("$install_dir/zig" version)
    if [ "$actual_version" != "$version" ]; then
        echo "unexpected Zig version in $install_dir: $actual_version" >&2
        exit 1
    fi
    echo "$install_dir/zig"
    exit 0
fi

os=$(uname -s)
arch=$(uname -m)
case "$os/$arch" in
    Darwin/arm64)
        archive=zig-aarch64-macos-$version.tar.xz
        sha256=b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a
        ;;
    Darwin/x86_64)
        archive=zig-x86_64-macos-$version.tar.xz
        sha256=4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6
        ;;
    Linux/x86_64)
        archive=zig-x86_64-linux-$version.tar.xz
        sha256=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
        ;;
    Linux/aarch64)
        archive=zig-aarch64-linux-$version.tar.xz
        sha256=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
        ;;
    *)
        echo "unsupported Zig bootstrap host: $os/$arch" >&2
        exit 1
        ;;
esac

mkdir -p "$repo_root/.tools"
stage=$(mktemp -d "$repo_root/.tools/zig-stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT HUP INT TERM

verify_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        actual_sha256=$(sha256sum "$1" | awk '{print $1}')
    else
        actual_sha256=$(shasum -a 256 "$1" | awk '{print $1}')
    fi
    [ "$actual_sha256" = "$sha256" ]
}

echo "Downloading pinned Zig $version ($archive)" >&2
url="https://ziglang.org/download/$version/$archive"
attempt=1
downloaded=0
while [ "$attempt" -le 6 ]; do
    if curl -fsSL -C - --connect-timeout 20 --speed-limit 4096 --speed-time 30 --max-time 600 \
        "$url" -o "$stage/$archive"; then
        if verify_sha256 "$stage/$archive"; then
            downloaded=1
            break
        fi
        echo "Zig archive checksum mismatch on attempt $attempt; retrying cleanly" >&2
        rm -f "$stage/$archive"
    else
        status=$?
        if [ -f "$stage/$archive" ] && verify_sha256 "$stage/$archive"; then
            downloaded=1
            break
        fi
        # Exit 33 (range unsupported) or HTTP errors (22, e.g. 416) warrant a clean retry.
        if [ "$status" -eq 33 ] || [ "$status" -eq 22 ]; then
            rm -f "$stage/$archive"
        fi
    fi
    if [ "$attempt" -lt 6 ]; then
        sleep $((attempt * 5))
    fi
    attempt=$((attempt + 1))
done
if [ "$downloaded" -ne 1 ]; then
    echo "Failed to download verified Zig archive after 6 attempts" >&2
    exit 1
fi

tar -xf "$stage/$archive" -C "$stage"
extracted="$stage/${archive%.tar.xz}"
if [ ! -x "$extracted/zig" ]; then
    echo "Zig archive did not contain the expected compiler" >&2
    exit 1
fi
mv "$extracted" "$install_dir"
echo "$install_dir/zig"
