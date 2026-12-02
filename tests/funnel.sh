#!/usr/bin/env bash
# Shrink a finished nest log the way the agent used to do by hand.
#
#   bash tests/funnel.sh /run/user/1000/xmode-test-suite.log
#
# The suite itself still runs every scenario once. This reads that log and re-runs
# every FAIL name **once, in a nest of its own**, five at a time. Isolation is the
# point of the stage -- a name that failed in the full run because of a neighbour
# passes alone, a name that failed on its own fails again -- so there is no grouped
# pass in front of it: that was a second re-run of the same names for a signal the
# isolated pass already gives. The receipt printed here is only the final
# disposition, so a failure that later passed is not counted twice.
# The original log is not rewritten. Stage output is kept beside this run.
# A source that failed without a scenario FAIL line is left red: nothing is
# re-run and it is not reported as nest ok. NOT RUN is re-run, but only an ok
# line clears a name. A Hyprland warning is copied through and keeps the run red.
# FUNNEL_RUNNER replaces tests/nest/run.sh in the shrink test.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
log="${1:-}"
[ -n "$log" ] && [ -f "$log" ] || { echo "usage: tests/funnel.sh <finished-log>" >&2; exit 2; }
grep -qaE '^== ' "$log" || { echo "log has no finished summary: $log" >&2; exit 2; }

export NEST_JOBS=5 NEST_WORKSPACE=5
stage="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/xmode-funnel.XXXXXX")"
printf 'funnel from: %s\n' "$log"
printf 'funnel stages: %s\n' "$stage"

mapfile -t parsed < <(python3 - "$log" <<'PY'
import re, sys
strip = re.compile(r'\x1b\[[0-9;]*m')
fail = re.compile(r'^  FAIL +(\S+)(?: +\(slot \d+\))?$')
missing = re.compile(r'^  NOT RUN +(\S+)(?: +\(slot \d+\))?$')
seen, warns = [], []
summary = ''
for raw in open(sys.argv[1], errors='replace'):
    line = strip.sub('', raw).rstrip('\n')
    if line.startswith('== '):
        summary = line
    hit = fail.match(line) or missing.match(line)
    if hit and hit.group(1) not in seen:
        if not re.fullmatch(r'[A-Za-z0-9_./-]+', hit.group(1)):
            raise SystemExit('unsafe scenario name: ' + hit.group(1))
        seen.append(hit.group(1))
        print(('FAIL' if fail.match(line) else 'NOTRUN') + '\t' + hit.group(1))
    elif 'hyprland reported an error' in line:
        warns.append(line)
        print('WARN\t' + line)
if summary in ('== all ok', '== nest ok') and not seen and not warns:
    print('CLEAN')
PY
) || exit 2
names=()
warnings=()
clean=0
for row in "${parsed[@]}"; do
  kind="${row%%$'\t'*}"
  rest="${row#*$'\t'}"
  case "$kind" in
    FAIL|NOTRUN) names+=("$rest") ;;
    WARN) warnings+=("$rest") ;;
    CLEAN) clean=1 ;;
  esac
done

if [ "${#names[@]}" -eq 0 ]; then
  if [ "$clean" -eq 1 ]; then
    echo "  ok   no_failed_scenarios"
    echo "== nest ok"
    exit 0
  fi
  printf 'funnel: source failed without a scenario line to re-run\n'
  printf '%s\n' "${warnings[@]}"
  echo "== nest failed"
  exit 1
fi

run_names() { # outfile name...
  local out="$1"
  shift
  if [ -n "${FUNNEL_RUNNER:-}" ]; then
    "$FUNNEL_RUNNER" "$@" >"$out" 2>&1
  else
    bash "$HERE/nest/run.sh" "$@" >"$out" 2>&1
  fi
}

# The nest runner paints ok/FAIL/NOT RUN. The codes are not part of the verdict.
passed() {
  python3 - "$1" "$2" <<'PY'
import re, sys
name, path = sys.argv[1], sys.argv[2]
strip = re.compile(r'\x1b\[[0-9;]*m')
pat = re.compile(r'^  ok +' + re.escape(name) + r'( |$)')
try:
    lines = open(path, errors='replace')
except FileNotFoundError:
    raise SystemExit(1)
for raw in lines:
    if pat.match(strip.sub('', raw).rstrip('\n')):
        raise SystemExit(0)
raise SystemExit(1)
PY
}
declare -A left

# One pass, five at a time, each scenario in a runner of its own with its own slot
# range (`NEST_SLOT_BASE`): without that, five runners would all start their slots
# at 0 and share /tmp/xmn-0.
todo=("${names[@]}")
while [ "${#todo[@]}" -gt 0 ]; do
  chunk=("${todo[@]:0:5}")
  todo=("${todo[@]:5}")
  pids=()
  for i in "${!chunk[@]}"; do
    name="${chunk[$i]}"
    printf 'funnel solo: %s\n' "$name"
    out="$stage/solo-${name//\//_}"
    NEST_SLOT_BASE=$((i * 5)) run_names "$out" "$name" >/dev/null 2>&1 &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || true
  done
  for name in "${chunk[@]}"; do
    out="$stage/solo-${name//\//_}"
    if passed "$name" "$out"; then
      unset "left[$name]"
    else
      left["$name"]=1
    fi
  done
done

red=0
for name in "${names[@]}"; do
  if [ -n "${left[$name]:-}" ]; then
    printf '  FAIL %s\n' "$name"
    red=1
  else
    printf '  ok   %s\n' "$name"
  fi
done
if [ "${#warnings[@]}" -gt 0 ]; then
  printf '%s\n' "${warnings[@]}"
  red=1
fi
if [ "$red" -eq 0 ]; then
  echo "== nest ok"
  exit 0
fi
echo "== nest failed"
exit 1
