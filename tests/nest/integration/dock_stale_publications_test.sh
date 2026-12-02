#!/usr/bin/env bash
# A dead dock must not impersonate a live one.
#
# The dock publishes its column, its idea of the focused app, the open menu's rows
# and its click log into the slot's runtime directory, and nothing there is cleared
# when a dock starts. So a slot whose dock failed to come up still answered with the
# previous scenario's column (`dock column: foot`) and, worse, with a menu snapshot
# that said `ready 1` -- the test then clicked rows of a menu that did not exist and
# reported "the menu did not open", which is what hid the real cause twice.
#
# Stale publications are planted, a dock is started, and none of them may survive.
. "$(dirname "$0")/../../lib.sh"

dock_stop
mkdir -p "$DOCK_RUNTIME"
printf 'class foot\nrow 0 pin foot 10 20 100 26\nready 1\n' >"$DOCK_RUNTIME/omarchy-x-mode.dock-menu"
printf 'ghostclass\n' >"$DOCK_RUNTIME/omarchy-x-mode.dock-order"
printf 'ghostclass\n' >"$DOCK_RUNTIME/omarchy-x-mode.dock-focus"
printf '1 openMenu ghostclass\n' >"$DOCK_RUNTIME/omarchy-x-mode.dock-clicks"

dock_start
open_window foot
dock_settle

menu="$(tr '\n' ';' <"$DOCK_RUNTIME/omarchy-x-mode.dock-menu" 2>/dev/null || true)"
case "$menu" in
  *"ready 1"*) fail "a dead dock's menu snapshot survived the start: '$menu'" ;;
esac
case "$(cat "$DOCK_RUNTIME/omarchy-x-mode.dock-order" 2>/dev/null || true)" in
  *ghostclass*) fail "a dead dock's column survived the start" ;;
esac
# An absent log is the good case: the `&&` chain read it as a failure and the test
# then failed on its own fix. Only a log that still carries the dead instance's
# line is a failure.
if [ -s "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks" ] &&
  grep -q ghostclass "$DOCK_RUNTIME/omarchy-x-mode.dock-clicks"; then
  fail "a dead dock's click log survived the start: $(tr '\n' '|' <"$DOCK_RUNTIME/omarchy-x-mode.dock-clicks")"
fi

dock_stop
