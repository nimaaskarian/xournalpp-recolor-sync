/*
 * xppui.so - optional in-process GTK3 bridge for xournalpp-recolor-sync.
 *
 * Xournal++ (upstream 1.3.8) has no public settings-reload API. It does,
 * however, apply recolor settings live when the Preferences dialog is
 * accepted. This module runs a small GLib timer inside Xournal++ and, on
 * request, drives that dialog through the normal GTK API:
 *
 *   1. activate the application's "preferences" action,
 *   2. set the recolor check boxes and color buttons by widget name,
 *   3. activate the dialog's default (Ok) button.
 *
 * Xournal++ then saves settings.xml and updates the running UI through its
 * own code path.  No signal is sent.
 *
 * The exported functions deliberately do not touch the Lua stack (they only
 * return 0 results).  They can therefore be loaded with package.loadlib()
 * from any Lua version without compiling against Lua headers.
 *
 * Build: make ui-bridge   (requires gtk+-3.0 development files)
 */

#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <glib.h>
#include <glib/gstdio.h>
#include <gtk/gtk.h>

#define BRIDGE_SUBDIR "xournalpp/plugin-state/xournalpp-recolor-sync"
#define TIMER_INTERVAL_MS 120U
#define MAX_ID_LENGTH 127

typedef struct {
    char id[MAX_ID_LENGTH + 1];
    gboolean has_enabled;
    gboolean enabled;
    gboolean has_sidebar;
    gboolean sidebar;
    gboolean has_light;
    guint32 light;
    gboolean has_dark;
    guint32 dark;
} BridgeRequest;

static guint bridge_timer_id = 0;
static gboolean bridge_busy = FALSE;
/* Last successfully completed request id.  The watcher retries the same id if
 * its response arrived too late; replaying the cached success avoids driving
 * the Preferences dialog twice. */
static char bridge_last_success_id[MAX_ID_LENGTH + 1] = "";

static gboolean debug_enabled(void) {
    const char* value = g_getenv("XOURNALPP_RECOLOR_SYNC_UI_DEBUG");
    return value && value[0] && g_strcmp0(value, "0") != 0;
}

static void debug_log(const char* format, ...) G_GNUC_PRINTF(1, 2);
static void debug_log(const char* format, ...) {
    if (!debug_enabled()) {
        return;
    }
    va_list args;
    va_start(args, format);
    gchar* message = g_strdup_vprintf(format, args);
    va_end(args);
    g_printerr("[xppui] %s\n", message);
    g_free(message);
}

static char* bridge_state_dir(void) {
    const char* override = g_getenv("XOURNALPP_RECOLOR_SYNC_STATE_DIR");
    if (override && override[0] == '/') {
        return g_strdup(override);
    }

    const char* xdg = g_getenv("XDG_STATE_HOME");
    if (xdg && xdg[0] == '/') {
        return g_build_filename(xdg, BRIDGE_SUBDIR, NULL);
    }

    const char* home = g_getenv("HOME");
    if (!home || !home[0]) {
        home = g_get_tmp_dir();
    }
    return g_build_filename(home, ".local", "state", BRIDGE_SUBDIR, NULL);
}

static char* bridge_file(const char* name) {
    char* dir = bridge_state_dir();
    char* path = g_build_filename(dir, name, NULL);
    g_free(dir);
    return path;
}

static void sanitize_value(const char* in, char* out, size_t out_size) {
    size_t i = 0;
    if (!in) {
        in = "";
    }
    for (; in[i] != '\0' && i + 1 < out_size; i++) {
        char c = in[i];
        out[i] = (c == '\n' || c == '\r') ? ' ' : c;
    }
    out[i] = '\0';
}

