#!/usr/bin/env bash
# Run with a Hokum binary, e.g. scripts/test-cards-output-loss.sh target/release/hokum.
# Needs Sway, grim, notify-send, gdbus and a Vulkan driver (Mesa lavapipe works).
set -euo pipefail
binary=$(realpath "${1:-target/release/hokum}")
test -x "$binary"
home=$(mktemp -d)
trap 'rm -rf -- "$home"' EXIT
mkdir -m 700 "$home/runtime"
mkdir -p "$home/.config/hokum" "$home/.local/state/hokum"
touch "$home/.local/state/hokum/welcomed"
cat > "$home/.config/hokum/config.kdl" <<'KDL'
theme "soft"
behaviour { check-for-updates #false; }
modules { sound #false; bluetooth #false; brightness #false; }
KDL
printf 'xwayland disable\nseat seat0 fallback true\n' > "$home/sway.conf"
cat > "$home/bus.conf" <<'XML'
<busconfig>
  <type>session</type><listen>unix:runtime=yes</listen>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>
XML

# A private home, Wayland display and bus: never change the caller's outputs or daemon.
env -i HOME="$home" PATH="$PATH" XDG_RUNTIME_DIR="$home/runtime" XDG_SESSION_TYPE=wayland \
    DBUS_SYSTEM_BUS_ADDRESS="unix:path=$home/no-system-bus" \
    WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=2 WLR_RENDERER=pixman \
    HOKUM_SOUND_BACKEND=mock HOKUM_BLUETOOTH_BACKEND=mock \
    ${VK_DRIVER_FILES:+VK_DRIVER_FILES="$VK_DRIVER_FILES"} \
    dbus-run-session --config-file="$home/bus.conf" -- bash -seu -o pipefail -- "$binary" <<'SESSION'
sway -c "$HOME/sway.conf" > "$HOME/sway.log" 2>&1 &
sway_pid=$!
hokum_pid=
trap 'if [[ -n $hokum_pid ]]; then kill "$hokum_pid" || :; fi; kill "$sway_pid" || :; wait' EXIT

wait_for() {
    local until=$((SECONDS + 12))
    until "$@"; do
        if (( SECONDS >= until )); then
            echo "Timed out: $*" >&2
            return 1
        fi
        sleep .05
    done
}
export SWAYSOCK WAYLAND_DISPLAY
find_sockets() {
    SWAYSOCK=$(find "$XDG_RUNTIME_DIR" -name 'sway-ipc.*.sock' -type s -print -quit)
    WAYLAND_DISPLAY=$(find "$XDG_RUNTIME_DIR" -name 'wayland-*' -type s -printf '%f' -quit)
    [[ -n $SWAYSOCK && -n $WAYLAND_DISPLAY ]]
}
wait_for find_sockets
pixels() { grim -o "$1" -t ppm - | sha256sum; }
declare -A empty
for output in HEADLESS-1 HEADLESS-2; do empty[$output]=$(pixels "$output"); done
has_card() {
    local frame
    frame=$(pixels "$1") && [[ $frame != "${empty[$1]}" ]]
}
name=org.freedesktop.Notifications
"$1" service > "$HOME/hokum.log" 2>&1 &
hokum_pid=$!
gdbus wait --session --timeout 12 "$name"
id=$(notify-send -p -t 0 'Persistent card')
locate_card() {
    for host in HEADLESS-1 HEADLESS-2; do has_card "$host" && return 0; done
    return 1
}
wait_for locate_card
other=HEADLESS-1
if [[ $host == "$other" ]]; then other=HEADLESS-2; fi
swaymsg output "$host" disable > /dev/null
wait_for has_card "$other"  # No reconnect or second Notify to wake the stack.

swaymsg output "$other" disable > /dev/null
swaymsg output "$host" enable > /dev/null
wait_for has_card "$host"
gdbus call --session --dest "$name" --object-path /org/freedesktop/Notifications \
    --method "$name.CloseNotification" "$id" > /dev/null
is_empty() { [[ $(pixels "$1") == "${empty[$1]}" ]]; }
wait_for is_empty "$host"
notify-send -t 1500 'Next card'
wait_for has_card "$host"
wait_for is_empty "$host"
kill -0 "$hokum_pid"
echo "Recovered the original card and displayed the next one in the same process."
SESSION
