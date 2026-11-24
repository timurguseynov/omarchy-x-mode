#!/usr/bin/env bash
# The menu's Force Quit row ends the app: SIGKILL, for the window whose app
# stopped reading its close request (the dispatcher itself is pinned in
# tests/qml/tst_logic.qml -- both rows make the window disappear).
#
# Rows for one class with one window: New, separator, window, separator, Pin,
# Force Quit, Quit. Force Quit is above Quit on purpose: the last row is what a
# hurried click lands on, and that has to stay the one that asks nicely.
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

row="$(dock_menu_row_point "$MENU_CLASS" 5)" || fail "no menu row 5 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r kx ky <<<"$row"
pointer_click "$kx" "$ky"
# The row is meant to dispatch Force Quit; what the dock did with the click is a
# separate observation, and it is the one that says "the click landed one row low"
# instead of "Force Quit did nothing".
dock_wait_action foot forcequit || fail "the Force Quit row did not dispatch forcequit (see above)"
wait_until 5 '[ "$(count_class foot)" = 0 ]' || fail "Force Quit did not end the app (got $(count_class foot))"
assert_eq "$(count_class foot)" 0 "Force Quit ends the app"
assert_eq "$(count_class kitty)" 1 "the other app is left alone"

dock_stop
