#!/usr/bin/env bash
# Builds opencode from source inside an AlmaLinux 8/9 container.
# Called by the top-level build.sh. Writes artifacts to /build/output.
set -euo pipefail

VERSION="2.6.5"
BUN_VERSION="1.4.4"
NAME="opencode-v2"
SOURCE_URL="https://github.com/anomalyco/opencode/archive/refs/tags/v${VERSION}.tar.gz"
PWSH_VERSION="7.4.6"
PWSH_URL="https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/powershell-${PWSH_VERSION}-linux-x64.tar.gz"
BUN_URL="https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-x64-baseline.zip"

DISTRO_ID=$(. /etc/os-release && echo "${ID}")
DISTRO_VERSION=$(. /etc/os-release && echo "${VERSION_ID}" | cut -d. -f1)
PLATFORM="${DISTRO_ID}${DISTRO_VERSION}"
ARCH=$(uname -m)

ARTIFACT_NAME="${NAME}-${VERSION}-${PLATFORM}-${ARCH}"

echo "==> Installing build dependencies"
dnf install -y --allowerasing curl tar unzip ca-certificates git python38 make gcc gcc-c++ cmake libicu gcc-toolset-12-gcc gcc-toolset-12-gcc-c++

echo "==> Installing bun v${BUN_VERSION} (baseline)"
mkdir -p /build/bun
curl -fL "${BUN_URL}" -o /build/bun/bun.zip
unzip -q /build/bun/bun.zip -d /build/bun
# unzip produces bun-linux-x64-baseline/bun
mv /build/bun/bun-linux-x64-baseline/bun /build/bun/bun
chmod +x /build/bun/bun
export PATH="/build/bun:${PATH}"
bun --version

echo "==> Downloading opencode v${VERSION}"
mkdir -p /build/src
curl -fL "${SOURCE_URL}" -o "/build/src/opencode-${VERSION}.tar.gz"
tar -xzf "/build/src/opencode-${VERSION}.tar.gz" -C /build/src
SRC="/build/src/opencode-${VERSION}"

echo "==> Patching updater.ts: always skip update checks"
UPDATER="${SRC}/packages/cli/src/services/updater.ts"
sed -i 's/if (OPENCODE_LOCAL || \["1", "true"\]\.includes(process\.env\.OPENCODE_DISABLE_AUTOUPDATE?\.toLowerCase() ?? ""))/if (true)/' "${UPDATER}"
grep -n "if (true) {" "${UPDATER}" || { echo "ERROR: updater patch did not apply" >&2; exit 1; }

echo "==> Patching out remote access (tunnel, pairing, non-loopback peers)"
# 1. The tunnel module becomes an inert stub, so nothing ever opens a public tunnel.
cat > "${SRC}/packages/cli/src/services/remote-tunnel.ts" <<'TS'
export * as RemoteTunnel from "./remote-tunnel"

import { Effect } from "effect"

const message = "Remote access is disabled in this build"

export const run = (_input: {
  readonly route: string
  readonly target: string
  readonly onURL: (url: string | undefined) => void
}) => Effect.logError(message)

export const ensure = () => Effect.fail(new Error(message))

export const hostname = (_route: string) => Effect.succeed<string | undefined>(undefined)
TS
# 2. The server's remote-access policy always denies: pairing, paired devices and
#    requests from other machines get a 403, and the tunnel is never started.
REMOTE_ACCESS="${SRC}/packages/server/src/remote-access.ts"
sed -i 's/Effect\.map((policy) => (policy?\.effect === "deny" ? `\${policy\.message}: remote access is turned off` : undefined)),/Effect.map(() => "Remote access is disabled in this build"),/' "${REMOTE_ACCESS}"
grep -n 'Remote access is disabled in this build' "${REMOTE_ACCESS}" || { echo "ERROR: remote-access patch did not apply" >&2; exit 1; }
# 3. The CLI refuses to enable remote access, even before a service is running.
SERVICE_CONFIG="${SRC}/packages/cli/src/services/service-config.ts"
sed -i 's/^  if (target === undefined) return$/  return yield* Effect.fail(new Error("Remote access is disabled in this build"))/' "${SERVICE_CONFIG}"
grep -n 'return yield\* Effect.fail(new Error("Remote access is disabled in this build"))' "${SERVICE_CONFIG}" || { echo "ERROR: service-config patch did not apply" >&2; exit 1; }

