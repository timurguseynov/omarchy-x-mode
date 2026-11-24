#!/usr/bin/env bash
# Clicking a dock icon focuses and raises that app. The icon is found by class:
# the column's order is the dock's (pinned first, then what it remembers), not
# the order this scenario opened its windows in.
. "$(dirname "$0")/../../lib.sh"

dock_start
open_window foot
open_window kitty
dock_settle

nest_ctl dispatch "hl.dsp.focus({ window = 'class:foot' })" >/dev/null
sleep 0.3
assert_eq "$(active_class)" foot "foot is focused to begin with"

point="$(dock_icon_point kitty)" || fail "no dock point for kitty (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py"
# Wait for the thing, not for a fixed pause: under five nests the dock's dispatch
# can take longer than a settle, and asserting on the pause reported a lost click
# that had only not landed yet.
wait_until 5 '[ "$(active_class)" = kitty ]' || fail "clicking an icon did not focus that app (got $(active_class))"
assert_eq "$(active_class)" kitty "clicking an icon focuses that app"
assert_eq "$(topmost)" kitty "clicking an icon raises that app"

dock_stop
