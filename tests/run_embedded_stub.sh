#!/usr/bin/env bash
# Exercises main.lua's embedded branch, menu callbacks and launcher without
# starting Xournal++: a stub `app` table is injected and a fake xournalpp
# process (tests/fake_xournalpp.c) stands in for the running instance.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LUA_BIN="${LUA_BIN:-}"
if [ -z "$LUA_BIN" ]; then
    for candidate in lua5.4 lua lua5.5 lua5.3 luajit; do
        if command -v "$candidate" >/dev/null 2>&1; then LUA_BIN="$candidate"; break; fi
    done
fi
[ -n "$LUA_BIN" ] || { echo "no Lua interpreter found" >&2; exit 1; }

TMP="$(mktemp -d)"
FAKE_PID=""
cleanup() {
    if [ -n "$FAKE_PID" ]; then kill "$FAKE_PID" 2>/dev/null || true; fi
    local lock_pid=""
    if [ -f "$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.lock/pid" ]; then
        lock_pid="$(cat "$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.lock/pid" 2>/dev/null || true)"
    fi
    if [ -n "$lock_pid" ] && [ "$lock_pid" != "$FAKE_PID" ]; then kill "$lock_pid" 2>/dev/null || true; fi
    if [ -n "${KEEP_TMP:-}" ]; then echo "kept $TMP" >&2; else rm -rf "$TMP"; fi
}
trap cleanup EXIT

cc -O2 -Wall -Wextra -o "$TMP/xournalpp" "$ROOT/tests/fake_xournalpp.c"

CONFIG_DIR="$TMP/config/xournalpp/plugin-settings/xournalpp-recolor-sync"
STATE_DIR="$TMP/state/xournalpp/plugin-state/xournalpp-recolor-sync"
mkdir -p "$CONFIG_DIR" "$STATE_DIR"
cat > "$TMP/config/xournalpp/settings.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="false"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
</settings>
EOF
printf '%s\n' '{"enabled": true, "sidebar": true, "dark": "#FF102030", "light": [240, 230, 220]}' > "$CONFIG_DIR/recolor.json"

"$TMP/xournalpp" &
FAKE_PID=$!
for i in $(seq 1 100); do
    if [ "$(cat "/proc/$FAKE_PID/comm" 2>/dev/null || true)" = "xournalpp" ]; then break; fi
    sleep 0.02
done

# sync.getpid() honours this override; in real embedded mode it reads
# /proc/self/stat, which is the Xournal++ process itself. The UI bridge is
# disabled because this stub has no real GTK main loop or xppui.so dialog.
XOURNALPP_RECOLOR_SYNC_NO_UI_BRIDGE=1 XOURNALPP_RECOLOR_SYNC_PID="$FAKE_PID" \
    "$LUA_BIN" "$ROOT/tests/embedded_stub.lua" "$ROOT" "$TMP" "$FAKE_PID"
