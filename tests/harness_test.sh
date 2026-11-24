#!/usr/bin/env bash
# The wait helpers have to actually wait.
#
# A condition handed in as text -- the documented form -- has to be evaluated on
# every poll. `wait_until 5 [ "$(f)" = 1 ]` is the trap: the caller's shell expands
# the substitution once, before the first check, so the wait is a single check, and
# a compositor step that took a moment longer looks like a flake instead of a wait
# that ran out. Functions and quoted text both evaluate per poll; this pins that,
# and that a condition which never holds still gives up on time.
#
# A plain shell: it sources lib.sh for the helpers and needs no nest.
. "$(dirname "$0")/lib.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
MARK="$TMP/mark"

# Something that arrives late, the way a compositor step does.
( sleep 0.6; : > "$MARK" ) &
writer=$!

wait_until 3 '[ -e "$MARK" ]' || { kill "$writer" 2>/dev/null; fail "wait_until did not wait for a file that appeared after 0.6s"; }
wait "$writer" 2>/dev/null || true

# The same thing with a function, which is the shorter spelling scenarios use.
late() { [ -e "$MARK" ]; }
wait_until 3 late || fail "wait_until did not wait for a function condition that became true"

# A condition that never holds must fail, and only after the time it was asked for.
start=$(date +%s%N)
if wait_until 1 '[ -e "$TMP/never" ]'; then
  fail "wait_until reported success for a condition that never holds"
fi
elapsed_ms=$(( ($(date +%s%N) - start) / 1000000 ))
[ "$elapsed_ms" -ge 900 ] || fail "wait_until gave up after ${elapsed_ms}ms instead of the second it was asked for"

echo "  ok   wait_until re-evaluates its condition, and gives up on time"

# A machine someone else is using is what makes a green suite red: the same
# waits have to stretch instead. NEST_SLOW is the multiplier async.sh sets from
# the machine's own numbers, so the harness has to honour it.
start=$(date +%s%N)
if NEST_SLOW=2 wait_until 1 '[ -e "$TMP/never" ]'; then
  fail "wait_until reported success for a condition that never holds under NEST_SLOW"
fi
scaled_ms=$(( ($(date +%s%N) - start) / 1000000 ))
[ "$scaled_ms" -ge 1800 ] || fail "NEST_SLOW=2 did not stretch a 1s wait (${scaled_ms}ms)"

echo "  ok   NEST_SLOW stretches the wait caps"

# A finished run's status file names the pi session that started it, so another
# agent (Goose, a second pi session) does not wake up for it. A run with no
# session id -- a terminal, Goose -- stays unstamped, and a watcher that only
# accepts its own id ignores that file.
ASYNC="$TESTS_DIR/async.sh"
LOG="$TMP/xmode-test-harness.log"
printf '%s\n' '== nest ok' > "$LOG"
printf '%s\n' none > "$LOG.pid"

PI_SESSION_ID=pi-session-one bash "$ASYNC" watch harness "$LOG"
assert_eq "$(head -n1 "$LOG.status")" "session: pi-session-one" \
  "a run started from a pi session stamps the status file with that session"
grep -q '^log: ' "$LOG.status" || fail "the stamped status file still has the log path"

unset PI_SESSION_ID
bash "$ASYNC" watch harness "$LOG"
assert_eq "$(head -n1 "$LOG.status" | grep -c '^session: ')" 0 \
  "a run with no session id does not stamp the status file"
grep -q '^log: ' "$LOG.status" || fail "an unstamped status file still has the log path"

echo "  ok   async.sh stamps a status file only when a pi session started the run"

# The installer must never write over, or delete, a .so Hyprland has loaded.
# Hyprland maps the plugin into its own address space and runs its code in place,
# so the file has to be gone from the compositor's memory before it is touched:
# a plain `./uninstall.sh && ./install.sh` used to delete the loaded .so with the
# pack's Lua still calling into it, and the next focus change segfaulted the
# compositor and took the whole session down (coredump 1419, 2026-10-24).
#
# Checked by reading the scripts, not by running them: the failure is a dead
# compositor, and an assertion cannot outlive it. What is pinned is the order
# the incident broke -- unwire, reload, unload, then copy or remove.
INSTALL="$REPO_DIR/install.sh"
BUILD="$REPO_DIR/hyprbars/build.sh"

# build.sh produces the artifact in the repo; only install.sh places it, and it
# never names the installed directory or $HOME.
if grep -qE '^[^#]*(DEST=|\$\{?HOME)' "$BUILD"; then
  fail "hyprbars/build.sh writes into the installed plugin directory: it would write over a loaded .so"
fi
grep -qE '^\s*install -m644 .*hyprbars\.so.*"\$HYPRBARS_SO" ' "$INSTALL" \
  || fail "install.sh no longer copies the plugin into place"