static void write_response(const char* id, gboolean ok, gboolean retryable, const char* error) {
    char safe_id[MAX_ID_LENGTH + 1];
    if (!id || !id[0]) {
        id = "unknown";
    }
    sanitize_value(id, safe_id, sizeof(safe_id));

    char* response_path = bridge_file("ui-response");
    char* temp_path = bridge_file("ui-response.tmp");

    GString* text = g_string_new(NULL);
    g_string_append_printf(text, "id=%s\nok=%d\n", safe_id, ok ? 1 : 0);
    if (retryable) {
        g_string_append(text, "retryable=1\n");
    }
    if (!ok && error && error[0]) {
        char safe_error[512];
        sanitize_value(error, safe_error, sizeof(safe_error));
        g_string_append_printf(text, "error=%s\n", safe_error);
    }

    if (g_file_set_contents(temp_path, text->str, (gssize)text->len, NULL)) {
        if (g_rename(temp_path, response_path) != 0) {
            g_unlink(temp_path);
        }
    } else {
        g_unlink(temp_path);
    }

    g_string_free(text, TRUE);
    g_free(temp_path);
    g_free(response_path);
}

static gboolean parse_u32(const char* value, guint32* out) {
    if (!value || !value[0]) {
        return FALSE;
    }
    for (const char* p = value; *p; p++) {
        if (!g_ascii_isdigit(*p)) {
            return FALSE;
        }
    }
    errno = 0;
    char* end = NULL;
    guint64 parsed = g_ascii_strtoull(value, &end, 10);
    if (errno != 0 || end == value || *end != '\0' || parsed > G_MAXUINT32) {
        return FALSE;
    }
    *out = (guint32)parsed;
    return TRUE;
}

static gboolean parse_bool(const char* value, gboolean* out) {
    if (g_strcmp0(value, "1") == 0 || g_strcmp0(value, "true") == 0) {
        *out = TRUE;
        return TRUE;
    }
    if (g_strcmp0(value, "0") == 0 || g_strcmp0(value, "false") == 0) {
        *out = FALSE;
        return TRUE;
    }
    return FALSE;
}

/* Returns TRUE on success. On failure, fills error and leaves req->id if parsed. */
static gboolean parse_request(const char* text, BridgeRequest* req, char* error, size_t error_size) {
    memset(req, 0, sizeof(*req));

    gchar** lines = g_strsplit(text, "\n", -1);
    gboolean saw_any = FALSE;
    gboolean ok = TRUE;

    for (gchar** line = lines; *line && ok; line++) {
        char* trimmed = g_strstrip(*line);
        if (trimmed[0] == '\0' || trimmed[0] == '#') {
            continue;
        }
        char* eq = strchr(trimmed, '=');
        if (!eq) {
            g_snprintf(error, error_size, "malformed request line (expected key=value)");
            ok = FALSE;
            break;
        }
        *eq = '\0';
        char* key = g_strstrip(trimmed);
        char* value = g_strstrip(eq + 1);

        if (g_strcmp0(key, "id") == 0) {
            if (value[0] == '\0' || strlen(value) > MAX_ID_LENGTH) {
                g_snprintf(error, error_size, "invalid request id");
                ok = FALSE;
                break;
            }
            g_strlcpy(req->id, value, sizeof(req->id));
        } else if (g_strcmp0(key, "enabled") == 0) {
            if (!parse_bool(value, &req->enabled)) {
                g_snprintf(error, error_size, "invalid boolean for 'enabled'");
                ok = FALSE;
            } else {
                req->has_enabled = TRUE;
                saw_any = TRUE;
            }
        } else if (g_strcmp0(key, "sidebar") == 0) {
            if (!parse_bool(value, &req->sidebar)) {
                g_snprintf(error, error_size, "invalid boolean for 'sidebar'");
                ok = FALSE;
            } else {
                req->has_sidebar = TRUE;
                saw_any = TRUE;
            }
        } else if (g_strcmp0(key, "light") == 0) {
            if (!parse_u32(value, &req->light)) {
                g_snprintf(error, error_size, "invalid color for 'light'");
                ok = FALSE;
            } else {
                req->has_light = TRUE;
                saw_any = TRUE;
            }
        } else if (g_strcmp0(key, "dark") == 0) {
            if (!parse_u32(value, &req->dark)) {
                g_snprintf(error, error_size, "invalid color for 'dark'");
                ok = FALSE;
            } else {
                req->has_dark = TRUE;
                saw_any = TRUE;
            }
        }
        /* Unknown keys are ignored for forward compatibility. */
    }
    g_strfreev(lines);

    if (ok && req->id[0] == '\0') {
        g_snprintf(error, error_size, "missing request id");
        ok = FALSE;
    }
    if (ok && !saw_any) {
        g_snprintf(error, error_size, "request contains no recolor fields");
        ok = FALSE;
    }
    return ok;
}

