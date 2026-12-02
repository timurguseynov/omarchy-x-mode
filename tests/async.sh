#!/usr/bin/env bash
# Start a test run in the background, and check on it later. For an agent session:
# a tool call that waits for a run gets killed part-way, which reads as a hang and
# wastes the run, and the suite takes minutes. So the run is detached, its output
# goes to one known log per label, and the check is a short command.
#
#   tests/async.sh run suite bash tests/run.sh
#   tests/async.sh run keys  bash tests/nest/run.sh key_pin digit_tabs
#   tests/async.sh status keys
#   tests/async.sh history        every run so far, and what "stable" is worth
#   tests/async.sh gate 2         the last two runs were green (else nonzero)
#
# The nest runs get the sanctioned NEST_JOBS=5 NEST_WORKSPACE=5. Nothing here
# changes how a run behaves; it only decides who waits for it.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SELF="$HERE/$(basename "$0")"
LOG_DIR="${XDG_RUNTIME_DIR:-/tmp}"

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

# The machine the run is about to use, as one line. Five nests need memory and
# CPU, and a run that starts on a box someone else is using fails scenarios that
# are fine -- three runs this week were spent on exactly that. Recording the
# conditions is what lets a red report be read as "the box" or "the code"; the
# multiplier below lets the same scenarios wait longer instead of failing.
conditions_line() {
  local avail load1 cpus slow
  avail="$(awk '/^MemAvailable:/ { printf "%.1fG", $2 / 1048576 }' /proc/meminfo)"
  load1="$(awk '{print $1}' /proc/loadavg)"
  cpus="$(nproc)"
  slow="$(slow_factor "$load1" "$avail" "$cpus")"
  printf 'conditions: memory %s, load %s, %s cpus%s\n' "$avail" "$load1" "$cpus" \
    "$([ "$slow" = 1 ] && echo "" || echo ", waits x$slow")"
}

# How much longer to wait, from what the machine looks like. A box with a VM on
# it, or one that is still busy with something else, doubles every wait cap: the
# scenarios then take longer instead of losing to a pause that a quiet machine
# would have met.
slow_factor() { # LOAD1 AVAIL CPUS
  local load1="$1" avail="$2" cpus="$3"
  if [ "${NEST_SLOW:-}" != "" ]; then
    echo "$NEST_SLOW"
  elif awk -v l="$load1" -v c="$cpus" 'BEGIN { exit !(l > c) }' ||
    ! awk -v a="${avail%G}" 'BEGIN { exit !(a >= 4) }'; then
    echo 2
  else
    echo 1
  fi
}

# One place that says how a run is doing, so `status` and the status file a
# finished run leaves behind cannot disagree.
status_text() { # LABEL LOG
  local label="$1" log="$2" pid state
  pid="$(cat "$log.pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    state="running"
  elif grep -qaE "^== (all ok|nest ok|nest failed)" "$log"; then
    state="finished"
  else
    state="done, no summary line"
  fi
  printf '%s: %s\n' "$label" "$state"
  # A later green nest cannot hide an earlier failed unit layer. The detached
  # command wrapper records its real exit; older or interrupted runs stay unknown.
  if [ -f "$log.exit" ]; then
    printf 'exit: %s\n' "$(cat "$log.exit")"
  else
    printf 'exit: unknown\n'
  fi
  if grep -qaE "^== " "$log"; then
    grep -aE "^== " "$log" | tail -2
  else
    tail -3 "$log"
  fi
  # Counted from the report lines, not by grep over the whole log: a scenario name
  # or a test's own output can contain the word FAIL, and a line with "(slot N)" has
  # to be parsed like any other.
  python3 - "$log" <<'PY'
import re, sys

strip = re.compile(r'\x1b\[[0-9;]*m')
ok = failures = warn = notrun = 0
names = []
for raw in open(sys.argv[1], errors='replace'):
    line = strip.sub('', raw).rstrip('\n')
    m = re.match(r'^  (ok|FAIL|NOT RUN) +(\S+)(?: +\(slot \d+\))?$', line)
    if m:
        status, name = m.group(1), m.group(2)
        if status == 'ok':
            ok += 1
        elif status == 'FAIL':
            failures += 1
            names.append(name)
        else:
            notrun += 1
    elif 'hyprland reported an error' in line:
        warn += 1
print('ok: %d  FAIL: %d  WARN: %d  NOT RUN: %d' % (ok, failures, warn, notrun))
for name in names:
    print('  ' + name)
PY
  grep -a "hyprland reported an error" "$log" | head -5
  # Hyprland's own errors: a parse that died and a Lua callback that threw. They
  # are not scenario failures, and they are not visible anywhere else -- the run
  # can be green while the pack's config threw halfway.
  grep -a "hyprland reported an error" "$log" | head -5
  # Scenarios the run was asked for and never reported: a slot whose nest would
  # not come up. Those make the run red, and they are named here so a run that ran
  # less than it was asked to cannot read as finished.
  grep -a "NOT RUN" "$log" | head -5
}

