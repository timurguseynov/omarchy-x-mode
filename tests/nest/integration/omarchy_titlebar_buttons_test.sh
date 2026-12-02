#!/usr/bin/env bash
# A titlebar button's action is a shell command that names the window as %WINDOW%,
# and the pack has to run it with the window's address substituted: left as
# written, hyprctl is asked for a window that does not exist and the button does
# nothing. Hyprland's own maximized mode has a second catch: the pack used to drop
# it on every window, so a fullscreen button set the mode and lost it at once.
#
# The buttons here are planted by the scenario through the plugin's own API, because
# Omarchy's four come from `titlebars()` inside her `workspace_modes.apply()` -- and
# the nest cannot run her pass: it also arranges what is open and its watchers take
# the fixture window away before the click ("no window to click"). Her look is hers
# to test in the session; what belongs to the pack is the substitution and the run.
. "$(dirname "$0")/../../lib.sh"

APP=omarchybtns
FIRST="$NEST_RUNTIME/button-first"
SECOND="$NEST_RUNTIME/button-second"

open_command "$APP" alacritty --class "$APP"
settle

# Two buttons, planted through the API the pack itself uses, each writing the
# address it was handed. What this pins is the pack's side: the action runs, and
# %WINDOW% is the window's address. The action itself is a plain shell command on
# purpose -- a `hyprctl dispatch hl.dsp...` string would be testing Hyprland's Lua
# dispatch spelling, not the substitution.
rm -f "$FIRST" "$SECOND"
nest_ctl eval "if hl.plugin.hyprbars.clear_buttons then hl.plugin.hyprbars.clear_buttons() end
  hl.plugin.hyprbars.add_button({
    bg_color = \"rgba(333333ff)\", fg_color = \"rgba(ffffffff)\", size = 16, icon = \"1\",
    action = \"sh -c 'echo %WINDOW% > $FIRST'\",
  })
  hl.plugin.hyprbars.add_button({
    bg_color = \"rgba(333333ff)\", fg_color = \"rgba(ffffffff)\", size = 16, icon = \"2\",
    action = \"omarchy-hyprland-window-minimize %WINDOW%\",
  })
  " >/dev/null
settle

# Where the buttons are, from the pack's own numbers: the bar is bar_height tall,
# its buttons start at bar_padding, and each step is button_padding + size. The
# pack aligns them left (plugin:hyprbars:bar_buttons_alignment).
read -r bx by bw _ _ <<<"$(visible_geom "$APP")"
pad="$(nest_ctl getoption plugin:hyprbars:bar_padding | sed -n 's/.*int: *\([0-9]*\).*/\1/p')"
bh="$(nest_ctl getoption plugin:hyprbars:bar_height | sed -n 's/.*int: *\([0-9]*\).*/\1/p')"
size=16
step=$((size + 6))

pointer_click $((bx + pad + size / 2)) $((by - bh / 2))
settle
got="$(cat "$FIRST" 2>/dev/null || true)"
[ -n "$got" ] || fail "the first button's command never ran (no address file)"
case "$got" in
  0x*) ;;
  *) fail "the first button got '$got' where the address belongs (want 0x…)" ;;
esac

# The second button does something a person can see: Omarchy's own minimize script,
# handed the substituted address, moves the window to her special workspace. A command
# that only echoed the address proved the substitution; this proves the substitution
# reaches a program that acts on the window.
workspace_of() { nest_ctl clients -j | python3 -c "
import json, sys
for c in json.load(sys.stdin):
    if c['class'] == '$1' and c.get('mapped'):
        print(c['workspace']['name'])
        break
"; }
before_ws="$(workspace_of "$APP")"
pointer_click $((bx + pad + size / 2 + step)) $((by - bh / 2))
wait_until 5 '[ "$(workspace_of "$APP")" != "'"$before_ws"'" ]' \
  || fail "the second button did not move the window (still on '$before_ws')"
assert_eq "$(workspace_of "$APP")" "special:minimized" "the minimize button puts the window in Omarchy's special workspace"