static GtkWidget* find_named_widget(GtkWidget* root, const char* name) {
    if (!root) {
        return NULL;
    }
    if (g_strcmp0(gtk_widget_get_name(root), name) == 0) {
        return root;
    }
    if (!GTK_IS_CONTAINER(root)) {
        return NULL;
    }

    GtkWidget* found = NULL;
    GList* children = gtk_container_get_children(GTK_CONTAINER(root));
    for (GList* item = children; item; item = item->next) {
        found = find_named_widget(GTK_WIDGET(item->data), name);
        if (found) {
            break;
        }
    }
    g_list_free(children);
    return found;
}

/* Find a visible top-level window that contains the recolor controls. */
static GtkWindow* find_preferences_window(void) {
    GtkWindow* result = NULL;
    GList* toplevels = gtk_window_list_toplevels();
    for (GList* item = toplevels; item; item = item->next) {
        GtkWindow* window = GTK_WINDOW(item->data);
        if (!gtk_widget_get_visible(GTK_WIDGET(window))) {
            continue;
        }
        GtkWidget* light = find_named_widget(GTK_WIDGET(window), "recolorLight");
        GtkWidget* draw = find_named_widget(GTK_WIDGET(window), "cbRecolorDrawingArea");
        if (light && draw) {
            result = window;
            break;
        }
    }
    g_list_free(toplevels);
    return result;
}

static GtkApplication* find_application(GtkWindow** main_window_out) {
    GtkApplication* result = NULL;
    *main_window_out = NULL;

    GList* toplevels = gtk_window_list_toplevels();
    for (GList* item = toplevels; item; item = item->next) {
        GtkWindow* window = GTK_WINDOW(item->data);
        if (!GTK_IS_APPLICATION_WINDOW(window) || !gtk_widget_get_visible(GTK_WIDGET(window))) {
            continue;
        }
        GtkApplication* app = gtk_window_get_application(window);
        if (app) {
            result = app;
            *main_window_out = window;
            break;
        }
    }
    g_list_free(toplevels);
    return result;
}

/*
 * Xournal++ 1.3.8 rebuilds its toolbars when the recolor settings change
 * (Control::showSettings callback -> reloadToolbars), and ToolMenuHandler::load
 * shows every non-empty toolbar even when showToolbar is false. Remember which
 * toolbars were hidden before accepting the dialog and hide them again
 * afterwards, so a recolor update never makes the toolbar reappear.
 */
static const char* const TOOLBAR_WIDGET_NAMES[] = {
    "tbTop1", "tbTop2", "tbLeft1", "tbLeft2", "tbRight1", "tbRight2",
    "tbBottom1", "tbBottom2", "tbFloat1", "tbFloat2", "tbFloat3", "tbFloat4",
};

typedef struct {
    const char* names[G_N_ELEMENTS(TOOLBAR_WIDGET_NAMES)];
    guint count;
} HiddenToolbars;

static void snapshot_hidden_toolbars(GtkWidget* main_window, HiddenToolbars* hidden) {
    hidden->count = 0;
    for (gsize i = 0; i < G_N_ELEMENTS(TOOLBAR_WIDGET_NAMES); i++) {
        GtkWidget* widget = find_named_widget(main_window, TOOLBAR_WIDGET_NAMES[i]);
        if (widget && GTK_IS_TOOLBAR(widget) && !gtk_widget_get_visible(widget)) {
            hidden->names[hidden->count++] = TOOLBAR_WIDGET_NAMES[i];
        }
    }
}

static guint restore_hidden_toolbars(GtkWidget* main_window, const HiddenToolbars* hidden, guint* visible_after) {
    guint restored = 0;
    *visible_after = 0;
    for (guint i = 0; i < hidden->count; i++) {
        GtkWidget* widget = find_named_widget(main_window, hidden->names[i]);
        if (!widget || !GTK_IS_TOOLBAR(widget)) {
            continue;
        }
        if (gtk_widget_get_visible(widget)) {
            gtk_widget_hide(widget);
            if (!gtk_widget_get_visible(widget)) {
                restored++;
            }
        }
        if (gtk_widget_get_visible(widget)) {
            (*visible_after)++;
        }
    }
    return restored;
}

