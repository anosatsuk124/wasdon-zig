#!/bin/sh
# Download and unpack a pinned swift.org toolchain without sudo.
# Usage: install-swift.sh <dest_root> <version> <os> <arch>
set -eu

DEST_ROOT="$1"
VERSION="$2"
HOST_OS="$3"
HOST_ARCH="$4"

MACOS_PKG_URL="https://download.swift.org/swift-${VERSION}-release/xcode/swift-${VERSION}-RELEASE/swift-${VERSION}-RELEASE-osx.pkg"
MACOS_PKG_SHA256="ccbfc46b166625613286abfa63b6e974b5b6a7c2205e5bc9e52d09f6e051e859"

mkdir -p "$DEST_ROOT"
TMP_DIR="$(mktemp -d "${DEST_ROOT}/tmp.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

case "$HOST_OS" in
  macos)
    PKG="$TMP_DIR/swift-${VERSION}-RELEASE-osx.pkg"
    curl -fL --retry 3 -o "$PKG" "$MACOS_PKG_URL"
    ACTUAL="$(shasum -a 256 "$PKG" | awk '{print $1}')"
    if [ "$ACTUAL" != "$MACOS_PKG_SHA256" ]; then
      echo "SHA-256 mismatch for $MACOS_PKG_URL: got $ACTUAL" >&2
      exit 1
    fi
    pkgutil --expand "$PKG" "$TMP_DIR/expanded"
    mkdir -p "$TMP_DIR/unpacked"
    for payload in "$TMP_DIR/expanded"/*.pkg/Payload; do
      tar -xf "$payload" -C "$TMP_DIR/unpacked"
    done
    SRC="$TMP_DIR/unpacked"
    for xc in "$TMP_DIR/unpacked"/*.xctoolchain; do
      if [ -d "$xc" ]; then
        SRC="$xc"
        break
      fi
    done
    rm -rf "$DEST_ROOT/toolchain"
    mv "$SRC" "$DEST_ROOT/toolchain"
    ;;
  linux)
    case "$HOST_ARCH" in
      x86_64)
        URL="https://download.swift.org/swift-${VERSION}-release/ubuntu2404/swift-${VERSION}-RELEASE/swift-${VERSION}-RELEASE-ubuntu24.04.tar.gz"
        ;;
      aarch64)
        URL="https://download.swift.org/swift-${VERSION}-release/ubuntu2404-aarch64/swift-${VERSION}-RELEASE/swift-${VERSION}-RELEASE-ubuntu24.04-aarch64.tar.gz"
        ;;
      *)
        echo "Unsupported Linux architecture: $HOST_ARCH" >&2
        exit 1
        ;;
    esac
    ARCHIVE="$TMP_DIR/swift-${VERSION}.tar.gz"
    curl -fL --retry 3 -o "$ARCHIVE" "$URL"
    mkdir -p "$TMP_DIR/unpacked"
    tar -xzf "$ARCHIVE" -C "$TMP_DIR/unpacked"
    SRC="$TMP_DIR/unpacked"
    for entry in "$TMP_DIR/unpacked"/*; do
      if [ -d "$entry" ]; then
        SRC="$entry"
        break
      fi
    done
    rm -rf "$DEST_ROOT/toolchain"
    mv "$SRC" "$DEST_ROOT/toolchain"
    ;;
  *)
    echo "Unsupported host platform for automatic Swift setup: ${HOST_OS}/${HOST_ARCH}" >&2
    exit 1
    ;;
esac
