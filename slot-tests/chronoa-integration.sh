#!/bin/bash
# slot-test-mode: boot
# Exercises the installed D-Bus activation file and clients on the slot's
# private session bus. The fixture supplies replies on loopback.
set -eu

fail() { echo "RESULT chronoa-integration FAIL ($*)"; exit 1; }
# Desktop images strip pacman. Verify the installed entry points themselves.
test -x /usr/bin/shani-chronoa-engine && test -x /usr/bin/chronoa ||
    fail "engine or terminal executable missing"
profile=$(tr -d '[:space:]' < /etc/shani-profile)
if [[ "$profile" == gnome || "$profile" == plasma ]]; then
    test -x /usr/bin/shani-chronoa && test -x /usr/bin/shani-link-app ||
        fail "desktop launch commands missing"
    for desktop in /usr/share/applications/{shani-chronoa,dev.shani.Link.App}.desktop; do
        test -s "$desktop" || fail "missing launcher $desktop"
    done
    if [[ "$profile" == plasma ]]; then
        test -s /usr/share/krunner/dbusplugins/shani-chronoa.desktop || fail "KRunner integration missing"
    fi
    echo "RESULT chronoa-desktop-launchers PASS"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -m700 "$work/runtime"
export XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data" XDG_CACHE_HOME="$work/cache"
export XDG_STATE_HOME="$work/state" XDG_RUNTIME_DIR="$work/runtime"
# No remote files are used. Avoid spawning GVFS and mounting its FUSE path
# inside the temporary runtime directory.
export GIO_USE_VFS=local PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/usr/lib/shani-chronoa
# Activation inherits the bus daemon's environment, so start it after setting XDG paths.
args=()
if [[ "$profile" == niri ]]; then
    test -x /usr/bin/shani-shell-chronoa-bridge || fail "Shell bridge missing"
    args+=(/usr/bin/shani-shell-chronoa-bridge)
fi
timeout 100 dbus-run-session -- python3 "$(dirname "$0")/chronoa-integration.py" "${args[@]}" ||
    fail "offline Agent round trip failed"
