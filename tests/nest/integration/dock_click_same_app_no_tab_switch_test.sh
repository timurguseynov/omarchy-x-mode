#!/usr/bin/env bash
# Regression: clicking the icon of the app that is already focused on the
# workspace being viewed retargeted a group member, which switched tabs. The
# click has to be a no-op for a group the user is already looking at.
. "$(dirname "$0")/../../lib.sh"

dock_start
open_window foot
open_window foot 2
dock_settle
assert_eq "$(group_size foot)" 2 "two windows share the group"

nest_ctl dispatch "hl.dsp.focus({ window = 'class:foot' })" >/dev/null
# What the click handler compares against is the dock's own idea of the focused
# app, and that arrives with its client snapshot -- not with the dispatch. A fixed
# pause was the barrier that hid the gap: the click then went out with `active=`
# (nothing), the dock's "already active" branch was skipped, and the scenario read
# "clicking the focused app's icon switched tabs".
dock_wait_focus foot || fail "the dock never learned that foot is focused"
before="$(active_tab_index foot)"

point="$(dock_icon_point foot)" || fail "no dock point for foot (column: '$(dock_order)')"
read -r px py <<<"$point"
pointer_click "$px" "$py"
settle

assert_eq "$(active_tab_index foot)" "$before" "clicking the focused app's icon must not switch tabs"
assert_eq "$(active_class)" foot "the group stays focused"

dock_stop
