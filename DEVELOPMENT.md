### Live reload on stock Xournal++

Upstream Xournal++ has no public settings-reload API and no config-file monitor.
When the plugin starts inside Xournal++, it loads `xppui.so` in-process. The
bridge runs a small GLib timer on Xournal++'s main loop and, on request, drives
Xournal++'s own Preferences dialog through the GTK API:

1. activates the application's `preferences` action,
2. sets the recolor check boxes and color buttons by widget name,
3. clicks the dialog's Ok button synchronously.

Xournal++ itself then saves `settings.xml`, updates its in-memory recolor
settings, triggers the normal live recolor/repaint path and closes the dialog.
No signal is sent and Xournal++ stays alive. The bridge also snapshots hidden
toolbars before accepting the dialog and restores their hidden state afterwards,
so reloading recolor settings does not unhide the toolbar when `showToolbar` is
`false`.

**Safety fallback:** if `xppui.so` is not built or cannot be loaded, or if the
Preferences dialog is already open (it is never touched while the user may have
unsaved edits), the watcher still saves `settings.xml` and skips live reload.
The saved settings then apply on the next Xournal++ restart.

## Paths

| Purpose | Default path |
| --- | --- |
| JSON config (edit this) | `~/.config/xournalpp/plugin-settings/xournalpp-recolor-sync/recolor.json` |
| Xournal++ settings patched | `~/.config/xournalpp/settings.xml` |
| Watcher log | `~/.local/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.log` |
| Watcher lock | `~/.local/state/xournalpp/plugin-state/xournalpp-recolor-sync/watcher.lock/` |
| UI bridge state | `~/.local/state/xournalpp/plugin-state/xournalpp-recolor-sync/ui-{bridge.ready,request,response}` |

The config directory is created by Xournal++. If `recolor.json` does not exist,
the watcher stays running and waits for it.

## How it works

The embedded plugin API has no timer or idle callbacks, and its callbacks run
on the GTK main thread, so the plugin cannot block waiting for file changes
inside Xournal++. Instead:

1. `initUi()` registers two menu entries, loads the optional in-process
   `xppui.so` bridge (which installs a GLib timer on Xournal++'s main loop and
   writes `ui-bridge.ready` with Xournal++'s pid), and launches a detached
   standalone watcher (`lua main.lua --watch ...`) in the background.
2. After a short startup delay (0.5 s) the watcher applies the current JSON.
3. It then watches the config directory (so atomic rename saves are seen),
   re-reads and compares file content on changes and after `inotifywait`'s
   idle timeout. If `inotifywait` is unavailable it polls every second.
4. On a valid changed config, it patches only the recolor properties in
   `settings.xml` using an atomic temp-file rename, following symlinks so a
   dotfiles-managed `settings.xml` is updated at its real location.
5. If the file actually changed and a pid was supplied, it validates
   `/proc/<pid>/comm` is `xournalpp`. If the UI bridge ready marker in the
   state directory names this pid, the watcher writes a small request file and
   waits for the bridge's response. The bridge drives the Preferences dialog
   as described above; the watcher then verifies the written file contains the
   requested values before reporting success. If the dialog is already open,
   the bridge is unavailable, or the pid is not Xournal++, it falls back to the
   saved `settings.xml` (applied on restart).
6. It exits and removes its lock once the Xournal++ process is gone.

The watcher log records the pid, applied values, the settings path, whether
the change was applied live through the Preferences dialog or skipped, and any
errors. Successfully applied live changes log `applied live through the
Xournal++ Preferences dialog`.

A second watcher for the same state directory refuses to start while the lock
is held by a live watcher; stale locks from dead watchers are cleaned up.

Environment overrides:

- `XOURNALPP_RECOLOR_SYNC_NO_UI_BRIDGE=1` — do not load `xppui.so`; save
  settings and apply on restart.
- `XOURNALPP_RECOLOR_SYNC_LUA` — Lua interpreter used for the watcher.
- `XOURNALPP_RECOLOR_SYNC_DEBUG=1` — log UI bridge request polling to stderr.
- `XOURNALPP_RECOLOR_SYNC_UI_DEBUG=1` — log `xppui.so` dialog steps to stderr.


## Development and tests

All tests use private temporary directories and never touch the user's real
Xournal++ configuration.

```sh
cd /home/nima/Documents/Code/lua/xournalpp-recolor-sync
make ui-bridge

# Pure-Lua unit tests (JSON, config/colors, malformed XML, sync)
lua5.4 tests/run_unit.lua
lua5.5 tests/run_unit.lua

# Fake-process integration test (watcher, inotify, lock, CLI, errors)
bash tests/run_integration.sh

# Embedded-plugin stub test (initUi, fallback path, menu callbacks, restart)
LUA_BIN=lua5.4 bash tests/run_embedded_stub.sh

# Real stock Xournal++ under Xvfb (defaults to /usr/bin/xournalpp)
bash tests/run_xournalpp_integration.sh

# Run all of the above (with the Makefile's LUA_BIN and default Xournal++)
make test
```

`run_xournalpp_integration.sh` uses `/usr/bin/xournalpp` unless `XOURNALPP_BIN`
is set. With a built `xppui.so` it verifies live reload through the Preferences
dialog, that the real `settings.xml` is updated, that Xournal++ stays alive,
and that hidden toolbars stay hidden when `showToolbar` is `false`. Without
`xppui.so`, it verifies the save-only fallback and reports the live-reload
checks as skipped. The other suites use a simple fake `xournalpp` helper
compiled from `tests/fake_xournalpp.c` and are independent of the installed
binary.

## Files

| File | Purpose |
| --- | --- |
| `plugin.ini` | Xournal++ plugin manifest |
| `main.lua` | Plugin entry point (`initUi`, menu callbacks, bridge startup) and CLI |
| `watcher.lua` | Detached file watcher, locking, logging, polling/inotify loop |
| `sync.lua` | One-shot apply: read JSON, patch `settings.xml`, validate pid, request UI bridge reload or save-only fallback |
| `ui_bridge.lua` | Lua side of the live-reload request/response protocol |
| `ui_bridge.c` | Optional GTK3 in-process bridge (`xppui.so`): drives the Preferences dialog, preserves hidden toolbars |
| `xppui.so` | Built bridge library loaded by `main.lua` |
| `Makefile` | Builds `xppui.so`; `make test` runs the test suites |
| `settings_xml.lua` | Byte-preserving XML property patcher with tag-mismatch validation |
| `config.lua` | JSON schema validation and color parsing |
| `json.lua` | Dependency-free RFC 8259 JSON decoder |
| `recolor.json.example` | Example config |
| `tests/` | Unit, fake-process, embedded-stub and real-Xournal++ tests |

