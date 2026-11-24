#!/usr/bin/env bash
# The menu lists every window of the app, not just one per workspace, and a click
# on a row focuses that window. With two windows of one class in a group, the
# rows are the windows sorted by focus, so the row after the current one is the
# other tab.
#
# Rows: New, separator, the two windows, separator, Pin, Quit.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=foot

dock_start
open_window foot
open_window foot 2
dock_settle
assert_eq "$(group_size foot)" 2 "two windows share the group"

nest_ctl dispatch "hl.dsp.focus({ window = 'class:foot' })" >/dev/null
sleep 0.3

current="$(active_address)"
order="$(group_order foot)"
other=""
for a in $order; do
  [ "$a" != "$current" ] && other="$a"
done
assert_ne "$other" "" "there is another window of the app"

point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

row="$(dock_menu_row_point "$MENU_CLASS" 3)" || fail "no menu row 3 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
# Same rule as the icon click: the row's focus is a dispatch through the dock,
# and a settle is a fixed guess at how long that takes.
wait_until 5 '[ "$(active_address)" = "$other" ]' || fail "the window row did not focus that window (got $(active_address))"
assert_eq "$(active_address)" "$other" "the window row focuses that window"

dock_stop
