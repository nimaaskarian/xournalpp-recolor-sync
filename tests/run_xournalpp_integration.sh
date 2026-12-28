#!/usr/bin/env bash
# Integration test against a real Xournal++ binary under Xvfb.
#
# It uses a private XDG_CONFIG_HOME/XDG_STATE_HOME/XDG_DATA_HOME/HOME, so the
# user's real Xournal++ configuration is never touched. Defaults to the system
# /usr/bin/xournalpp (override with XOURNALPP_BIN). When xppui.so is built, the
# plugin applies changes live by driving Xournal++'s own Preferences dialog; no
# signal is sent. Without the bridge, changes are saved to settings.xml and
# reported as skipped for the next restart.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
XOURNALPP_BIN="${XOURNALPP_BIN:-/usr/bin/xournalpp}"
if [ -z "$XOURNALPP_BIN" ] || [ ! -x "$XOURNALPP_BIN" ]; then
    echo "SKIP: xournalpp binary not found (set XOURNALPP_BIN)" >&2
    exit 0
fi
if ! command -v xvfb-run >/dev/null 2>&1; then
    echo "SKIP: xvfb-run not found" >&2
    exit 0
fi
LUA_BIN="${LUA_BIN:-lua}"
command -v "$LUA_BIN" >/dev/null 2>&1 || LUA_BIN="$(command -v lua5.4 || command -v lua5.5 || true)"
[ -n "$LUA_BIN" ] || { echo "no Lua interpreter found" >&2; exit 1; }

# Build the optional GTK3 bridge if the toolchain is available.
UI_BRIDGE=0
if make -s -C "$ROOT" ui-bridge >/dev/null 2>&1; then
    UI_BRIDGE=1
fi

