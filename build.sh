#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
  echo 'Apple Silicon macOS required' >&2
  exit 1
fi
if [[ ! -f .deps/cef/include/cef_app.h ]]; then
  mkdir -p .deps
  name='cef_binary_156.0.34+g69a489b+chromium-156.0.8078.129_macosarm64_minimal.tar.xz'
  archive=".deps/$name"
  if [[ ! -f "$archive" ]]; then
    curl -fL --retry 2 "https://cef-builds.spotifycdn.com/${name//+/%2B}" -o "$archive.part"
    mv "$archive.part" "$archive"
  fi
  echo "6403eee9228056869299b493835e4db73e30bcfa  $archive" | shasum -c
  stage=$(mktemp -d .deps/cef.XXXXXX)
  trap 'rm -rf "$stage"' EXIT
  tar -xJf "$archive" -C "$stage" --strip-components 1
  mv "$stage" .deps/cef
fi
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel "$(sysctl -n hw.ncpu)"
