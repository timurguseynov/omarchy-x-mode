#!/usr/bin/env bash
# A snapshot must describe the menu that is open now, not an earlier one.
#
# The test side takes a row's centre from what the dock publishes, so the whole
# click depends on the snapshot being current. It was not: `ready 1` plus the same
# class was enough to satisfy a wait, and a snapshot left by the previous opening
# answered for the new one -- the scenario then clicked the rectangle of a menu
# that had already been replaced, and the press went nowhere (`openMenu` in the
# dock's log, no `rowpress`).
#
# A stale snapshot with the same class and a sentinel rectangle is planted while the
# menu is closed. Nothing may hand out that rectangle.
. "$(dirname "$0")/../../lib.sh"

SNAP="$DOCK_RUNTIME/omarchy-x-mode.dock-menu"
SENTINEL="1 2 3 4"

dock_start
open_window foot
dock_settle

# Close first: plant the stale snapshot with the menu shut, the way a previous
# opening leaves it (the dock writes `closed` on close, but a dock that died while
# its menu was open does not).
printf 'class foot\nrow 0 new 1 2 3 4\nrow 4 pin 1 2 3 4\nready 1\n' >"$SNAP"

# A real opening now has to replace it. The wait must not be satisfied by the
# planted file, which is why it is asked for a row whose rectangle cannot be the
# sentinel's centre.
dock_click_right foot || fail "no dock right click for foot (column: '$(dock_order)')"

row="$(dock_menu_row_point foot 4)" || fail "no row 4 for foot in the snapshot ('$(tr '\n' ';' <"$SNAP" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
sentinel_x=$((1 + 3 / 2))
sentinel_y=$((2 + 4 / 2))
[ "$rx $ry" != "$sentinel_x $sentinel_y" ] ||
  fail "the row point came from a stale snapshot ($rx $ry is the planted rectangle, not the open menu)"

dock_stop
