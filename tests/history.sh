#!/usr/bin/env bash
# A history of runs, so "the tests are stable" is a measurement and not an opinion.
#
# Every finished run appends one line to a JSONL file outside the nest state: the
# nest state is wiped per run, and a scenario that failed in run 41 and passed in
# run 42 has to stay visible. What the record is for:
#
#   * first-pass outcomes, one per scenario, so a failure the funnel re-ran and
#     then passed is still a *failure that happened* -- the funnel disposition is
#     recorded next to the original result, not instead of it;
#   * consecutive green runs, which is the only defensible way to say a suite does
#     not fail on its own: one green run is a run, two in a row is a probability;
#   * a visible quarantine: every scenario that has ever failed and later passed,
#     with how often. It is a report, not an exclusion: nothing is removed from a
#     run or from the gate because it is on the list.
#
#   tests/history.sh report            what the history says
#   tests/history.sh gate 2            exit 0 only if the last two runs were green
#   tests/history.sh record LABEL LOG  append the run in LOG (async.sh does this)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

history_file() {
  printf '%s' "${X_MODE_TEST_HISTORY:-${XDG_STATE_HOME:-$HOME/.local/state}/x-mode-tests/history.jsonl}"
}

# One run, appended. The per-scenario lines come from the report the runner prints
# ("  ok   integration/x", "  FAIL integration/x (slot 4)", "  NOT RUN …") -- the
# same shape async.sh counts, parsed once here so the history and the receipt
# cannot disagree about what happened.
history_append() { # LABEL LOG [EXIT]
  local label="$1" log="$2" exit_code="${3:-unknown}" file
  file="$(history_file)"
  mkdir -p "$(dirname "$file")"
  python3 - "$label" "$log" "$exit_code" "$file" "${PI_SESSION_ID:-}" <<'PY'
import json, os, re, sys, time

label, log, exit_code, path, session = sys.argv[1:6]
strip = re.compile(r'\x1b\[[0-9;]*m')

def lines(p):
    try:
        return [strip.sub('', l).rstrip('\n') for l in open(p, errors='replace')]
    except OSError:
        return []

body = lines(log)
# A run started through `auto.sh` keeps the real suite output in the sibling
# `<log>.suite`: the log itself only holds the funnel's disposition, so a record
# built from it would say "1 ok" for a 205-check suite. The disposition is kept
# next to the first-pass result rather than instead of it -- a failure that was
# re-run and passed is still a failure that happened.
suite_log = log + '.suite'
if os.path.exists(suite_log):
    first, disposition = lines(suite_log), lines(log)
else:
    first, disposition = body, []

ok = fail = notrun = 0
scenarios = []
for line in first:
    # The name may contain spaces: the layer reports are lines too ("ok  qmllint
    # (missing Quickshell/qs imports warn…)"), and a pattern that demanded one word
    # silently dropped twelve of them, so the record disagreed with the receipt
    # about how many checks the run made.
    m = re.match(r'^  (ok|FAIL|NOT RUN) +(.+?)(?: +\(slot \d+\))?$', line)
    if not m:
        continue
    status, name = m.group(1), m.group(2)
    scenarios.append({'name': name, 'result': status})
    if status == 'ok':
        ok += 1
    elif status == 'FAIL':
        fail += 1
    else:
        notrun += 1
funnel = {}
for line in disposition:
    m = re.match(r'^\s+(ok|FAIL) +(\S+)$', line)
    if m:
        funnel[m.group(2)] = m.group(1)
for s in scenarios:
    if s['name'] in funnel:
        s['funnel'] = funnel[s['name']]
warn = sum(1 for raw in first if 'hyprland reported an error' in raw)
if ok + fail + notrun == 0:
    # A summary line with nothing under it is not a run: the suite log can exist
    # for a start that died before the runner printed its first scenario, and such
    # a zero must not sit in the consecutive-green count and block the gate.
    raise SystemExit(0)

if not any(l.startswith('== ') for l in body):
    # Not a run: no summary line means the command never reported one (a test of
    # the runner itself, an interrupted start). Recording it would put a zero into
    # the consecutive-green count and block the gate for reasons nobody can act on.
    raise SystemExit(0)

record = {
    'at': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
    'session': session,
    'label': label,
    'exit': exit_code,
    'ok': ok,
    'fail': fail,
    'warn': warn,
    'not_run': notrun,
    'green': exit_code == '0' and fail == 0 and warn == 0 and notrun == 0 and ok > 0,
    'scenarios': scenarios,
}
with open(path, 'a') as f:
    f.write(json.dumps(record, sort_keys=True) + '\n')
PY
}

history_report() {
  local file
  file="$(history_file)"
  if [ ! -s "$file" ]; then
    echo "no run history yet ($file)"
    return 0
  fi
  python3 - "$file" <<'PY'
import json, sys

runs = []
for line in open(sys.argv[1]):
    line = line.strip()
    if line:
        runs.append(json.loads(line))

green = 0
for r in reversed(runs):
    if not r.get('green'):
        break
    green += 1
last = runs[-1]
print('runs: %d   last: %s   %s' % (
    len(runs), last.get('at', '?'),
    'green' if last.get('green') else 'red (ok %s, FAIL %s, WARN %s, NOT RUN %s)' % (
        last.get('ok'), last.get('fail'), last.get('warn'), last.get('not_run'))))
print('consecutive green runs: %d' % green)

# Every scenario that ever failed, with the numbers that make it a report rather
# than a suspicion: how many runs it appeared in, how many first-pass failures,
# and whether it passed the last time it ran.
seen, failed = {}, {}
for r in runs:
    for s in r.get('scenarios') or []:
        name, res = s['name'], s['result']
        seen[name] = seen.get(name, 0) + 1
        if res == 'FAIL':
            failed[name] = failed.get(name, 0) + 1
quarantine = []
for name, count in sorted(failed.items(), key=lambda kv: (-kv[1], kv[0])):
    passes = seen.get(name, 0) - count
    if passes > 0:
        quarantine.append((name, count, passes))
if quarantine:
    print('quarantine (failed at least once, passed at least once; not excluded):')
    for name, count, passes in quarantine:
        print('  %-58s fail %d / pass %d' % (name, count, passes))
else:
    print('quarantine: empty')
PY
}

# The gate: the last N runs have to be green. Two is the useful number -- one green
# run says the suite can pass, two in a row says it does not fail on its own.
history_gate() { # [N]
  local want="${1:-2}" file
  file="$(history_file)"
  if [ ! -s "$file" ]; then
    echo "no run history yet ($file): cannot say the suite is stable" >&2
    return 2
  fi
  python3 - "$file" "$want" <<'PY'
import json, sys

runs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
want = int(sys.argv[2])
tail = runs[-want:]
if len(tail) < want:
    print('%d run(s) of history, need %d' % (len(tail), want), file=sys.stderr)
    raise SystemExit(2)
for i, r in enumerate(tail, start=len(runs) - len(tail) + 1):
    if not r.get('green'):
        print('run %d (%s) was not green: ok %s, FAIL %s, WARN %s, NOT RUN %s' % (
            i, r.get('at', '?'), r.get('ok'), r.get('fail'), r.get('warn'), r.get('not_run')),
            file=sys.stderr)
        raise SystemExit(1)
print('last %d run(s) green' % want)
PY
}

case "${1:-}" in
  record)
    history_append "${2:?label}" "${3:?log}" "${4:-unknown}"
    ;;
  report)
    history_report
    ;;
  gate)
    history_gate "${2:-2}"
    ;;
  *)
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
