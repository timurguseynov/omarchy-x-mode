#!/usr/bin/env bash
# An app whose desktop entry declares itself single-instance gets no "New" row:
# starting a second copy would not work anyway. The dock reads the entries in its
# own HOME, so the entry is written there and stays out of the real system.
#
# Without the New row the menu is: the window, a separator, Pin, Force Quit, Quit
# -- so the last row is Quit and clicking it closes the app. With a New row the
# rows above shift and that click would land on a window row or a separator, and
# nothing would close.
. "$(dirname "$0")/../../lib.sh"

# The menu these rows belong to: the snapshot is per class, so a stale menu from
# another icon cannot answer the wait.
MENU_CLASS=foot

entry="$NEST_STATE/home/.local/share/applications/foot.desktop"
mkdir -p "$(dirname "$entry")"
cat > "$entry" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Foot
Exec=foot
Icon=foot
SingleMainWindow=true
DESKTOP

dock_start
open_window foot
dock_settle

point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py" right
settle

row="$(dock_menu_row_point "$MENU_CLASS" 4)" || fail "no menu row 4 for $MENU_CLASS (snapshot: '$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)')"
read -r rx ry <<<"$row"
pointer_click "$rx" "$ry"
settle

assert_eq "$(count_class foot)" 0 "a single-instance app has no New row, so that row is Quit"

dock_stop
