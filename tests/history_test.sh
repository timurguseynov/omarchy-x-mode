#!/usr/bin/env bash
# The run history is what makes "these tests do not fail on their own" a claim
# somebody can check: one green run is a run, two in a row is a probability, and a
# scenario that failed in run 41 and passed in 42 has to stay visible instead of
# being erased by the funnel's re-run.
#
# A plain shell: no nest, no compositor, a temp history file.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export X_MODE_TEST_HISTORY="$TMP/history.jsonl"
H="$HERE/history.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

# One log per run, in the shape the runner prints: a summary line and one line per
# scenario, with the slot in parentheses as a nest report has it.
write_log() { # FILE STATUS... (name=ok|FAIL|NOT RUN)
  local file="$1"
  shift
  {
    echo "== suite: ok 2  FAIL 0  WARN 0  NOT RUN 0  exit 0"
    for pair in "$@"; do
      local name="${pair%%=*}" status="${pair##*=}"
      case "$status" in
        ok) echo "  ok   $name" ;;
        FAIL) echo "  FAIL $name (slot 3)" ;;
        "NOT RUN") echo "  NOT RUN $name" ;;
      esac
    done
  } >"$file"
}

# Run 1: green. Run 2: green again. Two in a row is what the gate asks for.
write_log "$TMP/r1.log" "one=ok" "two=ok"
bash "$H" record suite "$TMP/r1.log" 0 || fail "recording a green run failed"
bash "$H" gate 2 2>/dev/null && fail "the gate passed with a single green run"
bash "$H" record suite "$TMP/r1.log" 0 || fail "recording the second run failed"
bash "$H" gate 2 >/dev/null || fail "the gate refused two green runs in a row"

# Run 3: red. The gate has to lose it, and the failing scenario has to appear in the
# quarantine together with the fact that it also passed once.
write_log "$TMP/r2.log" "one=ok" "two=FAIL"
bash "$H" record suite "$TMP/r2.log" 1 || fail "recording a red run failed"
bash "$H" gate 2 2>/dev/null && fail "the gate passed while the last run was red"
out="$(bash "$H" report)"
case "$out" in
  *"consecutive green runs: 0"*) ;;
  *) fail "the report counted consecutive greens wrong: $out" ;;
esac
case "$out" in
  *two*fail\ 1*) ;;
  *) fail "the failing scenario is not in the quarantine: $out" ;;
esac
# A scenario that only ever passed must not be in it.
case "$out" in
  *"one  "*fail*) fail "a scenario that never failed is listed as flaky: $out" ;;
esac

# Run 4: green again -- the same scenario that failed now passed. It stays visible.
write_log "$TMP/r3.log" "one=ok" "two=ok"
bash "$H" record suite "$TMP/r3.log" 0 || fail "recording the third green run failed"
out="$(bash "$H" report)"
case "$out" in
  *"two"*"fail 1 / pass 3"*) ;;
  *) fail "the quarantine does not show the fail-then-pass: $out" ;;
esac

# WARN and NOT RUN make a run not green even with exit 0: a config that threw and a
# scenario that was asked for and never reported are not a green suite.
{ echo "== suite: ok 1  FAIL 0  WARN 1  NOT RUN 1  exit 0"; echo "  ok   one"; echo "  NOT RUN three"; } >"$TMP/r4.log"
bash "$H" record suite "$TMP/r4.log" 0 || fail "recording a warn/not-run run failed"
bash "$H" gate 1 2>/dev/null && fail "the gate accepted a run with WARN and NOT RUN"

# A run started through auto.sh keeps the real output in the sibling .suite log and
# only the funnel's disposition in its own: the record has to read the first pass
# from the sibling and keep the disposition next to it, not instead of it.
{ echo "== suite: ok 1  FAIL 0  WARN 0  NOT RUN 0  exit 1"; } >"$TMP/r5.log"
{ echo "== suite: ok 0  FAIL 1  WARN 0  NOT RUN 0  exit 1"
  echo "  ok   one"
  echo "  FAIL two (slot 2)"
} >"$TMP/r5.log.suite"
sleep 1
echo "  ok   two" >>"$TMP/r5.log"
bash "$H" record suite "$TMP/r5.log" 1 || fail "recording an auto.sh run failed"
out="$(bash "$H" report)"
case "$out" in
  *"two"*"fail 2"*) ;;
  *) fail "the sibling .suite log was not read as the first pass: $out" ;;
esac

# A log with no summary line is not a run at all: the runner's own tests start runs
# against fake commands, and one of those zeros must not sit in the green count.
rm -f "$X_MODE_TEST_HISTORY"
{ echo "  ok   something"; } >"$TMP/r6.log"
bash "$H" record harness "$TMP/r6.log" unknown || fail "recording a non-run failed"
[ ! -s "$X_MODE_TEST_HISTORY" ] || fail "a log with no summary line was recorded as a run"

# No history at all is an unknown, not a pass.
rm -f "$X_MODE_TEST_HISTORY"
bash "$H" gate 2 2>/dev/null && fail "the gate passed with no history at all"

echo "  ok   run history counts greens, keeps failures visible, and refuses to guess"
