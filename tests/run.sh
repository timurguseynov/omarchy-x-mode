#!/usr/bin/env bash
# x-mode test suite. Static QML lint, the pure-Lua and pure-JS units, then the
# nest scenarios. Prints ok/FAIL per step and exits non-zero on any failure.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
fail=0

if [ -f "$HERE/lint.sh" ]; then
  echo "== lint"
  bash "$HERE/lint.sh" || fail=1
fi

# The suite's own helpers: a wait that does not wait reads as a flake, so it is
# checked before the layers that lean on it.
if [ -f "$HERE/harness_test.sh" ]; then
  echo "== harness"
  bash "$HERE/harness_test.sh" || fail=1
fi

# The runtime names Lua, C++ and QML share as string literals. A rename on one side
# is silent otherwise: the writer writes a file nobody reads.
if [ -f "$HERE/interface_test.sh" ]; then
  echo "== interface"
  bash "$HERE/interface_test.sh" || fail=1
fi

# Test receipts are visible without waking the model on green, but unknown or
# failed commands must still ask for attention. Plain Node, no model or nest.
echo "== test-status"
bash "$HERE/test_status_test.sh" || fail=1
if [ -f "$HERE/history_test.sh" ]; then
  echo "== history"
  bash "$HERE/history_test.sh" || fail=1
fi

# install.sh's own steps. It is the one file that edits what the user owns, and
# the shapes it edits are Omarchy's.
if [ -f "$HERE/install_test.sh" ]; then
  echo "== install"
  bash "$HERE/install_test.sh" || fail=1
fi

# The shrink after a red nest log. No compositor: a fake runner stands in.
if [ -f "$HERE/funnel_test.sh" ]; then
  echo "== funnel"
  bash "$HERE/funnel_test.sh" || fail=1
fi

for d in unit qml nest; do
  [ -f "$HERE/$d/run.sh" ] || continue
  echo "== $d"
  bash "$HERE/$d/run.sh" || fail=1
done

[ "$fail" = 0 ] && echo "== all ok"
exit "$fail"
