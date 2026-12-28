# xournalpp-recolor-sync

A Xournal++ plugin that reads recolor settings from a JSON file, writes them
into Xournal++'s `settings.xml`, and applies them live to a running Xournal++
without sending any signal.

## Requirements

- Xournal++ **1.3.8** (stock upstream) or a compatible 1.3.x build.
- Lua 5.1 or newer available as `lua` (or `lua5.4`, `lua5.3`, `lua5.1`, `luajit`).
- Linux. `inotifywait` (from `inotify-tools`) is used when available; otherwise
  the watcher falls back to polling.
- For live reload: the optional `xppui.so` GTK3 bridge must be built in this
  directory (`make ui-bridge`; requires a C compiler and `gtk+-3.0` development
  files). A built `xppui.so` is kept next to `main.lua`.

## Installation

Build the optional bridge, then link or copy this directory into Xournal++'s
plugin directory:

```sh
git clone "https://github.com/nimaaskarian/xournalpp-recolor-sync"
cd xournalpp-recolor-sync
make ui-bridge
mkdir -p ~/.config/xournalpp/plugins
ln -s $PWD ~/.config/xournalpp/plugins/xournalpp-recolor-sync
```

`xppui.so` is loaded from the plugin directory itself, so keep it next to
`main.lua` (the symlinked directory already contains it). `plugin.ini` sets
`enabled=true`. Restart Xournal++ afterwards. Startup prints either:

```text
Recolor Sync: UI bridge loaded (live reload via Preferences available)
```

or a `Recolor Sync: UI bridge not active: ...` line if the bridge is unavailable.
The menu entries then appear in the plugin menu.

With `XDG_CONFIG_HOME`/`XDG_STATE_HOME` set, paths are resolved relative to
those directories instead of `~/.config` and `~/.local/state`.

## JSON configuration

All fields are optional; only the fields present are changed in
`settings.xml`. Missing or `null` fields leave the current setting untouched.
Unknown keys are ignored.

```json
{
  "enabled": true,
  "sidebar": true,
  "dark": "#FF202020",
  "light": "#FFF5F5F5"
}
```

A copy is provided in `recolor.json.example`.

| Field | Type | Xournal++ property | Meaning |
| --- | --- | --- | --- |
| `enabled` | boolean | `recolor.enabled` | Recolor the main drawing area |
| `sidebar` | boolean | `recolor.sidebar` | Recolor sidebar page previews |
| `dark` | color | `recolor.dark` | Dark recolor color |
| `light` | color | `recolor.light` | Light recolor color |

For convenience, the dotted/underscore aliases `recolor.enabled`,
`recolor_enabled`, and likewise for the other fields, and a nested
`"recolor": { ... }` object are also accepted. Top-level fields take priority
over the nested object.

### Color formats

Xournal++ stores colors in `settings.xml` as unsigned decimal `0xAARRGGBB`.
The following JSON forms are accepted:

| JSON value | Result |
| --- | --- |
| `"#RGB"` | Short hex, expanded to `#RRGGBB` with alpha `FF` |
| `"#RRGGBB"` | Opaque RGB, alpha `FF` |
| `"#AARRGGBB"` | Explicit alpha, red, green, blue |
| `"0xAARRGGBB"` | Same as `#AARRGGBB` |
| `"4279246896"` | Decimal `0xAARRGGBB` string |
| `4279246896` | Decimal `0xAARRGGBB` integer |
| `[r, g, b]` | Channels `0..255`; alpha defaults to `255` |
| `[r, g, b, a]` | Channels `0..255`, including alpha |

Example: `"#FF102030"` becomes `4279246896` in `settings.xml`.

An invalid JSON document or value is reported in the watcher log and ignored;
the watcher keeps running and applies the next valid edit. The same applies
when the file is temporarily absent during an editor's save.

### Menu entries

- **Recolor Sync: Apply Now** — apply the JSON immediately in-process and show
  a dialog with the result (useful after editing the file before the watcher
  reacts, or to see validation errors). It runs the Preferences dialog bridge
  synchronously, so the UI updates immediately and no signal is sent; if the
  bridge is unavailable it saves the file and tells you to restart.
- **Recolor Sync: Restart Watcher** — stop the existing watcher and launch a
  new one, e.g. after changing the Lua interpreter or if the log suggests the
  watcher died.

## Standalone CLI

`main.lua` can also be used without Xournal++:

```sh
# Apply once to the default settings.xml
lua main.lua --apply

# Watch a specific config/settings pair
lua main.lua --watch --config ./recolor.json --settings ~/.config/xournalpp/settings.xml

# Print help and all options
lua main.lua --help
```

Options: `--apply` or `--watch`, `--config PATH`, `--settings PATH`,
`--pid PID`, `--state-dir PATH`, `--poll-interval SEC`,
`--startup-delay SEC`, `--inotify-timeout SEC`, `--no-inotify`, `-h/--help`.
`--pid` is the Xournal++ process to track (the watcher exits when it stops).
`--apply` exits `0` on success, `1` if applying failed, and `2` on invalid
arguments. The standalone CLI cannot drive the UI bridge (the bridge only
exists inside the embedded plugin process); it saves the settings and reports
that live reload was skipped.

## Integrations
### Matugen
put this template in `~/.config/matugen/templates/xournalpp-recolor-sync.json`:
```json
{
  "enabled": true,
  "sidebar": true,
  "dark": "{{colors.on_surface.default.alpha_hex}}",
  "light": "{{colors.surface.default.alpha_hex}}"
}
```

then add this config to your `~/.config/matugen/config.toml`
```toml
[config]
# ...
[templates.xournalpp]
input_path = '~/.config/matugen/templates/xournalpp-recolor-sync.json'
output_path = '~/.config/xournalpp/plugin-settings/xournalpp-recolor-sync/recolor.json'
# ...

```
### Pywal
put this template in `~/.config/wal/templates/xournalpp-recolor-sync.json`:
```json
{
  "enabled": true,
  "sidebar": true,
  "dark": "{foreground}",
  "light": "{background}"
}
```
regenerate your colors and run:

```bash 
ln -s ~/.cache/wal/xournalpp-recolor-sync.json ~/.config/xournalpp/plugin-settings/xournalpp-recolor-sync/recolor.json
```

## AI Disclaimer
AI has contributed on the development of this project. see more details about
the development and implementations on [development](./DEVELOPMENT.md).
