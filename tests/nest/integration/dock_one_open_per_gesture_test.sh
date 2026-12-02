#!/usr/bin/env bash
# One gesture, one open.
#
# A right click reached both handlers on the icon: onReleased called openMenu()
# and onClicked called it again, two milliseconds apart in the dock's own click
# log. The second call restarts the deferred open, which closes and re-creates
# the menu layer -- in the middle of the click that was aimed at a row -- and a
# row press then lands on a layer that no longer exists. That is the shape of the
# dock-menu failures: `press right` and `openMenu` in the log, and no `rowpress`.
#
# The count is what pins it: one right click, one open request.
. "$(dirname "$0")/../../lib.sh"

dock_start
open_window foot
dock_settle

dock_click_right foot || fail "no dock right click for foot (column: '$(dock_order)')"

# Wait for the open the click is supposed to make, then give a second request the
# moment it would arrive in (the two calls are the same gesture, 2ms apart).
opens() { grep -c "^[0-9.]* openMenu foot$" "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks" 2>/dev/null || true; }
wait_until 5 '[ "$(opens)" -ge 1 ]' || fail "the right click opened no menu: $(sed 's/^[0-9.]* //' "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks" 2>/dev/null | tr '\n' '|')"
settle

n="$(opens)"
[ "$n" = 1 ] || fail "one right click asked for the menu $n times: $(sed 's/^[0-9.]* //' "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks" 2>/dev/null | tr '\n' '|')"

dock_stop