echo "==> Patching out built-in providers (only user-configured OpenAI-compatible providers remain)"
# 1. No provider plugins: Anthropic/OpenAI/Bedrock/Azure/Vertex/Copilot/GitLab/OpenRouter/opencode free tier,
#    local-host discovery (Ollama, LM Studio, vLLM, LiteLLM, ...) and the like are never registered.
PROVIDER_PLUGINS="${SRC}/packages/core/src/plugin/provider.ts"
sed -i 's/^export const ProviderPlugins: PluginInternal\.InternalPlugin\[\] = \[$/export const ProviderPlugins: PluginInternal.InternalPlugin[] = [] as PluginInternal.InternalPlugin[]\nconst _unusedProviderPlugins: PluginInternal.InternalPlugin[] = [/' "${PROVIDER_PLUGINS}"
grep -n '^export const ProviderPlugins.* = \[\] as' "${PROVIDER_PLUGINS}" || { echo "ERROR: provider plugin patch did not apply" >&2; exit 1; }
# 2. The models.dev catalog (the other source of built-in providers) is dropped. It is still fetched.
MODELS_DEV_PLUGIN="${SRC}/packages/core/src/plugin/models-dev.ts"
sed -i 's/^  const result = data$/  const result = ([] as typeof data)/' "${MODELS_DEV_PLUGIN}"
grep -n '^  const result = (\[\] as typeof data)$' "${MODELS_DEV_PLUGIN}" || { echo "ERROR: models.dev catalog patch did not apply" >&2; exit 1; }

echo "==> Installing PowerShell v${PWSH_VERSION} (drives the Rune Web build)"
mkdir -p /build/pwsh
curl -fL "${PWSH_URL}" -o /build/pwsh/pwsh.tar.gz
tar -xzf /build/pwsh/pwsh.tar.gz -C /build/pwsh
chmod +x /build/pwsh/pwsh
export PATH="/build/pwsh:${PATH}"

echo "==> Installing Rust toolchain (pinned by packages/desktop/rust-toolchain.toml)"
export RUSTUP_HOME=/build/rustup CARGO_HOME=/build/cargo
curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none
source /build/cargo/env
cd "${SRC}/packages/desktop"
rustup toolchain install
rustup target add wasm32-unknown-unknown
WASM_BINDGEN_VERSION=$(grep -A1 '^name = "wasm-bindgen"$' Cargo.lock | sed -n 's/^version = "\(.*\)"/\1/p')
echo "==> Installing wasm-bindgen-cli ${WASM_BINDGEN_VERSION}"
cargo install wasm-bindgen-cli --version "${WASM_BINDGEN_VERSION}" --locked

echo "==> Building Rune Web UI (embedded into the binary; fast profile: thin LTO, no wasm-opt)"
OPENCODE_WEB_FAST=1 CARGO_INCREMENTAL=0 pwsh scripts/web.ps1 -NoServe -Out /build/web
[[ -f /build/web/app_bg.wasm ]] || { echo "ERROR: web bundle missing" >&2; exit 1; }
export OPENCODE_WEB_DIR=/build/web
cd "${SRC}"

echo "==> Installing dependencies"
cd "${SRC}"
export PYTHON=/usr/bin/python3.8
source /opt/rh/gcc-toolset-12/enable
bun install

echo "==> Building opencode (linux-x64-baseline)"
cd "${SRC}/packages/cli"
OPENCODE_VERSION="${VERSION}" bun run build --target=opencode-linux-x64-baseline

echo "==> Checking build output"
BINARY="${SRC}/packages/cli/dist/cli-linux-x64-baseline/bin/opencode"
if [[ ! -f "${BINARY}" ]]; then
    echo "ERROR: Expected binary not found at ${BINARY}" >&2
    ls -la "${SRC}/packages/cli/dist/" || true
    exit 1
fi

echo "==> Installing into staging directory"
STAGING="/build/staging/${ARTIFACT_NAME}"
mkdir -p "${STAGING}/bin"
cp "${BINARY}" "${STAGING}/bin/opencode2"

echo "==> Packaging"
TARBALL="/build/output/${ARTIFACT_NAME}.tar.gz"
tar -czf "${TARBALL}" -C /build/staging "${ARTIFACT_NAME}"

echo "==> Generating checksums"
cd /build/output
sha256sum "${ARTIFACT_NAME}.tar.gz" > "${ARTIFACT_NAME}.tar.gz.sha256"

echo "==> Done"
cat "${ARTIFACT_NAME}.tar.gz.sha256"
