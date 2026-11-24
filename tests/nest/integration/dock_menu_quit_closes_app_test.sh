#!/usr/bin/env bash
# The menu's last row quits the app: every window of its class is closed. Quit is
# the last row in every menu the dock builds, so it can be aimed at without
# knowing the rows above it.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=foot

dock_start
open_window foot
open_window kitty
dock_settle

point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

# Rows: New, separator, the window, separator, Pin, Force Quit, Quit. Quit is
# still the last one -- Force Quit went above it so the row a hurried click
# lands on stays the one that asks the app to close.
row="$(dock_menu_row_point "$MENU_CLASS" 6)" || fail "no menu row 6 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
# The quit dispatch is itself a hyprctl. A tight poll fills the nest's socket
# and the close sits behind it until this wait gives up.
foot_gone() { [ "$(count_class foot)" = 0 ]; }
for _ in $(seq 1 12); do
  foot_gone && break
  sleep 0.25
done

assert_eq "$(count_class foot)" 0 "the quit row closes the app's windows (got $(count_class foot))"
assert_eq "$(count_class kitty)" 1 "the other app is left alone"

dock_stop
