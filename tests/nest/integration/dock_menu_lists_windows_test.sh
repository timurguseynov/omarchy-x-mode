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

dock_click_right foot || fail "no dock right click for foot (column: '$(dock_order)')"
settle

row="$(dock_menu_row_point "$MENU_CLASS" 3)" || fail "no menu row 3 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
# Same rule as the icon click: the row's focus is a dispatch through the dock,
# and a settle is a fixed guess at how long that takes.
# What the click was aimed at, on failure: the snapshot row it came from, the
# point, and the layer the compositor had. "The row did nothing" is three different
# bugs -- the point outside the card, the card not mapped, the row's action not
# dispatched -- and these three numbers tell them apart.
row_diag() {
  echo "  diag: point $rx,$ry from row 3" >&2
  echo "  diag: snapshot: $(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)" >&2
  echo "  diag: menu layer: $(dock_layer_box x-mode-dock-menu 2>/dev/null || echo none)" >&2
  echo "  diag: dock layer: $(dock_layer_box x-mode-dock 2>/dev/null || echo none)" >&2
  echo "  diag: clicks: $(sed 's/^[0-9.]* //' "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks" 2>/dev/null | tail -12 | tr '\n' '|')" >&2
}
wait_until 5 '[ "$(active_address)" = "$other" ]' || { row_diag; fail "the window row did not focus that window (got $(active_address), want $other)"; }
assert_eq "$(active_address)" "$other" "the window row focuses that window"

dock_stop
