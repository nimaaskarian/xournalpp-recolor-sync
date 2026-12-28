#!/usr/bin/env bash
# End-to-end tests for the standalone watcher/CLI using a fake xournalpp process.
# Does not touch the real Xournal++ configuration.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LUA_BIN="${LUA_BIN:-}"
if [ -z "$LUA_BIN" ]; then
    for candidate in lua5.4 lua lua5.5 lua5.3 luajit; do
        if command -v "$candidate" >/dev/null 2>&1; then
            LUA_BIN="$candidate"
            break
        fi
    done
fi
[ -n "$LUA_BIN" ] || { echo "no Lua interpreter found" >&2; exit 1; }

TMP="$(mktemp -d)"
FAKE_PID=""
WATCHER_PID=""

cleanup() {
    if [ -n "$WATCHER_PID" ]; then kill "$WATCHER_PID" 2>/dev/null || true; fi
    if [ -n "$FAKE_PID" ]; then kill "$FAKE_PID" 2>/dev/null || true; fi
    if [ -n "${WATCHER_PID2:-}" ]; then kill "$WATCHER_PID2" 2>/dev/null || true; fi
    if [ -n "${FAKE_PID2:-}" ]; then kill "$FAKE_PID2" 2>/dev/null || true; fi
    if [ -n "${KEEP_TMP:-}" ]; then
        echo "kept $TMP" >&2
    else
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

PASSED=0
FAILED=0
ok()   { PASSED=$((PASSED + 1)); printf 'ok   - %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAIL - %s\n' "$1" >&2; }
check() { # check <description> <command...>
    local description="$1"; shift
    if "$@"; then ok "$description"; else fail "$description"; fi
}

# Wait until a file contains a literal string. Returns non-zero on timeout.
wait_for_text() {
    local file="$1" needle="$2" timeout="${3:-6}" i
    for ((i = 0; i < timeout * 20; i++)); do
        if [ -f "$file" ] && grep -qF -- "$needle" "$file" 2>/dev/null; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

wait_for_process_exit() {
    local pid="$1" timeout="${2:-6}" i state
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

start_fake_xournalpp() {
    "$TMP/xournalpp" &
    FAKE_PID=$!
    local i
    for ((i = 0; i < 100; i++)); do
        if [ -r "/proc/$FAKE_PID/comm" ] && [ "$(cat "/proc/$FAKE_PID/comm")" = "xournalpp" ]; then
            return 0
        fi
        sleep 0.02
    done
    echo "fake xournalpp did not start with the right comm" >&2
    return 1
}

# ---------------------------------------------------------------------------
# Build the fake Xournal++ binary (must be named xournalpp for /proc/comm).
# ---------------------------------------------------------------------------
if ! cc -O2 -Wall -Wextra -o "$TMP/xournalpp" "$ROOT/tests/fake_xournalpp.c"; then
    echo "failed to compile tests/fake_xournalpp.c" >&2
    exit 1
fi

SETTINGS_DIR="$TMP/config/xournalpp"
CONFIG_DIR="$SETTINGS_DIR/plugin-settings/xournalpp-recolor-sync"
STATE_DIR="$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync"
CONFIG="$CONFIG_DIR/recolor.json"
SETTINGS="$SETTINGS_DIR/settings.xml"
LOG="$TMP/watcher.log"
mkdir -p "$CONFIG_DIR" "$STATE_DIR"

cat > "$SETTINGS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="false"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
  <property name="theme" value="dark"/>
</settings>
EOF

write_config_atomic "$CONFIG" '{"enabled": true, "sidebar": false, "dark": "#FF202020", "light": [245, 245, 245]}'

start_fake_xournalpp

"$LUA_BIN" "$ROOT/main.lua" --watch \
    --config "$CONFIG" --settings "$SETTINGS" --state-dir "$STATE_DIR" \
    --pid "$FAKE_PID" --startup-delay 0.1 --inotify-timeout 1 > "$LOG" 2>&1 &
WATCHER_PID=$!

# ---------------------------------------------------------------------------
# 1. Initial apply: JSON -> settings.xml (no UI bridge loaded)
# ---------------------------------------------------------------------------
if wait_for_text "$SETTINGS" '<property name="recolor.light" value="4294309365"/>'; then
    ok "initial config is applied to settings.xml"
else
    fail "initial config is applied to settings.xml"
fi
check "enabled became true" grep -qF '<property name="recolor.enabled" value="true"/>' "$SETTINGS"
check "dark became 0xFF202020" grep -qF '<property name="recolor.dark" value="4280295456"/>' "$SETTINGS"
check "unrelated properties are preserved" grep -qF '<property name="theme" value="dark"/>' "$SETTINGS"
if command -v xmllint >/dev/null 2>&1; then
    check "settings.xml is still well-formed XML" xmllint --noout "$SETTINGS"
fi
check "log reports applied updates" grep -qF 'applied enabled=true, sidebar=false, dark=#FF202020, light=#FFF5F5F5' "$LOG"
check "log reports skipped live reload without the UI bridge" grep -qF 'live reload skipped: the Xournal++ UI bridge is not active' "$LOG"
check "watcher lock exists while running" test -d "$STATE_DIR/watcher.lock"
check "lock pid is the watcher pid" grep -qx "$WATCHER_PID" "$STATE_DIR/watcher.lock/pid"
check "log says watcher started" grep -qF 'watcher started' "$LOG"
# Make sure inotifywait really runs (a fractional -t timeout used to be rejected
# by inotifywait, silently turning the watcher into a busy respawn loop).
sleep 0.2
INOTIFY_ARGS="$(ps -eo args | grep '[i]notifywait' | grep -F -- "$CONFIG_DIR" | head -n 1 || true)"
if [ -n "$INOTIFY_ARGS" ]; then ok "an inotifywait process is watching the config directory"; else fail "an inotifywait process is watching the config directory"; fi
if grep -qF -- ' -t 1 ' <<<"$INOTIFY_ARGS"; then ok "inotifywait gets an integer -t timeout"; else fail "inotifywait gets an integer -t timeout ($INOTIFY_ARGS)"; fi
if grep -qF 'with inotifywait (idle timeout 1s)' "$LOG"; then ok "log reports inotify mode"; else fail "log reports inotify mode"; fi

# ---------------------------------------------------------------------------
# 2. A second watcher on the same state directory refuses to start
# ---------------------------------------------------------------------------
set +e
SECOND_OUT="$("$LUA_BIN" "$ROOT/main.lua" --watch --config "$CONFIG" --settings "$SETTINGS" \
    --state-dir "$STATE_DIR" --pid "$FAKE_PID" --no-inotify --startup-delay 0 2>&1)"
SECOND_RC=$?
set -e
check "second watcher exits with code 1" test "$SECOND_RC" -eq 1
check "second watcher reports the existing one" grep -qF 'another recolor-sync watcher is already running' <<<"$SECOND_OUT"

# ---------------------------------------------------------------------------
# 3. Atomic replace with nested "recolor" object and mixed color formats
# ---------------------------------------------------------------------------
write_config_atomic "$CONFIG" '{
  "recolor": {"enabled": false, "sidebar": true, "dark": "#112233"},
  "light": "0x80112233"
}'
if wait_for_text "$SETTINGS" '<property name="recolor.light" value="2148606515"/>'; then
    ok "replacement config is applied via inotify"
else
    fail "replacement config is applied via inotify"
fi
check "enabled became false" grep -qF '<property name="recolor.enabled" value="false"/>' "$SETTINGS"
check "sidebar became true" grep -qF '<property name="recolor.sidebar" value="true"/>' "$SETTINGS"
check "dark became 0xFF112233" grep -qF '<property name="recolor.dark" value="4279312947"/>' "$SETTINGS"
check "log reports second applied update" grep -qF 'applied enabled=false, sidebar=true, dark=#FF112233, light=#80112233' "$LOG"

# ---------------------------------------------------------------------------
# 4. Rewriting JSON with the same values does not rewrite settings or log an apply
# ---------------------------------------------------------------------------
sleep 0.3
write_config_atomic "$CONFIG" '{"enabled":false,"sidebar":true,"dark":"#112233","light":2148606515}'
if wait_for_text "$LOG" 'settings already match; nothing to write' 3; then
    ok "no-op change is detected"
else
    fail "no-op change is detected"
fi
sleep 0.4
check "no-op change did not log another apply" test "$(grep -cF 'applied enabled=' "$LOG")" -eq 2

# ---------------------------------------------------------------------------
# 5. Invalid JSON is reported, settings stay intact, watcher keeps running
# ---------------------------------------------------------------------------
write_config_atomic "$CONFIG" '{ "enabled": true, '
if wait_for_text "$LOG" 'ERROR: invalid config' 3; then
    ok "invalid JSON is logged as an error"
else
    fail "invalid JSON is logged as an error"
fi
sleep 0.3
check "invalid JSON left enabled=false" grep -qF '<property name="recolor.enabled" value="false"/>' "$SETTINGS"
check "invalid JSON did not log another apply" test "$(grep -cF 'applied enabled=' "$LOG")" -eq 2
check "watcher is still running after invalid JSON" kill -0 "$WATCHER_PID"

write_config_atomic "$CONFIG" '{"enabled": true, "light": "#abc"}'
if wait_for_text "$SETTINGS" '<property name="recolor.light" value="4289379276"/>'; then
    ok "watcher recovers after invalid JSON"
else
    fail "watcher recovers after invalid JSON"
fi
check "recovered config set enabled=true" grep -qF '<property name="recolor.enabled" value="true"/>' "$SETTINGS"

# ---------------------------------------------------------------------------
# 6. Missing config: wait, then apply when it appears
# ---------------------------------------------------------------------------
rm -f "$CONFIG"
if wait_for_text "$LOG" "waiting for config file $CONFIG" 3; then
    ok "missing config is noticed"
else
    fail "missing config is noticed"
fi
write_config_atomic "$CONFIG" '{"sidebar": false}'
if wait_for_text "$SETTINGS" '<property name="recolor.sidebar" value="false"/>'; then
    ok "config recreated after deletion is applied"
else
    fail "config recreated after deletion is applied"
fi
sleep 0.3
check "recreated config preserved dark" grep -qF '<property name="recolor.dark" value="4279312947"/>' "$SETTINGS"
check "recreated config preserved light" grep -qF '<property name="recolor.light" value="4289379276"/>' "$SETTINGS"

# ---------------------------------------------------------------------------
# 7. Watcher exits and releases its lock when the Xournal++ process dies
# ---------------------------------------------------------------------------
kill "$FAKE_PID"
wait "$FAKE_PID" 2>/dev/null || true
FAKE_PID=""
for i in $(seq 1 120); do
    if [ ! -d "$STATE_DIR/watcher.lock" ] && ! kill -0 "$WATCHER_PID" 2>/dev/null; then
        break
    fi
    sleep 0.05
done
if wait_for_process_exit "$WATCHER_PID" 5; then ok "watcher exits after target process dies"; else fail "watcher exits after target process dies"; fi
wait "$WATCHER_PID" 2>/dev/null || true
WATCHER_PID=""
check "lock directory was removed" test ! -d "$STATE_DIR/watcher.lock"
check "log reports the target is gone" grep -qF "xournalpp process" "$LOG"
check "log ends with watcher stopped" grep -qF 'watcher stopped' "$LOG"

# ---------------------------------------------------------------------------
# 8. Polling fallback (--no-inotify) also works
# ---------------------------------------------------------------------------
STATE_DIR2="$TMP/state2"
LOG2="$TMP/watcher2.log"
"$TMP/xournalpp" &
WATCHER_PID2=$!
# Reuse FAKE_PID variable for cleanup and start a watcher with its pid.
FAKE_PID2=$WATCHER_PID2
WATCHER_PID2=""
sleep 0.1
check "second fake process is named xournalpp" test "$(cat "/proc/$FAKE_PID2/comm")" = "xournalpp"
# Reset settings so the polling watcher has work to do.
cat > "$SETTINGS" <<'EOF'
<settings>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="false"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
</settings>
EOF
write_config_atomic "$CONFIG" '{"enabled": true, "sidebar": true, "dark": "0xFF010203", "light": "0xFF040506"}'

"$LUA_BIN" "$ROOT/main.lua" --watch --no-inotify --poll-interval 0.1 --startup-delay 0.05 \
    --config "$CONFIG" --settings "$SETTINGS" --state-dir "$STATE_DIR2" --pid "$FAKE_PID2" > "$LOG2" 2>&1 &
WATCHER_PID2=$!
if wait_for_text "$SETTINGS" 'value="4278256131"' 5; then
    ok "polling watcher applies the config"
else
    fail "polling watcher applies the config"
fi
check "polling watcher logged polling mode" grep -qF 'polling every' "$LOG2"

write_config_atomic "$CONFIG" '{"light": "0xFF070809"}'
if wait_for_text "$SETTINGS" 'value="4278650889"' 5; then
    ok "polling watcher picks up a later edit"
else
    fail "polling watcher picks up a later edit"
fi

kill "$FAKE_PID2"
wait "$FAKE_PID2" 2>/dev/null || true
FAKE_PID2=""
if wait_for_process_exit "$WATCHER_PID2" 5; then ok "polling watcher exits after target process dies"; else fail "polling watcher exits after target process dies"; fi
wait "$WATCHER_PID2" 2>/dev/null || true
WATCHER_PID2=""
check "polling watcher removed its lock" test ! -d "$STATE_DIR2/watcher.lock"

# ---------------------------------------------------------------------------
# 9. CLI one-shot apply and argument validation
# ---------------------------------------------------------------------------
write_config_atomic "$CONFIG" '{"enabled": true, "sidebar": false, "dark": "#0a0b0c", "light": [1, 2, 3, 4]}'
cat > "$SETTINGS" <<'EOF'
<settings>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="true"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
</settings>
EOF
APPLY_OUT="$("$LUA_BIN" "$ROOT/main.lua" --apply --config "$CONFIG" --settings "$SETTINGS")"
check "one-shot apply prints summary" grep -qF 'Applied enabled=true, sidebar=false, dark=#FF0A0B0C, light=#04010203' <<<"$APPLY_OUT"
check "one-shot apply saved dark" grep -qF '<property name="recolor.dark" value="4278848268"/>' "$SETTINGS"
check "one-shot apply saved light" grep -qF '<property name="recolor.light" value="67174915"/>' "$SETTINGS"
AGAIN_OUT="$("$LUA_BIN" "$ROOT/main.lua" --apply --config "$CONFIG" --settings "$SETTINGS")"
check "second one-shot apply is a no-op" grep -qF 'already up to date' <<<"$AGAIN_OUT"
check "help works" grep -qF -- '--watch' <<<"$("$LUA_BIN" "$ROOT/main.lua" --help)"

set +e
"$LUA_BIN" "$ROOT/main.lua" --apply --watch >/dev/null 2>&1; RC=$?
set -e
check "conflicting --apply --watch exits 2" test "$RC" -eq 2
set +e
"$LUA_BIN" "$ROOT/main.lua" --apply --pid nope >/dev/null 2>&1; RC=$?
set -e
check "non-numeric --pid exits 2" test "$RC" -eq 2
set +e
"$LUA_BIN" "$ROOT/main.lua" --bogus >/dev/null 2>&1; RC=$?
set -e
check "unknown argument exits 2" test "$RC" -eq 2

printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
