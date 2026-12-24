#!/usr/bin/env bash
set -euo pipefail

if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
    export BANNER_HOST_DISPLAY="$DISPLAY" BANNER_HOST_AUTH="$XAUTHORITY"
    export XDG_CURRENT_DESKTOP=KDE KDE_SESSION_VERSION=5
    unset GDK_BACKEND
    trap 'grep -E "^(Phase |Window |Native transitions|Panel comparison|  File |[a-zA-Z]+Error:)" "$RUNNER_TEMP/kwin.log" || true' EXIT
    timeout 180 kwin_wayland --x11-display "$DISPLAY" --width 1920 --height 1080 \
        --xwayland --exit-with-session "$PWD/.github/scripts/banner-runner/plasma.sh" \
        > "$RUNNER_TEMP/kwin.log" 2>&1 || {
        grep -E 'Unknown option|could not start|Could not start|Failed to start|cannot connect' "$RUNNER_TEMP/kwin.log" | head -n 10 || true
        exit 1
    }
    test -f evidence/completed
    rm evidence/completed
    exit
fi

test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
test "$DISPLAY" != "$BANNER_HOST_DISPLAY"
test "$(loginctl show-session "$XDG_SESSION_ID" -p Type --value)" = wayland
xdpyinfo >/dev/null
export QT_QPA_PLATFORM=wayland
plasmashell > "$RUNNER_TEMP/plasma.log" 2>&1 &
sleep 9
pgrep -x plasmashell >/dev/null
pgrep -x Xwayland >/dev/null
mkdir -p evidence
DISPLAY="$BANNER_HOST_DISPLAY" XAUTHORITY="$BANNER_HOST_AUTH" "$BANNER_PYTHON" - <<'PY'
import json
from PIL import ImageGrab
img = ImageGrab.grab()
img.crop((0, img.height - 56, img.width, img.height)).save("evidence/desktop.png")
with open("evidence/session.json", "w") as stream:
    json.dump(dict(session="wayland", compositor="kwin_wayland", shell="plasmashell", xserver="Xwayland"), stream)
PY
if [[ -z "${XAUTHORITY:-}" ]]; then
    export XAUTHORITY="$BANNER_HOST_AUTH"
elif [[ "$XAUTHORITY" != "$BANNER_HOST_AUTH" ]]; then
    xauth -f "$BANNER_HOST_AUTH" nlist "$BANNER_HOST_DISPLAY" | xauth nmerge -
fi
xdpyinfo >/dev/null
if [ "$TASKBAR" = xwayland-remote ]; then
    # Select X11 capture on the virtual desktop. GTK chooses its own backend.
    export RUSTDESK_FORCED_DISPLAY_SERVER=x11
fi
"$BANNER_PYTHON" .github/scripts/banner-runner/check.py --app app/usr/share/rustdesk/rustdesk --output evidence
touch evidence/completed