# A second file that is swapped in at the next login never gets loaded into the
# session that just installed. The loaded plugin is released, then the same path
# is written. Deleting a leftover from an older install is not staging one.
if grep -qE 'install .*"\$HYPRBARS_SO\.new"' "$INSTALL"; then
  fail "install.sh still stages the plugin as .new instead of unloading it"
fi
if grep -q 'windows_open' "$INSTALL"; then
  fail "install.sh still skips the unload while windows are open"
fi

line_of() { # PATTERN FILE
  grep -nE -- "$1" "$2" | head -n1 | cut -d: -f1
}

# Install releases the plugin in one call: unwire, reload, bars off, unload.
# Uninstall has to tile in between the reload and the unload, so those two
# halves are their own functions and release_hyprbars is just both, in order.
unwire_block="$TMP/unwire_pack.sh"
sed -n '/^unwire_pack() {/,/^}/p' "$INSTALL" > "$unwire_block"
unwire=$(line_of 'sentinel_remove "\$HYPR/hyprland\.lua"' "$unwire_block")
reload=$(line_of 'hyprctl reload' "$unwire_block")
[ -n "$unwire" ] && [ -n "$reload" ] || fail "unwire_pack lost a step"
[ "$unwire" -lt "$reload" ] || fail "unwire_pack reloads before it unwires the pack"

unload_block="$TMP/unload_hyprbars.sh"
sed -n '/^unload_hyprbars() {/,/^}/p' "$INSTALL" > "$unload_block"
bars=$(line_of 'hyprbars = \{ enabled = false \}' "$unload_block")
unload=$(line_of 'hyprctl plugin unload "\$HYPRBARS_SO"' "$unload_block")
[ -n "$bars" ] && [ -n "$unload" ] || fail "unload_hyprbars lost a step"
[ "$bars" -lt "$unload" ] || fail "unload_hyprbars unloads hyprbars while its bars are still on the windows"
# plugin list only prints the name. Omarchy's titlebars.so is also "hyprbars",
# so an install that only unloads the pack path stops and never wires the pack.
grep -q 'mapped_hyprbars' "$unload_block" || fail "unload_hyprbars does not unload a hyprbars that is mapped under another path"

release_block="$TMP/release_hyprbars.sh"
sed -n '/^release_hyprbars() {/,/^}/p' "$INSTALL" > "$release_block"
rel_unwire=$(line_of 'unwire_pack' "$release_block")
rel_unload=$(line_of 'unload_hyprbars' "$release_block")
[ -n "$rel_unwire" ] && [ -n "$rel_unload" ] || fail "release_hyprbars no longer unwires then unloads"
[ "$rel_unwire" -lt "$rel_unload" ] || fail "release_hyprbars unloads before the pack's Lua is gone"

# A terminal left open across a logout keeps the previous compositor's
# signature. hyprctl then talks to a dead socket, the plugin looks unloaded,
# and the script deletes the .so the live session still has mapped. The
# signature is corrected before any hyprctl, and the shell restart inherits it
# instead of waiting out its deadline against a compositor that is not there.
fix_block="$TMP/fix_hypr_instance.sh"
sed -n '/^fix_hypr_instance() {/,/^}/p' "$INSTALL" > "$fix_block"
grep -q '\.socket\.sock' "$fix_block" || fail "fix_hypr_instance does not check that the signature's socket exists"
grep -q 'HYPRLAND_INSTANCE_SIGNATURE' "$fix_block" || fail "fix_hypr_instance does not retarget the signature"

uninstall_block="$TMP/do_uninstall.sh"
sed -n '/^do_uninstall() {/,/^}/p' "$INSTALL" > "$uninstall_block"
fix_u=$(line_of 'fix_hypr_instance' "$uninstall_block")
unwire_u=$(line_of 'unwire_pack' "$uninstall_block")
restore_u=$(line_of 'restoring window state' "$uninstall_block")
unload_u=$(line_of 'unload_hyprbars' "$uninstall_block")
shells=$(line_of 'plugin_remove "\$id"' "$uninstall_block")
for v in fix_u unwire_u restore_u unload_u shells; do
  [ -n "${!v}" ] || fail "do_uninstall lost its $v step"
done
# Tiling after the unload is what hung: float-disable walks the decorations of
# a plugin that is already gone, and that hyprctl dispatch never returns.
[ "$fix_u" -lt "$unwire_u" ] || fail "do_uninstall talks to Hyprland before correcting a dead signature"
[ "$unwire_u" -lt "$restore_u" ] || fail "do_uninstall tiles windows before the pack's Lua is gone, so the float rule puts them straight back"
[ "$restore_u" -lt "$unload_u" ] || fail "do_uninstall unloads hyprbars before the windows are tiled"
[ "$unload_u" -lt "$shells" ] || fail "do_uninstall removes the shell plugins before hyprbars is unloaded"