TMP="$(mktemp -d)"
XPID=""
cleanup() {
    if [ -n "$XPID" ] && kill -0 "$XPID" 2>/dev/null; then
        kill -KILL "$XPID" 2>/dev/null || true
    fi
    local lock_pid=""
    if [ -f "$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.lock/pid" ]; then
        lock_pid="$(cat "$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.lock/pid" 2>/dev/null || true)"
    fi
    if [ -n "$lock_pid" ]; then
        kill "$lock_pid" 2>/dev/null || true
    fi
    if [ -n "${XVFB_RUN_PID:-}" ]; then
        kill "$XVFB_RUN_PID" 2>/dev/null || true
    fi
    if [ -n "${KEEP_TMP:-}" ]; then
        echo "kept $TMP" >&2
    else
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

PASSED=0
FAILED=0
SKIPPED=0
ok()   { PASSED=$((PASSED + 1)); printf 'ok   - %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAIL - %s\n' "$1" >&2; }
skip() { SKIPPED=$((SKIPPED + 1)); printf 'skip - %s\n' "$1"; }
check() { local description="$1"; shift; if "$@"; then ok "$description"; else fail "$description"; fi; }

wait_for_text() {
    local file="$1" needle="$2" timeout="${3:-8}" i
    for ((i = 0; i < timeout * 20; i++)); do
        if [ -f "$file" ] && grep -qF -- "$needle" "$file" 2>/dev/null; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

wait_registered_pid_exit() { # wait_registered_pid_exit <pid> [timeout]
    local pid="$1" timeout="${2:-8}" i state
    for ((i = 0; i < timeout * 20; i++)); do
        if [ ! -r "/proc/$pid/stat" ]; then return 0; fi
        state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
        [ "$state" = "Z" ] && return 0
        sleep 0.05
    done
    return 1
}

write_config_atomic() {
    local path="$1" content="$2"
    printf '%s\n' "$content" > "$path.tmp.$$"
    mv -f "$path.tmp.$$" "$path"
}

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_STATE_HOME="$TMP/state"
export XDG_DATA_HOME="$TMP/data"
mkdir -p "$HOME" "$XDG_CONFIG_HOME/xournalpp/plugins" "$XDG_STATE_HOME" "$XDG_DATA_HOME"
# Expose the bridge's hidden-toolbar preservation diagnostics in the XPP log.
export XOURNALPP_RECOLOR_SYNC_UI_DEBUG=1

PLUGIN_DIR="$XDG_CONFIG_HOME/xournalpp/plugins/xournalpp-recolor-sync"
ln -s "$ROOT" "$PLUGIN_DIR"

SETTINGS_DIR="$XDG_CONFIG_HOME/xournalpp"
CONFIG_DIR="$SETTINGS_DIR/plugin-settings/xournalpp-recolor-sync"
STATE_DIR="$XDG_STATE_HOME/xournalpp/plugin-state/xournalpp-recolor-sync"
CONFIG="$CONFIG_DIR/recolor.json"
SETTINGS="$SETTINGS_DIR/settings.xml"
LOG="$STATE_DIR/watcher.log"
XPP_LOG="$TMP/xournalpp.log"
mkdir -p "$CONFIG_DIR"

# Regression setup: toolbars are explicitly hidden before the plugin starts.
cat > "$SETTINGS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <property name="showToolbar" value="false"/>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="false"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
</settings>
EOF

write_config_atomic "$CONFIG" '{"enabled": true, "sidebar": true, "dark": "#FF102030", "light": [240, 230, 220]}'

# Force GTK onto the Xvfb display even when the developer session is Wayland.
unset WAYLAND_DISPLAY
export GDK_BACKEND=x11
xvfb-run -a "$XOURNALPP_BIN" > "$XPP_LOG" 2>&1 &
XVFB_RUN_PID=$!

# ---------------------------------------------------------------------------
# 1. The plugin loads, registers its UI and starts the detached watcher.
# ---------------------------------------------------------------------------
if wait_for_text "$XPP_LOG" 'Recolor Sync: watcher launched' 15; then
    ok "Xournal++ loaded the plugin and launched the watcher"
else
    fail "Xournal++ loaded the plugin and launched the watcher"
fi
check "Xournal++ reports the plugin UI as initialized" grep -qF 'Plugin "xournalpp-recolor-sync" UI initialized' "$XPP_LOG"
if [ "$UI_BRIDGE" -eq 1 ]; then
    if wait_for_text "$XPP_LOG" 'Recolor Sync: UI bridge loaded' 6; then
        ok "Xournal++ loaded the optional in-process UI bridge"
    else
        fail "Xournal++ loaded the optional in-process UI bridge"
    fi
else
    if wait_for_text "$XPP_LOG" 'Recolor Sync: UI bridge not active' 6; then
        ok "Xournal++ reports that the optional UI bridge is not active"
    else
        fail "Xournal++ reports that the optional UI bridge is not active"
    fi
fi

if wait_for_text "$LOG" 'watcher started' 8; then ok "watcher log was created in the plugin state folder"; else fail "watcher log was created in the plugin state folder"; fi
XPID="$(sed -n 's/^.*watcher started (pid [0-9]*): .*xournalpp_pid=\([0-9]*\).*$/\1/p' "$LOG" | head -n 1)"
if [ -n "$XPID" ] && [ "$(cat "/proc/$XPID/comm" 2>/dev/null || true)" = "xournalpp" ]; then
    ok "watcher was given the real Xournal++ pid ($XPID)"
else
    fail "watcher was given the real Xournal++ pid"
    XPID=""
fi
check "watcher uses the default config path" grep -qF "config=$CONFIG" "$LOG"
check "watcher uses the default settings path" grep -qF "settings=$SETTINGS" "$LOG"

# ---------------------------------------------------------------------------
# 2. Initial JSON is applied, preferably live through the Preferences dialog.
# ---------------------------------------------------------------------------
if wait_for_text "$SETTINGS" '<property name="recolor.light" value="4293977820"/>' 8; then
    ok "initial JSON applied to the real settings.xml"
else
    fail "initial JSON applied to the real settings.xml"
fi
check "enabled=true written" grep -qF '<property name="recolor.enabled" value="true"/>' "$SETTINGS"
check "sidebar=true written" grep -qF '<property name="recolor.sidebar" value="true"/>' "$SETTINGS"
check "dark=#FF102030 written" grep -qF '<property name="recolor.dark" value="4279246896"/>' "$SETTINGS"
RELOAD_RESULT=""
for ((i = 0; i < 150; i++)); do
    if grep -qF "applied live through the Xournal++ Preferences dialog" "$LOG" 2>/dev/null; then
        RELOAD_RESULT="ui"
        break
    fi
    if grep -qF "live reload skipped: the Xournal++ UI bridge is not active" "$LOG" 2>/dev/null; then
        RELOAD_RESULT="skipped"
        break
    fi
    sleep 0.05
done
LIVE_RELOAD=0
if [ "$RELOAD_RESULT" = "ui" ]; then
    if [ "$UI_BRIDGE" -eq 1 ]; then
        ok "initial JSON applied live through the Preferences dialog"
        LIVE_RELOAD=1
        check "UI bridge ready marker names this Xournal++ pid" grep -qF "pid=$XPID" "$STATE_DIR/ui-bridge.ready"
    else
        fail "Preferences live reload was used even though xppui.so was not built"
    fi
elif [ "$RELOAD_RESULT" = "skipped" ]; then
    if [ "$UI_BRIDGE" -eq 1 ]; then
        fail "stock Xournal++ applied live through the loaded UI bridge"
    else
        ok "without the bridge the watcher saved settings and reported live reload skipped"
    fi
else
    fail "watcher reported either a Preferences live reload or a skipped live reload"
fi
sleep 0.4
if [ -n "$XPID" ] && kill -0 "$XPID" 2>/dev/null; then
    ok "Xournal++ is still alive after applying the initial settings"
else
    fail "Xournal++ is still alive after applying the initial settings"
fi
if command -v xmllint >/dev/null 2>&1; then
    check "real settings.xml is still well-formed" xmllint --noout "$SETTINGS"
fi

# The upstream Preferences callback reloads toolbars and unconditionally shows
# non-empty ones. With showToolbar=false the bridge must keep them hidden.
if [ "$RELOAD_RESULT" = "ui" ]; then
    if grep -qE '\[xppui\] hidden toolbars before Ok: [1-9][0-9]*' "$XPP_LOG"; then
        ok "Preferences reload saw the hidden toolbars (showToolbar=false)"
    else
        fail "Preferences reload saw the hidden toolbars (showToolbar=false)"
    fi
    if grep -qE '\[xppui\] restored [1-9][0-9]* hidden toolbar\(s\); still visible among them: 0' "$XPP_LOG"; then
        ok "Preferences reload restored hidden toolbars after recolor"
    else
        fail "Preferences reload restored hidden toolbars after recolor"
    fi
else
    skip "toolbar visibility check (needs the UI bridge)"
fi

sleep 0.2
if ps -eo args | grep '[i]notifywait' | grep -qF -- " -- $CONFIG_DIR"; then
    ok "inotifywait is watching the plugin config directory"
else
    fail "inotifywait is watching the plugin config directory"
fi

# ---------------------------------------------------------------------------
# 3. Editing the JSON while Xournal++ runs updates the file and reloads again.
# ---------------------------------------------------------------------------
if [ "$LIVE_RELOAD" -eq 1 ]; then
    write_config_atomic "$CONFIG" '{"enabled": false, "sidebar": false, "dark": "#80112233", "light": "0xFFAABBCC"}'
    if wait_for_text "$SETTINGS" '<property name="recolor.light" value="4289379276"/>' 10; then
        ok "edited JSON applied while Xournal++ is running"
    else
        fail "edited JSON applied while Xournal++ is running"
    fi
    check "enabled=false after edit" grep -qF '<property name="recolor.enabled" value="false"/>' "$SETTINGS"
    check "sidebar=false after edit" grep -qF '<property name="recolor.sidebar" value="false"/>' "$SETTINGS"
    check "dark=#80112233 after edit (including alpha 0x80)" grep -qF '<property name="recolor.dark" value="2148606515"/>' "$SETTINGS"
    for ((i = 0; i < 120; i++)); do
        [ "$(grep -cF "applied live through the Xournal++ Preferences dialog" "$LOG" 2>/dev/null || true)" -ge 2 ] && break
        sleep 0.05
    done
    if [ "$(grep -cF "applied live through the Xournal++ Preferences dialog" "$LOG" 2>/dev/null || true)" -ge 2 ]; then
        ok "both applies reloaded live through the Preferences dialog"
    else
        fail "both applies reloaded live through the Preferences dialog"
    fi
    sleep 0.3
    check "Xournal++ is still alive after the second live Preferences reload" test -n "$XPID" -a -d "/proc/$XPID"
    if [ "$(grep -cE '\[xppui\] hidden toolbars before Ok: [1-9][0-9]*' "$XPP_LOG" 2>/dev/null || true)" -ge 2 ] &&
       [ "$(grep -cF 'still visible among them: 0' "$XPP_LOG" 2>/dev/null || true)" -ge 2 ]; then
        ok "hidden toolbars stayed hidden after the second recolor"
    else
        fail "hidden toolbars stayed hidden after the second recolor"
    fi
else
    skip "edited JSON applied live while Xournal++ is running (needs the UI bridge)"
fi

# ---------------------------------------------------------------------------
# 4. Quitting Xournal++ makes the watcher exit and release its lock.
# ---------------------------------------------------------------------------
if [ -n "$XPID" ]; then
    kill -TERM "$XPID" 2>/dev/null || true
    if wait_registered_pid_exit "$XPID" 8; then ok "Xournal++ exits on SIGTERM"; else fail "Xournal++ exits on SIGTERM"; fi
fi
if wait_for_text "$LOG" 'is no longer running; watcher exiting' 6; then
    ok "watcher notices that Xournal++ exited"
else
    fail "watcher notices that Xournal++ exited"
fi
if wait_for_text "$LOG" 'watcher stopped' 6; then ok "watcher logs its shutdown"; else fail "watcher logs its shutdown"; fi
for ((i = 0; i < 60; i++)); do
    [ ! -d "$STATE_DIR/watcher.lock" ] && break
    sleep 0.05
done
check "watcher released its lock after Xournal++ exited" test ! -d "$STATE_DIR/watcher.lock"
check "no stray watcher.lock" test ! -e "$STATE_DIR/watcher.lock/pid"

printf '\n%d passed, %d failed, %d skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
[ "$FAILED" -eq 0 ]