static GdkRGBA argb_to_rgba(guint32 color) {
    GdkRGBA rgba;
    rgba.red = (double)((color >> 16U) & 0xFFU) / 255.0;
    rgba.green = (double)((color >> 8U) & 0xFFU) / 255.0;
    rgba.blue = (double)(color & 0xFFU) / 255.0;
    rgba.alpha = (double)((color >> 24U) & 0xFFU) / 255.0;
    return rgba;
}

/* Returns NULL on success, or a newly allocated error message. */
static char* drive_preferences_dialog(const BridgeRequest* req) {
    GtkWindow* existing = find_preferences_window();
    if (existing) {
        /* Do not touch a dialog the user may have open with unsaved edits. */
        char message[320];
        const char* title = gtk_window_get_title(existing);
        if (title && title[0]) {
            g_snprintf(message, sizeof(message), "the Xournal++ Preferences dialog is already open (window: %s)",
                       title);
        } else {
            g_snprintf(message, sizeof(message), "the Xournal++ Preferences dialog is already open");
        }
        return g_strdup(message);
    }

    GtkWindow* main_window = NULL;
    GtkApplication* app = find_application(&main_window);
    if (!app) {
        return g_strdup("no visible Xournal++ application window found");
    }
    if (!G_IS_ACTION_GROUP(app) || !g_action_group_has_action(G_ACTION_GROUP(app), "preferences")) {
        return g_strdup("the Xournal++ 'preferences' action is not available");
    }

    debug_log("activating app.preferences action");
    g_action_group_activate_action(G_ACTION_GROUP(app), "preferences", NULL);

    GtkWindow* dialog = find_preferences_window();
    if (!dialog) {
        return g_strdup("the Preferences dialog did not open");
    }
    debug_log("found Preferences dialog, setting widgets");

    GtkWidget* cb_draw = find_named_widget(GTK_WIDGET(dialog), "cbRecolorDrawingArea");
    GtkWidget* cb_sidebar = find_named_widget(GTK_WIDGET(dialog), "cbRecolorPreviewSidebar");
    GtkWidget* light_button = find_named_widget(GTK_WIDGET(dialog), "recolorLight");
    GtkWidget* dark_button = find_named_widget(GTK_WIDGET(dialog), "recolorDark");

    if (!cb_draw || !cb_sidebar || !light_button || !dark_button || !GTK_IS_TOGGLE_BUTTON(cb_draw) ||
        !GTK_IS_TOGGLE_BUTTON(cb_sidebar) || !GTK_IS_COLOR_CHOOSER(light_button) ||
        !GTK_IS_COLOR_CHOOSER(dark_button)) {
        /* Close without saving; do not leave a stray dialog behind. */
        gtk_window_close(dialog);
        return g_strdup("could not locate the recolor controls in the Preferences dialog");
    }

    if (req->has_enabled) {
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(cb_draw), req->enabled);
    }
    if (req->has_sidebar) {
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(cb_sidebar), req->sidebar);
    }
    if (req->has_light) {
        GdkRGBA rgba = argb_to_rgba(req->light);
        gtk_color_chooser_set_rgba(GTK_COLOR_CHOOSER(light_button), &rgba);
    }
    if (req->has_dark) {
        GdkRGBA rgba = argb_to_rgba(req->dark);
        gtk_color_chooser_set_rgba(GTK_COLOR_CHOOSER(dark_button), &rgba);
    }

    /*
     * Click the Ok button directly.  gtk_button_clicked() emits "clicked"
     * synchronously, so SettingsDialog::save(), its callback (live recoloring)
     * and the settings.xml write have all completed when it returns.
     * (gtk_window_activate_default() only queues the activation, so the save
     * would happen later and a caller could observe stale settings.xml.)
     */
    GtkWidget* ok_button = find_named_widget(GTK_WIDGET(dialog), "btOk");
    if (!ok_button || !GTK_IS_BUTTON(ok_button)) {
        ok_button = gtk_window_get_default_widget(dialog);
    }
    if (!ok_button || !GTK_IS_BUTTON(ok_button)) {
        gtk_window_close(dialog);
        return g_strdup("could not locate the Preferences dialog's Ok button");
    }

    HiddenToolbars hidden_toolbars;
    snapshot_hidden_toolbars(GTK_WIDGET(main_window), &hidden_toolbars);
    debug_log("hidden toolbars before Ok: %u", hidden_toolbars.count);

    gtk_button_clicked(GTK_BUTTON(ok_button));
    debug_log("clicked Ok; dialog still in toplevels: %d", find_preferences_window() != NULL);

    guint visible_after = 0;
    guint restored = restore_hidden_toolbars(GTK_WIDGET(main_window), &hidden_toolbars, &visible_after);
    debug_log("restored %u hidden toolbar(s); still visible among them: %u", restored, visible_after);

    return NULL;
}