install_block="$TMP/do_install.sh"
sed -n '/^do_install() {/,/^}/p' "$INSTALL" > "$install_block"
fix_i=$(line_of 'fix_hypr_instance' "$install_block")
release_i=$(line_of 'release_hyprbars' "$install_block")
[ -n "$fix_i" ] || fail "do_install does not correct a dead Hyprland signature"
[ "$fix_i" -lt "$release_i" ] || fail "do_install releases the plugin before correcting a dead signature"
copy=$(line_of 'install -m644 .*"\$HYPRBARS_SO" ' "$install_block")
[ -n "$release_i" ] || fail "do_install no longer releases the old plugin"
[ -n "$copy" ] || fail "do_install no longer copies the plugin into place"
[ "$release_i" -lt "$copy" ] || fail "do_install copies the plugin over a loaded .so"

echo "  ok   the installer unloads the plugin before it copies or removes the .so"

# --- the coordinate helpers --------------------------------------------------
#
# The dock publishes its column when the list changes, so a scenario that reads it
# immediately after a right click can look at the previous one. The old
# dock_icon_index() answered "not there" with an empty line and status 1; the
# caller passed that empty value into dock_icon_point(), which interpolated it into
# python and died with `SyntaxError: invalid syntax` -- a broken test, not a broken
# observation, and the reason a full run could go red on dock_menu_pin.
#
# Three contracts, no nest: no empty answer, a wait for a class that is published
# late, and a named refusal when it never comes.
export DOCK_RUNTIME="$TMP/dock-rt"
mkdir -p "$DOCK_RUNTIME"
ORDER="$DOCK_RUNTIME/omarchy-x-mode.dock-order"
DOCK_ICON_WAIT=6

# An empty column is a refusal with the column in the message, not index 0.
err="$TMP/err"
if got="$(dock_icon_index foot 2>"$err")"; then
  fail "dock_icon_index answered '$got' for a class the column does not have"
fi
[ -z "$got" ] || fail "dock_icon_index printed '$got' for a missing class"
grep -q "no 'foot'" "$err" || fail "dock_icon_index did not name the class it could not find (stderr: $(cat "$err"))"

# A class published a moment later is waited for, not missed.
( sleep 0.3; printf 'org.quickshell\nfoot\n' >"$ORDER" ) &
late_writer=$!
got="$(dock_icon_index foot)" || { kill "$late_writer" 2>/dev/null; fail "dock_icon_index gave up on a class that was published 0.3s later"; }
wait "$late_writer" 2>/dev/null || true
[ "$got" = 1 ] || fail "dock_icon_index answered '$got' for foot at index 1"

# An index is passed through untouched: the layout scenario asks for a position.
[ "$(dock_icon_index 0)" = 0 ] || fail "dock_icon_index no longer passes an index through"
[ "$(dock_icon_index 3)" = 3 ] || fail "dock_icon_index mangles a bare index"

# And the point itself never dies inside python: a dock layer that is not there is
# a named refusal too.
dock_layer_box() { return 1; }
if got="$(dock_icon_point 0 2>"$err")"; then
  fail "dock_icon_point answered '$got' with no dock layer"
fi
grep -q "not 'x y w h'" "$err" || fail "dock_icon_point did not say the dock layer was missing (stderr: $(cat "$err"))"

echo "  ok   the dock coordinate helpers wait for a class and refuse with a reason"

# A dock layer that never holds still is a refusal, not a point. The stability loop
# in dock_icon_point exists because a card that is still resizing gives a click that
# lands off the icon; a helper that answered with the last box it saw would make the
# race it was written against look like a synchronised read.
NEST_STATE="$TMP/nest-state"
mkdir -p "$NEST_STATE"
count="$TMP/boxes-read"
printf '0\n' >"$count"
dock_box() { # two valid boxes, alternating, so every read is a number and none repeats
  local n
  n="$(cat "$count")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$count"
  if [ $((n % 2)) -eq 1 ]; then
    printf '100 200 40 72\n'
  else
    printf '100 200 40 79\n'
  fi
}
DOCK_ICON_WAIT=3
if got="$(dock_icon_point 0 2>"$err")"; then
  fail "dock_icon_point answered '$got' while the dock layer kept changing"
fi
[ -z "$got" ] || fail "dock_icon_point printed '$got' for an unstable dock layer"
grep -q "never held still" "$err" || fail "dock_icon_point did not name an unstable dock layer (stderr: $(cat "$err"))"

echo "  ok   a dock layer that never holds still is a refusal, not a point"
