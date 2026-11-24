#!/usr/bin/env bash
# Pinning a running app has to rebuild the card on that click: the icon moves
# into the pinned section, a separator appears, and the dock has to keep
# answering. The pin-file test only has one icon, so the card height does not
# change and a dock that froze on Pin still looks fine.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=kitty

dock_start
open_window foot
open_window kitty
dock_settle

assert_eq "$(dock_box | awk '{print $4}')" 72 "two running apps, no pins"

# Pin kitty's icon, found by class: the column's order is the dock's.
point="$(dock_icon_point kitty)" || fail "no dock point for kitty (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

row="$(dock_menu_row_point "$MENU_CLASS" 4)" || fail "no menu row 4 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"

# Pin has to rebuild on that click. The 3s client reconcile would also move
# the icon, so only a short wait counts: if the card is still 72 here, Pin
# did not rebuild.
h=72
for _ in $(seq 1 8); do
  h="$(dock_box | awk '{print $4}')"
  [ "$h" = 79 ] && break
  sleep 0.2
done

# The write is the dock's, and it lands after the click: waited for, not assumed.
pinned_is_kitty() {
  python3 -c "import json;print(','.join(json.load(open('$(dock_pinned_file)'))))" 2>/dev/null | grep -qx kitty
}
wait_until 5 pinned_is_kitty || fail "the pin row writes kitty (file: $(cat "$(dock_pinned_file)" 2>/dev/null))"

# The rebuild is the point: pinned kitty + running foot is a two-section card
# (26 + 6 + 1 + 6 + 26 of icons, plus 14 of padding).
assert_eq "$h" 79 "pinning a running app grows the separator"

# Closing is a deferred destroy on the dock's side (its menu closes on the next
# turn), so under a loaded nest it is a moment, not a click.
menu_gone() { [ -z "$(dock_layer_box x-mode-dock-menu 2>/dev/null)" ]; }
wait_until 5 menu_gone || fail "the menu closes after Pin (still $(dock_layer_box x-mode-dock-menu 2>/dev/null))"

nest_ctl dispatch "hl.dsp.focus({ window = 'class:foot' })" >/dev/null
sleep 0.3
assert_eq "$(active_class)" foot "foot is focused to begin with"

read -r px py <<<"$(dock_icon_point 0)"
pointer_click "$px" "$py"
settle
assert_eq "$(active_class)" kitty "the first icon is the app that was just pinned"

# A dock that froze on Pin would not map the menu again.
read -r px py <<<"$(dock_icon_point 0)"
pointer_click "$px" "$py" right
settle
w="$(dock_layer_box x-mode-dock-menu 2>/dev/null | awk '{print $3}')"
assert_ge "${w:-0}" 100 "the dock still opens a menu after a pin"

dock_stop
