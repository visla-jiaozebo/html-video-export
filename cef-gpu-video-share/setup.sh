#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p vendor
archive=vendor/cef.tar.xz
url='https://cef-builds.spotifycdn.com/cef_binary_156.0.34%2Bg69a489b%2Bchromium-156.0.8078.129_macosarm64_minimal.tar.xz'
expected=6403eee9228056869299b493835e4db73e30bcfa
if [[ ! -f "$archive" ]]; then curl -fL --retry 3 "$url" -o "$archive.part"; mv "$archive.part" "$archive"; fi
actual=$(shasum -a 1 "$archive" | awk '{print $1}')
if [[ "$actual" != "$expected" ]]; then echo 'CEF checksum mismatch; delete vendor/cef.tar.xz and retry.' >&2; exit 1; fi
if ! compgen -G 'vendor/cef_binary*_minimal' >/dev/null; then tar -xJf "$archive" -C vendor; fi
printf 'CEF dependency ready. Run ./build.sh\n'
