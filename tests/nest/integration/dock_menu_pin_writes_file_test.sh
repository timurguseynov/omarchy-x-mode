#!/usr/bin/env bash
# The menu's pin row remembers the class in the pinned file, which is how a
# pinned icon survives a restart. The row order below is the menu this test
# expects: New, a separator, the window row, a separator, Pin/Unpin, Force
# Quit, Quit -- and the row list has to be the whole menu, because the card's
# height decides where it is clamped on the screen.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=foot

dock_start
open_window foot
dock_settle

assert_eq "$(cat "$(dock_pinned_file)" 2>/dev/null || echo absent)" absent "nothing is pinned yet"

point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

row="$(dock_menu_row_point "$MENU_CLASS" 4)" || fail "no menu row 4 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
settle

# What the dock did with the click, before what the click was for: a row that
# dispatches Force Quit kills the app and the pinned file then says nothing, which
# read as "Pin never wrote" while the click had landed one row too low.
dock_wait_action foot pin || fail "the Pin row did not dispatch Pin (see above)"

assert_eq "$(python3 -c "import json;print(','.join(json.load(open('$(dock_pinned_file)'))))")" foot \
  "the pin row writes the class to the pinned file"

# The pinned file is what a restart reads, so it has to be there on disk. The
# card stays one icon tall: the pinned app is the running one, so there is no
# second section.
assert_eq "$(dock_box | awk '{print $4}')" 40 "one pinned running app is a one-icon card"

# The same row now reads Unpin. Clicking it clears the file again.
point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle
row="$(dock_menu_row_point "$MENU_CLASS" 4)" || fail "no menu row 4 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
settle

assert_eq "$(python3 -c "import json;print(','.join(json.load(open('$(dock_pinned_file)'))))")" "" \
  "the same row unpins"

dock_stop