static void process_pending_request(void) {
    if (bridge_busy) {
        return;
    }

    char* request_path = bridge_file("ui-request");
    char* processing_path = bridge_file("ui-request.processing");
    char* response_path = bridge_file("ui-response");

    /*
     * Claim the request by renaming it first.  This prevents losing a newer
     * request that arrives while the Preferences dialog is being driven.
     */
    if (g_rename(request_path, processing_path) != 0) {
        g_free(response_path);
        g_free(processing_path);
        g_free(request_path);
        return;
    }
    g_free(request_path);

    debug_log("claimed request file for processing");

    gchar* text = NULL;
    gsize length = 0;
    if (!g_file_get_contents(processing_path, &text, &length, NULL)) {
        g_unlink(processing_path);
        g_free(processing_path);
        g_free(response_path);
        return;
    }

    BridgeRequest req;
    char error[512] = { 0 };
    if (!parse_request(text, &req, error, sizeof(error))) {
        debug_log("request parse failed: %s", error);
        write_response(req.id, FALSE, FALSE, error);
    } else if (g_strcmp0(req.id, bridge_last_success_id) == 0) {
        debug_log("request id=%s already succeeded; replaying cached response", req.id);
        write_response(req.id, TRUE, FALSE, NULL);
    } else {
        debug_log("request id=%s enabled=%d/%d sidebar=%d/%d light=%d/%u dark=%d/%u", req.id, req.has_enabled,
                  req.enabled, req.has_sidebar, req.sidebar, req.has_light, req.light, req.has_dark, req.dark);
        bridge_busy = TRUE;
        char* ui_error = drive_preferences_dialog(&req);
        bridge_busy = FALSE;

        if (ui_error) {
            gboolean retryable = (strstr(ui_error, "already open") != NULL);
            debug_log("request id=%s failed (retryable=%d): %s", req.id, retryable, ui_error);
            write_response(req.id, FALSE, retryable, ui_error);
            g_free(ui_error);
        } else {
            debug_log("request id=%s succeeded", req.id);
            g_strlcpy(bridge_last_success_id, req.id, sizeof(bridge_last_success_id));
            write_response(req.id, TRUE, FALSE, NULL);
        }
    }

    g_free(text);
    g_unlink(processing_path);
    g_free(processing_path);
    g_free(response_path);
}

static gboolean bridge_timer_tick(gpointer user_data) {
    (void)user_data;
    process_pending_request();
    return G_SOURCE_CONTINUE;
}

static void ensure_timer(void) {
    if (bridge_timer_id == 0) {
        bridge_timer_id = g_timeout_add(TIMER_INTERVAL_MS, bridge_timer_tick, NULL);
    }
}

/*
 * Exported Lua C functions (built via package.loadlib).  They ignore the
 * lua_State pointer and return 0 results, so no Lua headers/ABI are needed.
 */
__attribute__((visibility("default"))) int xppui_start(void* lua_state) {
    (void)lua_state;
    ensure_timer();
    return 0;
}

__attribute__((visibility("default"))) int xppui_apply_now(void* lua_state) {
    (void)lua_state;
    process_pending_request();
    return 0;
}

__attribute__((visibility("default"))) int xppui_stop(void* lua_state) {
    (void)lua_state;
    if (bridge_timer_id != 0) {
        g_source_remove(bridge_timer_id);
        bridge_timer_id = 0;
    }
    return 0;
}
