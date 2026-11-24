#!/usr/bin/env bash
# The plugin's runtime flag and the user's on/off choice are two different things,
# and they were written into one file: hyprbars/main.cpp writeXModeFiles() wrote
# the runtime line *and* ~/.local/state/omarchy-x-mode/enabled, the file the bar
# toggle owns and the config reads at load (x_mode_wanted). So any call made from
# the compositor -- the pack's own off path, a test, a person probing -- flipped
# the user's persisted choice, and the next load started with the desktop off
# nobody asked for.
#
# Runtime state is the plugin's. `enabled` is the user's, and only the toggle
# writes it. This scenario is that boundary, in both directions.
. "$(dirname "$0")/../../lib.sh"

PERSIST="$NEST_STATE/home/.local/state/omarchy-x-mode/enabled"
RUNTIME="$NEST_RUNTIME/omarchy-x-mode.state"

runtime() { tr -d '\n' < "$RUNTIME" 2>/dev/null; }
persisted() { tr -d '\n' < "$PERSIST" 2>/dev/null; }

diagnose() {
  echo "  diag: runtime='$(runtime)' persisted='$(persisted)'" >&2
  ls -l "$RUNTIME" "$PERSIST" 2>&1 | sed 's/^/  diag: /' >&2
}

check() { # GOT WANT MESSAGE
  [ "$1" = "$2" ] || { diagnose; fail "$3 (got '$1', want '$2')"; }
}

flag() { # on|off
  nest_ctl eval "hl.plugin.hyprbars.x_mode($1)" >/dev/null
  settle
}

mkdir -p "$(dirname "$PERSIST")"
printf 'on\n' >"$PERSIST"
settle

# Runtime off: the line the shell reads says off, the user's choice stays on.
flag false
check "$(runtime)" off "a runtime off writes the runtime line"
check "$(persisted)" on "a runtime off must not rewrite the user's choice"

# Runtime on: the same boundary the other way.
flag true
check "$(runtime)" on "a runtime on writes the runtime line back"
check "$(persisted)" on "a runtime on must not rewrite the user's choice either"

# And with the user off, a runtime on must not switch the desktop on behind them.
printf 'off\n' >"$PERSIST"
settle
flag true
check "$(persisted)" off "the plugin never writes the user's file, in either direction"
