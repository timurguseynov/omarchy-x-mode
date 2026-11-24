#!/usr/bin/env bash
# A window row for a window on another workspace moves there and focuses it.
# Rows for an app with one window: New, separator, the window, separator, Pin,
# Quit, so the window is row 2.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=foot

dock_start
open_window foot
open_window kitty
dock_settle

nest_ctl dispatch "hl.dsp.window.move({ workspace = \"2\", window = 'class:foot' })" >/dev/null
sleep 0.3
nest_ctl dispatch "hl.dsp.focus({ workspace = \"1\" })" >/dev/null
sleep 0.3
assert_eq "$(viewed_workspace)" 1 "the test starts on workspace 1"

# The running column is in launch order (newest at the bottom), so the first
# icon is the app opened first: foot.
point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

row="$(dock_menu_row_point "$MENU_CLASS" 2)" || fail "no menu row 2 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
on_foot_ws() { [ "$(viewed_workspace)" = 2 ] && [ "$(active_class)" = foot ]; }
wait_until 3 on_foot_ws || true

assert_eq "$(viewed_workspace)" 2 "the window row moves to that window's workspace (got $(viewed_workspace))"
assert_eq "$(active_class)" foot "the window row focuses that window (got $(active_class))"

dock_stop
