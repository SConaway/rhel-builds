#!/usr/bin/env bash
# Smoke test for the rio package. Runs inside the container; receives artifact root as $1.
# Opens a real window on a virtual X server (no GPU) and checks:
#   - CPU rendering (renderer.use-cpu) with no Vulkan installed at all
#   - OSC 52 clipboard copy and paste
# The default Vulkan renderer is not tested: Mesa's software driver does not
# initialize in these containers.
set -euo pipefail

RIO="${1}/bin/rio"

# Runtime libs (most are dlopen'd, so ldd does not list them) plus test tools.
dnf install -y -q epel-release
dnf install -y -q \
    fontconfig freetype \
    libX11 libX11-xcb libxcb libXcursor libXi libXrandr libxkbcommon libxkbcommon-x11 \
    xorg-x11-server-Xvfb ImageMagick xclip openbox

echo "--- rio --version ---"
"${RIO}" --version

export DISPLAY=:99
export XDG_RUNTIME_DIR=/tmp/xdg
mkdir -m 700 -p "${XDG_RUNTIME_DIR}"
Xvfb "${DISPLAY}" -screen 0 1280x800x24 >/tmp/xvfb.log 2>&1 &
sleep 2
# Rio ignores OSC 52 from unfocused windows, so something has to assign focus.
openbox >/tmp/openbox.log 2>&1 &
sleep 1

# Fill the screen with pure magenta. Only the cursor uses it by default, which is
# far below the 10% coverage required here.
cat > /tmp/paint.sh <<'PAINT'
printf '\033[48;2;255;0;255m\033[2J\033[H'
sleep 60
PAINT

echo "--- render: CPU ---"
export RIO_CONFIG_HOME=/tmp/config
mkdir -p "${RIO_CONFIG_HOME}"
printf '[renderer]\nuse-cpu = true\n' > "${RIO_CONFIG_HOME}/config.toml"

check_render() {
    local percent=0

    "${RIO}" -e sh /tmp/paint.sh >/tmp/rio-render.log 2>&1 &
    local pid=$!

    for _ in $(seq 30); do
        sleep 1
        kill -0 "${pid}" 2>/dev/null || break
        percent=$(import -window root -depth 8 txt:- \
            | awk '/#FF00FF/ { hit++ } NR > 1 { total++ } END { printf "%d", 100 * hit / total }')
        [[ "${percent}" -ge 10 ]] && break
    done

    if ! kill -0 "${pid}" 2>/dev/null || [[ "${percent}" -lt 10 ]]; then
        echo "ERROR: no rendered output (${percent}% magenta)" >&2
        cat /tmp/rio-render.log >&2
        exit 1
    fi
    echo "magenta covers ${percent}% of the screen"
    kill "${pid}"
    wait "${pid}" || true
}

# OSC 52, run inside the terminal. Copy: write to both selections. Paste: once
# the test has changed them from outside, query each and save Rio's reply.
cat > /tmp/osc52.sh <<'OSC'
stty raw -echo
sleep 3 # let the window manager focus the new window
printf '\033]52;c;%s\007' "$(printf 'copied-to-clipboard' | base64)"
printf '\033]52;p;%s\007' "$(printf 'copied-to-primary' | base64)"
while [ ! -e /tmp/do-paste ]; do sleep 0.2; done
for sel in c p; do
    printf '\033]52;%s;?\007' "${sel}"
    reply=""
    IFS= read -r -t 10 -d $'\a' reply
    printf '%s' "${reply#*;*;}" | base64 -d > "/tmp/pasted-${sel}"
done
touch /tmp/paste-done
sleep 60
OSC

expect() {
    if [[ "$2" != "$3" ]]; then
        echo "ERROR: $1: expected '$3', got '$2'" >&2
        cat /tmp/rio-osc52.log >&2
        exit 1
    fi
    echo "$1: ok"
}

check_osc52() {
    echo "--- OSC 52 ---"
    "${RIO}" -e bash /tmp/osc52.sh >/tmp/rio-osc52.log 2>&1 &
    local pid=$! got=""

    for _ in $(seq 30); do
        sleep 1
        got=$(timeout 2 xclip -o -selection primary 2>/dev/null) || true
        [[ "${got}" == copied-to-primary ]] && break
    done
    expect "copy to primary" "${got}" copied-to-primary
    expect "copy to clipboard" "$(timeout 5 xclip -o -selection clipboard)" copied-to-clipboard

    # Multi-line and non-ASCII, owned by another X client.
    local clip=$'from outside\nsecond line \u00e9\u2713' prim='outside primary'
    printf '%s' "${clip}" | xclip -i -selection clipboard >/dev/null 2>&1
    printf '%s' "${prim}" | xclip -i -selection primary >/dev/null 2>&1
    touch /tmp/do-paste
    for _ in $(seq 30); do
        [[ -e /tmp/paste-done ]] && break
        sleep 1
    done
    expect "paste from clipboard" "$(cat /tmp/pasted-c 2>/dev/null)" "${clip}"
    expect "paste from primary" "$(cat /tmp/pasted-p 2>/dev/null)" "${prim}"
    kill "${pid}"
    wait "${pid}" || true
}

if ldconfig -p | grep -q libvulkan; then
    echo "ERROR: Vulkan is installed; this is meant to test a machine without it" >&2
    exit 1
fi
check_render
check_osc52
