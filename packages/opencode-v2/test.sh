#!/usr/bin/env bash
set -euo pipefail

ARTIFACT_ROOT="${1:?Usage: $0 <artifact-root>}"

BINARY="${ARTIFACT_ROOT}/bin/opencode2"

if [[ ! -f "${BINARY}" ]]; then
    echo "ERROR: binary not found at ${BINARY}" >&2
    exit 1
fi

echo "==> opencode2 --version"
"${BINARY}" --version

# v2's `models` lists only configured providers, so it is empty on a fresh
# install. Exercise the CLI without needing credentials instead.
echo "==> opencode2 debug paths"
PATHS=$("${BINARY}" debug paths)
echo "${PATHS}"
if [[ -z "${PATHS}" ]]; then
    echo "ERROR: 'opencode2 debug paths' returned no output" >&2
    exit 1
fi

# The Rune Web UI is embedded in the binary at build time; make sure `serve`
# actually serves it (shell, entry script, and wasm), unauthenticated.
echo "==> opencode2 serve (embedded web UI)"
LOG=$(mktemp)
# The test harness uses --network=host, so let the OS pick a free port (port 0)
# and read the real one back from the server's log instead of guessing.
"${BINARY}" serve --hostname 127.0.0.1 --port 0 >"${LOG}" 2>&1 &
SERVER_PID=$!
trap 'kill "${SERVER_PID}" 2>/dev/null || true' EXIT
BASE=""
for _ in $(seq 60); do
    BASE=$(sed -n 's/^server listening on \(http:\/\/[^ ]*\)$/\1/p' "${LOG}" | head -1)
    [[ -n "${BASE}" ]] && break
    sleep 0.5
done
if [[ -z "${BASE}" ]] || ! curl -sf "${BASE}/" -o /tmp/opencode-index.html; then
    echo "ERROR: server did not come up" >&2
    cat "${LOG}" >&2
    exit 1
fi
grep -q "<html" /tmp/opencode-index.html || { echo "ERROR: / did not return the web UI shell" >&2; exit 1; }
# Real assets are far larger than the ~15 KB HTML shell, which also rules out
# an SPA fallback page being returned for a missing file.
for ASSET in app.js:100000 app_bg.wasm:1000000; do
    NAME=${ASSET%%:*}; MIN=${ASSET##*:}
    RESULT=$(curl -s -o /dev/null -w '%{http_code} %{size_download}' "${BASE}/${NAME}")
    echo "${NAME}: ${RESULT}"
    [[ "${RESULT}" == "200 "* && "${RESULT#* }" -ge "${MIN}" ]] || { echo "ERROR: ${NAME} not served correctly" >&2; exit 1; }
done

# Locked-down build: remote access (tunnel, pairing) is patched out.
echo "==> opencode2 service set remote true (must be refused)"
if OUT=$(HOME=$(mktemp -d) "${BINARY}" service set remote true 2>&1); then
    echo "ERROR: remote access could be enabled" >&2; echo "${OUT}" >&2; exit 1
fi
echo "${OUT}" | grep -q "Remote access is disabled in this build" || { echo "ERROR: unexpected refusal: ${OUT}" >&2; exit 1; }
echo "${OUT}"