case "${1:-}" in
  run)
    label="${2:-}" && shift 2 || true
    if [ -z "$label" ] || [ $# -eq 0 ]; then
      usage
      exit 2
    fi
    # One run owns the test runtime. Two runs share tests/.nest/queue and the
    # slot directories: they take each other's scenarios, both start nests in the
    # same slot and the second one's nests fail to come up -- a run that reported
    # NOT RUN for a third of the suite, which reads as "the code is broken".
    # A live owner is a run in any stage, the funnel included, so the check is the
    # process, not a label.
    owner="$LOG_DIR/xmode-test.owner"
    if [ -f "$owner" ]; then
      owner_pid="$(cat "$owner" 2>/dev/null || true)"
      if [ -n "$owner_pid" ] && kill -0 "$owner_pid" 2>/dev/null; then
        printf 'a run is already going (pid %s, log %s): wait for its receipt\n' \
          "$owner_pid" "$(cat "$LOG_DIR/xmode-test.owner.log" 2>/dev/null || echo '?')" >&2
        exit 2
      fi
    fi
    log="$LOG_DIR/xmode-test-$label.log"
    : > "$log"
    # Read before the nests start: measured when the run ends, this would report
    # the teardown's load and read as a loaded box that never was.
    conditions_line > "$log.conditions"
    rm -f "$log.status" "$log.status.tmp" "$log.exit"
    # Both the run and its report are detached into sessions of their own. A
    # tool call that starts a run can be aborted, and a background child of that
    # shell would die with it: the run (nohup) used to survive while the status
    # writer did not, so a finished run reported nothing. `setsid -w` keeps the
    # wrapper alive for as long as the command, which is the pid the watcher
    # waits on.
    nohup setsid -w env NEST_JOBS=5 NEST_WORKSPACE=5 \
      NEST_SLOW="$(slow_factor "$(awk '{print $1}' /proc/loadavg)" \
        "$(awk '/^MemAvailable:/ { printf "%.1fG", $2 / 1048576 }' /proc/meminfo)" "$(nproc)")" \
      bash -c '
        log="$1"; shift
        export XMODE_TEST_LOG="$log"
        "$@"
        rc=$?
        printf "%s\n" "$rc" > "$log.exit"
        exit "$rc"
      ' xmode-test "$log" "$@" > "$log" 2>&1 &
    echo "$!" > "$log.pid"
    # The owner is the detached run itself, not this shell: `run` returns as soon as
    # it has started the run, and a pid that is already gone guards nothing.
    printf '%s\n' "$(cat "$log.pid")" > "$owner"
    printf '%s\n' "$log" > "$LOG_DIR/xmode-test.owner.log"
    nohup setsid -w "$SELF" watch "$label" "$log" >/dev/null 2>&1 &
    printf 'started %s (pid %s) -> %s\n' "$label" "$(cat "$log.pid")" "$log"
    ;;
  watch) # internal: wait for a run and write its status file (used by `run`)
    label="${2:-}"
    log="${3:-}"
    pid="$(cat "$log.pid" 2>/dev/null || true)"
    if [ -n "$pid" ]; then
      while kill -0 "$pid" 2>/dev/null; do sleep 2; done
    fi
    # The run reports itself when it ends: `<log>.status` with the same text
    # `status` prints, plus the log path. A pi session that started the run
    # has PI_SESSION_ID in the environment (the bash tool injects it); that
    # line is how .pi/extensions/test-status.ts tells this session's run from
    # Goose's, or another pi session's, and only then turns it into a message.
    {
      if [ -n "${PI_SESSION_ID:-}" ]; then
        printf 'session: %s\n' "$PI_SESSION_ID"
      fi
      printf 'log: %s\n' "$log"
      status_text "$label" "$log"
      # The machine the run *started* on, kept with the verdict: a red that began
      # on a box someone else was using is not evidence about the code.
      cat "$log.conditions" 2>/dev/null || true
    } > "$log.status.tmp"
    # Publish only a whole receipt: a watcher must not wake on its prefix and
    # then again on the final counts. The sibling rename is atomic.
    mv -f "$log.status.tmp" "$log.status"
    # The run is over: release the runtime for the next one. A stale owner would
    # refuse every later run until a reboot.
    rm -f "$LOG_DIR/xmode-test.owner" "$LOG_DIR/xmode-test.owner.log"
    # One line per finished run, outside the nest state (which is wiped per run):
    # the funnel re-runs a failed name and reports `ok`, and that disposition must
    # not erase the fact that the first pass failed.
    bash "$HERE/history.sh" record "$label" "$log" "$(cat "$log.exit" 2>/dev/null || echo unknown)" >/dev/null 2>&1 || true
    ;;
  history)
    exec bash "$HERE/history.sh" report
    ;;
  gate)
    exec bash "$HERE/history.sh" gate "${2:-2}"
    ;;
  status)
    label="${2:-}"
    if [ -z "$label" ]; then
      usage
      exit 2
    fi
    log="$LOG_DIR/xmode-test-$label.log"
    if [ ! -f "$log" ]; then
      echo "no run logged for '$label' ($log)"
      exit 2
    fi
    status_text "$label" "$log"
    ;;
  *)
    usage
    exit 2
    ;;
esac
