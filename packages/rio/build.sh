#!/usr/bin/env bash
# Builds Rio terminal from source inside an AlmaLinux 8/9 container.
# Called by the top-level build.sh. Writes artifacts to /build/output.
set -euo pipefail

VERSION="0.5.32"
NAME="rio"
SOURCE_URL="https://github.com/raphamorim/rio/archive/refs/tags/v${VERSION}.tar.gz"
# Build-time only: compiles Rio's Vulkan shaders. EL8 does not package it.
GLSLANG_TAG="16.7.0"
GLSLANG_URL="https://github.com/KhronosGroup/glslang/archive/refs/tags/${GLSLANG_TAG}.tar.gz"

DISTRO_ID=$(. /etc/os-release && echo "${ID}")
DISTRO_VERSION=$(. /etc/os-release && echo "${VERSION_ID}" | cut -d. -f1)
PLATFORM="${DISTRO_ID}${DISTRO_VERSION}"
ARCH=$(uname -m)

ARTIFACT_NAME="${NAME}-${VERSION}-${PLATFORM}-${ARCH}"

echo "==> Installing build dependencies"
dnf install -y --allowerasing \
    gcc gcc-c++ make cmake pkgconf-pkg-config python3 \
    freetype-devel fontconfig-devel \
    ncurses \
    tar curl ca-certificates

mkdir -p /build/src

echo "==> Building glslang ${GLSLANG_TAG}"
curl -fL "${GLSLANG_URL}" -o /build/src/glslang.tar.gz
tar -xzf /build/src/glslang.tar.gz -C /build/src
cmake -S "/build/src/glslang-${GLSLANG_TAG}" -B /build/glslang \
    -DCMAKE_BUILD_TYPE=Release -DENABLE_OPT=OFF -DGLSLANG_TESTS=OFF
cmake --build /build/glslang --target glslang-standalone --parallel "$(nproc)"
export GLSLANG_VALIDATOR=/build/glslang/StandAlone/glslang

echo "==> Installing Rust toolchain"
export RUSTUP_HOME=/build/rustup
export CARGO_HOME=/build/cargo
# The toolchain version comes from Rio's rust-toolchain.toml.
curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --default-toolchain none
source /build/cargo/env

echo "==> Downloading rio v${VERSION}"
curl -fL "${SOURCE_URL}" -o "/build/src/rio-${VERSION}.tar.gz"
tar -xzf "/build/src/rio-${VERSION}.tar.gz" -C /build/src

echo "==> Building rio"
cd "/build/src/rio-${VERSION}"
rustup toolchain install
cargo build --release --locked -p rioterm

echo "==> Installing into staging directory"
STAGING="/build/staging/${ARTIFACT_NAME}"
mkdir -p "${STAGING}/bin" "${STAGING}/share/applications" \
    "${STAGING}/share/icons/hicolor/scalable/apps" "${STAGING}/share/terminfo"
cp target/release/rio "${STAGING}/bin/rio"
cp misc/rio.desktop "${STAGING}/share/applications/rio.desktop"
cp misc/logo.svg "${STAGING}/share/icons/hicolor/scalable/apps/rio.svg"
tic -xe xterm-rio,rio -o "${STAGING}/share/terminfo" misc/rio.terminfo
cp LICENSE "${STAGING}/LICENSE"

echo "==> Linked libraries"
ldd "${STAGING}/bin/rio"

echo "==> Packaging"
TARBALL="/build/output/${ARTIFACT_NAME}.tar.gz"
tar -czf "${TARBALL}" -C /build/staging "${ARTIFACT_NAME}"

echo "==> Generating checksums"
cd /build/output
sha256sum "${ARTIFACT_NAME}.tar.gz" > "${ARTIFACT_NAME}.tar.gz.sha256"

echo "==> Done"
cat "${ARTIFACT_NAME}.tar.gz.sha256"
