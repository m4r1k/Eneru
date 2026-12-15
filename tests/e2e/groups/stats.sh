#!/usr/bin/env bash
#
# E2E group: stats
#
# Auto-extracted from .github/workflows/e2e.yml. Tests in this
# group run sequentially; each test body is wrapped in a subshell
# so cd / env changes do NOT leak between tests (the original
# workflow had per-step shell isolation -- we preserve it here).
# Each group runs as a separate parallel matrix job (see
# .github/workflows/e2e.yml).

set -euo pipefail

: "${E2E_DIR:=tests/e2e}"
# Always work with an absolute path so a test that `cd`s elsewhere
# and then references $E2E_DIR/... still resolves correctly. Without
# this, `tests/e2e` would be re-resolved relative to the new cwd.
E2E_DIR="$(cd "$E2E_DIR" && pwd)"
export E2E_DIR

# ISS-052: assert a daemon run exited cleanly (0) or via `timeout` (124),
# never a crash. This replaces the old `|| true` on the stats daemon runs,
# which masked ANY exit code -- the exact pattern single-ups-core.sh:38-52
# documents as having previously hidden crashes. Best-effort cleanup/diagnostic
# commands (ls/tail/kill/wait) legitimately keep `|| true`.
# Usage: assert_daemon_exit <rc> <logfile>
assert_daemon_exit() {
  local rc="$1" log="$2"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then
    echo "FAIL: eneru exited with code $rc (expected 0=clean exit-after-shutdown or 124=timeout)"
    tail -30 "$log" 2>/dev/null || true
    exit 1
  fi
}

# Shared E2E helpers (apply_scenario: poll-until-applied scenario swaps).
. "$E2E_DIR/groups/lib.sh"

# ======================================================================
# Test 28: SQLite stats persistence
# ======================================================================
(
echo ""
echo ">>> Running: Test 28: SQLite stats persistence"

echo "=== Test 28: SQLite stats persistence ==="
rm -rf /tmp/eneru-e2e-stats /tmp/eneru-e2e-stats-*
mkdir -p /tmp/eneru-e2e-stats

apply_scenario online-charging

# Pre-check: NUT must answer for TestUPS@localhost:3493 before we
# start the daemon, otherwise its `_wait_for_initial_connection`
# eats up to 30 seconds of the test timeout.
for i in {1..15}; do
  if upsc TestUPS@localhost:3493 ups.status 2>/dev/null | grep -q .; then
    echo "  NUT responding (attempt $i)"
    break
  fi
  sleep 1
done

# Run for ~50s -- worst case 30s for the connection wait + 10s
# for the writer to flush + headroom. PYTHONUNBUFFERED keeps
# stdout flushing under tee.
set +e
PYTHONUNBUFFERED=1 timeout 50s eneru run --config $E2E_DIR/config-e2e-stats.yaml --exit-after-shutdown 2>&1 | tee /tmp/test28.log
RC=${PIPESTATUS[0]}
set -e
assert_daemon_exit "$RC" /tmp/test28.log

# 1. DB file must exist (single-UPS uses the "default.db" filename)
DB="/tmp/eneru-e2e-stats/default.db"
if [ ! -f "$DB" ]; then
  echo "FAIL: stats DB not created at $DB"
  ls -la /tmp/eneru-e2e-stats/
  tail -30 /tmp/test28.log
  exit 1
fi

# 2. samples table must have rows
SAMPLES=$(sqlite3 "$DB" "SELECT COUNT(*) FROM samples")
echo "Samples in DB: $SAMPLES"
if [ "$SAMPLES" -lt 1 ]; then
  echo "FAIL: no samples persisted (expected at least 1)"
  sqlite3 "$DB" ".schema"
  tail -30 /tmp/test28.log
  exit 1
fi

# 3. events table must contain the DAEMON_START event
EVENTS=$(sqlite3 "$DB" "SELECT event_type FROM events WHERE event_type='DAEMON_START'")
if [ -z "$EVENTS" ]; then
  echo "FAIL: DAEMON_START event not recorded"
  sqlite3 "$DB" "SELECT * FROM events"
  tail -30 /tmp/test28.log
  exit 1
fi
echo "PASS: stats DB has $SAMPLES sample(s) + DAEMON_START event"
)

# ======================================================================
# Test 29: Stats writer failure is non-fatal
# ======================================================================
(
echo ""
echo ">>> Running: Test 29: Stats writer failure is non-fatal"

echo "=== Test 29: Stats writer failure isolation ==="
rm -rf /tmp/eneru-e2e-stats-broken
# Create a *file* where the daemon expects a *directory*. open()
# will hit OSError; the daemon must keep monitoring without
# crashing.
touch /tmp/eneru-e2e-stats-broken

cat > /tmp/config-e2e-stats-broken.yaml <<'EOF'
ups:
  name: "TestUPS@localhost:3493"
  check_interval: 1
triggers:
  low_battery_threshold: 20
statistics:
  db_directory: "/tmp/eneru-e2e-stats-broken"
behavior:
  dry_run: true
logging:
  file: null
  state_file: "/tmp/eneru-e2e-stats-broken-state"
  battery_history_file: "/tmp/eneru-e2e-stats-broken-history"
  shutdown_flag_file: "/tmp/eneru-e2e-stats-broken-flag"
notifications:
  enabled: false
local_shutdown:
  enabled: false
EOF

apply_scenario online-charging
sleep 2

# ISS-052: this run is DELIBERATELY given a broken stats config; the daemon
# is expected to log "stats store open failed" and keep polling, and the
# assertions below verify exactly that. The exit code is intentionally not
# asserted here (unlike the other daemon runs), so the `|| true` stays.
timeout 10s eneru run --config /tmp/config-e2e-stats-broken.yaml --exit-after-shutdown 2>&1 | tee /tmp/test29.log || true

# The daemon must have logged the warning AND kept polling.
if ! grep -q "stats store open failed" /tmp/test29.log; then
  echo "FAIL: expected 'stats store open failed' warning"
  tail -30 /tmp/test29.log
  exit 1
fi
# And it must NOT have logged a Python traceback / FATAL ERROR.
if grep -q "Traceback\|FATAL ERROR" /tmp/test29.log; then
  echo "FAIL: daemon crashed on stats failure"
  tail -30 /tmp/test29.log
  exit 1
fi
# Cleanup
rm -f /tmp/eneru-e2e-stats-broken /tmp/config-e2e-stats-broken.yaml
echo "PASS: stats failure isolated; daemon kept running"
)

# ======================================================================
# Test 30: monitor --once --graph renders ASCII graph
# ======================================================================
(
echo ""
echo ">>> Running: Test 30: monitor --once --graph renders ASCII graph"

echo "=== Test 30: monitor --once --graph ==="
# Reuse the DB seeded by Test 28 if it's still on disk; otherwise
# spin a fresh daemon to populate it.
DB="/tmp/eneru-e2e-stats/default.db"
if [ ! -f "$DB" ] || [ "$(sqlite3 "$DB" 'SELECT COUNT(*) FROM samples')" -lt 1 ]; then
  rm -rf /tmp/eneru-e2e-stats /tmp/eneru-e2e-stats-*
  mkdir -p /tmp/eneru-e2e-stats

  apply_scenario online-charging

  for i in {1..15}; do
    if upsc TestUPS@localhost:3493 ups.status 2>/dev/null | grep -q .; then
      break
    fi
    sleep 1
  done

  set +e
  PYTHONUNBUFFERED=1 timeout 50s eneru run --config $E2E_DIR/config-e2e-stats.yaml --exit-after-shutdown > /tmp/test30-daemon.log 2>&1
  RC=${PIPESTATUS[0]}
  set -e
  assert_daemon_exit "$RC" /tmp/test30-daemon.log
fi

if [ ! -f "$DB" ]; then
  echo "FAIL: stats DB missing at $DB"
  ls -la /tmp/eneru-e2e-stats/
  exit 1
fi

# Run the TUI in --once mode with the new --graph flag
eneru monitor --once --graph charge --time 1h --config $E2E_DIR/config-e2e-stats.yaml 2>&1 | tee /tmp/test30.log

if ! grep -q "charge -- last 1h" /tmp/test30.log; then
  echo "FAIL: graph header not present"
  tail -20 /tmp/test30.log
  exit 1
fi
if ! grep -q "y-axis: 0% (bottom) to 100% (top)" /tmp/test30.log; then
  echo "FAIL: y-axis label not present"
  tail -20 /tmp/test30.log
  exit 1
fi
echo "PASS: monitor --once --graph renders correctly"
)

# ======================================================================
# Test 31: monitor --once --events-only reads from SQLite
# ======================================================================
(
echo ""
echo ">>> Running: Test 31: monitor --once --events-only reads from SQLite"

echo "=== Test 31: events from SQLite ==="
DB="/tmp/eneru-e2e-stats/default.db"

# Reuse the seeded DB from Test 28; if absent, seed manually
# (Test 31 may be the first that needs the DB after a prior
# cleanup step in the same run).
if [ ! -f "$DB" ]; then
  echo "  no DB from earlier tests; seeding fresh..."
  mkdir -p /tmp/eneru-e2e-stats
  apply_scenario online-charging
  for i in {1..15}; do
    if upsc TestUPS@localhost:3493 ups.status 2>/dev/null | grep -q .; then
      break
    fi
    sleep 1
  done
  set +e
  PYTHONUNBUFFERED=1 timeout 50s eneru run --config $E2E_DIR/config-e2e-stats.yaml --exit-after-shutdown > /tmp/test31-daemon.log 2>&1
  RC=${PIPESTATUS[0]}
  set -e
  assert_daemon_exit "$RC" /tmp/test31-daemon.log
fi

if [ ! -f "$DB" ]; then
  echo "FAIL: stats DB still missing after seeding attempt"
  ls -la /tmp/eneru-e2e-stats/ 2>&1 || true
  tail -30 /tmp/test31-daemon.log 2>&1 || true
  exit 1
fi

# Inject known event rows directly so we have each display tier to assert.
# TEST31_MARKER is a Diagnostic event type (anything outside the explicit
# Power/Lifecycle sets); ON_BATTERY is Power. The daemon's own DAEMON_START
# row covers Lifecycle when -vv is enabled.
NOW=$(date +%s)
sqlite3 "$DB" "INSERT INTO events (ts, event_type, detail) VALUES ($((NOW - 2)), 'TEST31_MARKER', 'e2e injected');"
sqlite3 "$DB" "INSERT INTO events (ts, event_type, detail) VALUES ($((NOW - 1)), 'ON_BATTERY', 'e2e power');"

# 5.3.0: --time is graph-only; --length sizes the events list.
# TEST31_MARKER is a Diagnostic row, so -v must surface it while the
# default Power-only view keeps it hidden.
eneru monitor --once --events-only --verbose --config "$E2E_DIR/config-e2e-stats.yaml" 2>&1 | tee /tmp/test31.log

if ! grep -q "TEST31_MARKER: e2e injected" /tmp/test31.log; then
  echo "FAIL: injected event not surfaced by --events-only --verbose"
  tail -20 /tmp/test31.log
  exit 1
fi
echo "PASS: events panel reads from SQLite"

# ----- 5.3.0: event tiers + --length -----
# Assert:
#   1. Default (no --verbose) shows Power and hides Diagnostics/Lifecycle.
#   2. -v shows Diagnostics but still hides Lifecycle.
#   3. -vv shows Lifecycle.
#   4. --length 5 caps output at 5 rows.
#   5. --length -1 is rejected (argparse type validator).

echo ""
echo "  --- 5.3.0 event tier + length checks ---"

eneru monitor --once --events-only --config "$E2E_DIR/config-e2e-stats.yaml" > /tmp/test31-priority.log 2>&1
if grep -q "TEST31_MARKER" /tmp/test31-priority.log; then
  echo "FAIL: Power-only default leaked TEST31_MARKER"
  cat /tmp/test31-priority.log
  exit 1
fi
if grep -q "DAEMON_START" /tmp/test31-priority.log; then
  echo "FAIL: Power-only default leaked DAEMON_START"
  cat /tmp/test31-priority.log
  exit 1
fi
if ! grep -q "ON_BATTERY: e2e power" /tmp/test31-priority.log; then
  echo "FAIL: Power-only default dropped ON_BATTERY"
  cat /tmp/test31-priority.log
  exit 1
fi
echo "  PASS: Power-only default hides Diagnostics/Lifecycle and keeps Power"

eneru monitor --once --events-only -v --config "$E2E_DIR/config-e2e-stats.yaml" > /tmp/test31-diag.log 2>&1
if ! grep -q "TEST31_MARKER: e2e injected" /tmp/test31-diag.log; then
  echo "FAIL: -v did not surface Diagnostic TEST31_MARKER"
  cat /tmp/test31-diag.log
  exit 1
fi
if grep -q "DAEMON_START" /tmp/test31-diag.log; then
  echo "FAIL: -v leaked Lifecycle DAEMON_START"
  cat /tmp/test31-diag.log
  exit 1
fi
echo "  PASS: -v shows Diagnostics without Lifecycle"

eneru monitor --once --events-only -vv --config "$E2E_DIR/config-e2e-stats.yaml" > /tmp/test31-all.log 2>&1
if ! grep -q "DAEMON_START" /tmp/test31-all.log; then
  echo "FAIL: -vv did not surface Lifecycle DAEMON_START"
  cat /tmp/test31-all.log
  exit 1
fi
echo "  PASS: -vv shows Lifecycle"

# --length 5 caps output. The test scope here is argparse/query plumbing;
# tier-specific behavior is asserted above.
# Wrap the invocation in the `if` directly: under `set -e` a separate
# `[ $? -ne 0 ]` branch would never run because the script aborts on
# the first non-zero exit, masking any regression with no log dump.
if ! eneru monitor --once --events-only --length 5 \
    --config "$E2E_DIR/config-e2e-stats.yaml" \
    > /tmp/test31-length.log 2>&1; then
  echo "FAIL: --length 5 returned non-zero"
  cat /tmp/test31-length.log
  exit 1
fi
echo "  PASS: --length 5 accepted"

# --length -1 must reject with argparse exit 2 (negative count is
# meaningless and accepting it would mask user error).
set +e
eneru monitor --once --events-only --length -1 --config "$E2E_DIR/config-e2e-stats.yaml" > /tmp/test31-lenfail.log 2>&1
RC=$?
set -e
if [ "$RC" -ne 2 ]; then
  echo "FAIL: --length -1 should reject with exit 2 (argparse), got $RC"
  cat /tmp/test31-lenfail.log
  exit 1
fi
echo "  PASS: --length -1 rejects with exit 2"
)

# ======================================================================
# Test 32: Voltage auto-detect re-snaps NUT mis-reported nominal
# (Co-located in the Stats group rather than a dedicated Voltage one
# because it leans on the SQLite events table seeded by Tests 28/31 to
# verify VOLTAGE_AUTODETECT_MISMATCH lands with notification_sent=0.
# A failure under E2E Stats whose log mentions "voltage auto-detect"
# is THIS test, not a stats-writer regression.)
# ======================================================================
(
echo ""
echo ">>> Running: Test 32: Voltage auto-detect re-snaps NUT mis-reported nominal"

echo "=== Test 32: Voltage auto-detect (issue #27) ==="

# Activate the US-grid mis-report scenario: NUT exposes
# input.voltage.nominal=230 but input.voltage stays at ~120V.
apply_scenario us-grid-misreport

# Verify the dummy is serving the new scenario.
upsc TestUPS@localhost:3493 input.voltage 2>&1 | head -1
upsc TestUPS@localhost:3493 input.voltage.nominal 2>&1 | head -1

# Single-UPS configs (legacy `ups: { name: ... }` dict form) always
# write the stats DB to `<db_directory>/default.db` -- the
# sanitized-name-based path is reserved for multi-UPS configs.
# Capture the timestamp BEFORE the daemon starts so we can
# filter event-table rows to ones produced by *this* test step
# (default.db is shared with earlier single-UPS tests).
DB="/var/lib/eneru/default.db"
rm -f /tmp/eneru-e2e-voltage-*
T_START=$(date +%s)

# Run for ~15s -- long enough for the autodetect window
# (10 polls at 1 Hz) to fill and the re-snap to fire.
set +e
PYTHONUNBUFFERED=1 timeout 15s eneru run \
  --config $E2E_DIR/config-e2e-voltage-autodetect.yaml \
  > /tmp/test32-daemon.log 2>&1
RC=${PIPESTATUS[0]}
set -e
assert_daemon_exit "$RC" /tmp/test32-daemon.log

echo "--- daemon log (last 40 lines) ---"
tail -40 /tmp/test32-daemon.log

# Initial threshold log: NUT=230 (snapped only if close enough,
# which 230 already is). Confirms _initialize ran.
if ! grep -q "Voltage Monitoring Active" /tmp/test32-daemon.log; then
  echo "FAIL: voltage init log line missing"
  exit 1
fi
echo "PASS (32a): voltage initialization line emitted"

# Re-snap log: cross-check observed observed-median 120V vs
# NUT's 230V; snap to 120 and announce it.
if ! grep -q "auto-detect re-snap" /tmp/test32-daemon.log; then
  echo "FAIL: auto-detect re-snap line missing"
  exit 1
fi
if ! grep -E "Re-snapped to 120(\\.0)?V" /tmp/test32-daemon.log; then
  echo "FAIL: re-snap target voltage not 120V"
  exit 1
fi
echo "PASS (32b): NUT/observed mismatch re-snapped to 120V"

# SQLite events table must record the auto-detect mismatch
# AND mark notification_sent=0 (the event is in our
# always-silent set; suppression keeps the audit trail).
if [ ! -f "$DB" ]; then
  echo "FAIL: stats DB not created at $DB"
  ls -la /var/lib/eneru/ 2>&1 || true
  exit 1
fi
rows=$(sqlite3 "$DB" "SELECT event_type, notification_sent FROM events WHERE event_type='VOLTAGE_AUTODETECT_MISMATCH' AND ts >= $T_START;")
echo "  fresh events row(s): $rows"
if [ -z "$rows" ]; then
  echo "FAIL: VOLTAGE_AUTODETECT_MISMATCH row not in events table"
  sqlite3 "$DB" "SELECT ts, event_type, notification_sent FROM events ORDER BY ts DESC LIMIT 20;"
  exit 1
fi
if ! echo "$rows" | grep -q "VOLTAGE_AUTODETECT_MISMATCH|0"; then
  echo "FAIL: VOLTAGE_AUTODETECT_MISMATCH should have notification_sent=0"
  exit 1
fi
echo "PASS (32c): events table records mismatch with notification_sent=0"

# Schema version must match SCHEMA_VERSION in src/eneru/stats.py — the
# value bumps on each migration (3 in v5.1.x, 4 in v5.2.0). Read the
# expected value from the package itself rather than hard-coding so this
# assertion doesn't keep breaking on every schema change.
expected_ver=$(python3 -c "from eneru.stats import SCHEMA_VERSION; print(SCHEMA_VERSION)")
ver=$(sqlite3 "$DB" "SELECT value FROM meta WHERE key='schema_version';")
if [ "$ver" != "$expected_ver" ]; then
  echo "FAIL: expected schema_version=$expected_ver, got '$ver'"
  exit 1
fi
echo "PASS (32d): meta.schema_version=$ver"

# Restore for downstream tests
apply_scenario online-charging

echo ""
echo "=== Test 32 PASSED: voltage auto-detect verified ==="
)

# ======================================================================
# Test 34: v5.2 panic-attack coalescing (Slice 4)
#
# Cycle ON_BATTERY → POWER_RESTORED with notifications pointed at an
# unreachable Apprise endpoint (RFC 5737 TEST-NET-1). Both rows stay
# 'pending' in SQLite, the worker's coalescer folds them into one
# "Brief Power Outage" summary, and the originals get cancel_reason=
# 'coalesced'. This is the only direct E2E coverage of the slice 4
# coalescer; per-rule unit tests carry the rest.
# ======================================================================
(
echo ""
echo ">>> Running: Test 34: panic-attack coalescing"

echo "=== Test 34: panic-attack notification coalescing ==="

# Clean slate.
rm -rf /tmp/eneru-e2e-coalesce /tmp/eneru-e2e-coalesce-*
mkdir -p /tmp/eneru-e2e-coalesce
rm -f /tmp/eneru-e2e-coalesce-shutdown-flag

# Start from on-line.
apply_scenario online-charging

# Run eneru in the background — we drive the NUT scenario from the
# foreground while the worker thread cycles through events.
eneru run --config $E2E_DIR/config-e2e-coalesce.yaml > /tmp/test34.log 2>&1 &
ENERU_PID=$!
sleep 5  # let _initialize finish + register store + reach steady state

# Trigger the outage.
apply_scenario on-battery
sleep 5  # ON_BATTERY event fires + lands in DB pending
# Restore power.
apply_scenario online-charging
sleep 2  # POWER_RESTORED fires + lands in DB

# Poll for the coalesced state instead of a fixed sleep — we don't
# want to race the worker thread's iteration cadence (it's blocked
# attempting Apprise calls to TEST-NET-1, but with timeout=1 in the
# config it cycles every second). 20 s ceiling; well below the SIGTERM
# kill path's flush(timeout=5) so we never starve that.
DB_DIR=/tmp/eneru-e2e-coalesce
for i in $(seq 1 20); do
  DB_PROBE=$(find "$DB_DIR" -maxdepth 1 -name '*.db' 2>/dev/null | head -1)
  if [ -n "$DB_PROBE" ]; then
    c=$(sqlite3 "$DB_PROBE" \
      "SELECT COUNT(*) FROM notifications \
       WHERE category IN ('power_event_on_battery','power_event_on_line') \
         AND status='cancelled' AND cancel_reason='coalesced';" \
      2>/dev/null || echo 0)
    [ "$c" = "2" ] && break
  fi
  sleep 1
done

# Stop eneru cleanly (SIGTERM → _cleanup_and_exit → flush(5)).
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

DB=$(find "$DB_DIR" -maxdepth 1 -name '*.db' 2>/dev/null | head -1)
if [ -z "$DB" ]; then
  echo "FAIL: no SQLite stats DB created at $DB_DIR/"
  cat /tmp/test34.log
  exit 1
fi

# Originals: 2 rows cancelled with reason='coalesced'. Production tags
# the originals with sub-typed categories (power_event_on_battery /
# power_event_on_line) so the coalescer can pair them by exact match
# instead of grepping body text — see the ddbd886 hotfix.
coalesced=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category IN ('power_event_on_battery','power_event_on_line') \
     AND status='cancelled' \
     AND cancel_reason='coalesced';")
if [ "$coalesced" -ne 2 ]; then
  echo "FAIL: expected 2 cancelled (coalesced) power_event rows, got $coalesced"
  # Dump ALL notification rows so a category-naming regression is visible
  # (was hiding a real issue earlier when the filter was still scoped to
  # category='power_event').
  echo "--- ALL notifications rows: ---"
  sqlite3 "$DB" "SELECT id, ts, category, status, cancel_reason, substr(body,1,80) FROM notifications ORDER BY id;"
  echo "--- /tmp/test34.log: ---"
  cat /tmp/test34.log
  exit 1
fi
echo "PASS (34a): 2 power_event rows cancelled with reason='coalesced'"

# The notification uses a readable status, but the events row retains NUT's
# raw OL CHRG value for API, TUI event history, and database consumers.
friendly_restored=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='power_event_on_line' \
     AND body LIKE '%Status: Utility power%Battery charging%' \
     AND body NOT LIKE '%Status: OL%';")
raw_restored=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM events \
   WHERE event_type='POWER_RESTORED' AND detail LIKE '%Status: OL CHRG%';")
if [ "$friendly_restored" -ne 1 ] || [ "$raw_restored" -ne 1 ]; then
  echo "FAIL: readable notification/raw event boundary was not preserved"
  sqlite3 "$DB" "SELECT category, body FROM notifications ORDER BY id;"
  sqlite3 "$DB" "SELECT event_type, detail FROM events ORDER BY id;"
  exit 1
fi
echo "PASS (34b): notification status is readable and stored event stays raw"

# Summary: 1 pending row whose body says "Brief Power Outage".
summary=$(sqlite3 "$DB" \
  "SELECT body FROM notifications \
   WHERE category='power_event' AND status='pending' \
     AND body LIKE '%Brief Power Outage%';")
if [ -z "$summary" ]; then
  echo "FAIL: no pending 'Brief Power Outage' summary row found"
  sqlite3 "$DB" "SELECT id, ts, category, status, cancel_reason, substr(body,1,80) FROM notifications ORDER BY id;"
  cat /tmp/test34.log
  exit 1
fi
echo "PASS (34c): coalesced summary row present and pending"

echo ""
echo "=== Test 34 PASSED: panic-attack coalescing verified ==="
)


# ======================================================================
# Test 35: v5.2.1 single-restart-notification
#
# Contract: a `systemctl restart eneru` (i.e. SIGTERM → start) produces
# exactly ONE pending lifecycle row at any time, never two. The old
# daemon enqueues "Service Stopped" AFTER flush() so the row stays
# pending; the new daemon's classify_startup runs cancel_notification on
# pending lifecycle rows ('superseded') before emitting the new
# "Restarted" message. Reproduces the v5.2.0 bug from TODO.md.
# ======================================================================
(
echo ""
echo ">>> Running: Test 35: single-restart-notification (v5.2.1)"

echo "=== Test 35: v5.2.1 single-restart-notification ==="

# Clean slate.
rm -rf /tmp/eneru-e2e-restart /tmp/eneru-e2e-restart-*
mkdir -p /tmp/eneru-e2e-restart
rm -f /tmp/eneru-e2e-restart-shutdown-flag

# Start from on-line so the daemon doesn't try to trigger anything
# unrelated while we're testing the lifecycle path.
apply_scenario online-charging

# --- First run: clean start, then SIGTERM. ---
eneru run --config "$E2E_DIR/config-e2e-restart.yaml" > /tmp/test35-run1.log 2>&1 &
ENERU_PID=$!
sleep 5  # _initialize finishes, lifecycle classifier emits DAEMON_START
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

DB=$(find /tmp/eneru-e2e-restart -maxdepth 1 -name '*.db' 2>/dev/null | head -1)
if [ -z "$DB" ]; then
  echo "FAIL: no SQLite stats DB created at /tmp/eneru-e2e-restart/"
  cat /tmp/test35-run1.log
  exit 1
fi

# After first SIGTERM: exactly one pending lifecycle row containing
# "Service Stopped" (the unreachable Apprise endpoint guarantees the
# worker can't deliver it within flush(timeout=5), so it stays pending).
pending_stop=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle' AND status='pending' \
     AND body LIKE '%Service Stopped%';")
if [ "$pending_stop" != "1" ]; then
  echo "FAIL (35a): expected 1 pending lifecycle 'Service Stopped' row, got $pending_stop"
  echo "--- ALL notifications rows: ---"
  sqlite3 "$DB" "SELECT id, ts, category, status, cancel_reason, substr(body,1,80) FROM notifications ORDER BY id;"
  echo "--- /tmp/test35-run1.log: ---"
  cat /tmp/test35-run1.log
  exit 1
fi
echo "PASS (35a): old daemon left exactly 1 pending lifecycle 'Service Stopped' row"

# Force the persisted daily cadence into the past. The second daemon must gather
# real stats, build the compact report, and enqueue it through the normal worker.
sqlite3 "$DB" \
  "INSERT INTO meta(key,value) VALUES('last_report_sent_daily','1') \
   ON CONFLICT(key) DO UPDATE SET value='1';"
# Seed two five-minute buckets from yesterday. Raw retention cannot cover the
# complete previous day at the 08:00 report time, so the report must use these.
report_start=$(date -d 'yesterday 00:00' +%s)
sqlite3 "$DB" \
  "INSERT INTO agg_5min(ts,real_power_avg,samples_count) VALUES \
   ($report_start,100.0,1),($((report_start + 300)),100.0,1);"

# --- Second run: same config, simulating `systemctl restart`. ---
eneru run --config "$E2E_DIR/config-e2e-restart.yaml" > /tmp/test35-run2.log 2>&1 &
ENERU_PID=$!
report_body=""
for _ in $(seq 1 40); do
  if ! report_body=$(sqlite3 "$DB" \
      "SELECT body FROM notifications \
       WHERE category='report' ORDER BY id DESC LIMIT 1;" 2>/dev/null); then
    report_body=""
  fi
  [ -n "$report_body" ] && break
  sleep 0.5
done

# Stop cleanly so the test environment isn't left with a runaway daemon.
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

# After the second daemon's classify_startup fires:
#   - The first run's "Service Stopped" row is now status='cancelled'
#     with cancel_reason='superseded' (set by _emit_lifecycle_startup_
#     notification BEFORE the new lifecycle row is enqueued).
#   - A new lifecycle row containing "Restarted" is in the table.
superseded=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle' AND status='cancelled' \
     AND cancel_reason='superseded' \
     AND body LIKE '%Service Stopped%';")
if [ "$superseded" != "1" ]; then
  echo "FAIL (35b): expected 1 cancelled (superseded) 'Service Stopped' row, got $superseded"
  echo "--- ALL notifications rows: ---"
  sqlite3 "$DB" "SELECT id, ts, category, status, cancel_reason, substr(body,1,80) FROM notifications ORDER BY id;"
  echo "--- /tmp/test35-run2.log: ---"
  cat /tmp/test35-run2.log
  exit 1
fi
echo "PASS (35b): prior 'Service Stopped' row is cancelled with reason='superseded'"

restarted=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle' \
     AND body LIKE '%Restarted%';")
if [ "$restarted" -lt "1" ]; then
  echo "FAIL (35c): expected at least 1 'Restarted' row, got $restarted"
  echo "--- ALL notifications rows: ---"
  sqlite3 "$DB" "SELECT id, ts, category, status, cancel_reason, substr(body,1,80) FROM notifications ORDER BY id;"
  cat /tmp/test35-run2.log
  exit 1
fi
echo "PASS (35c): new daemon emitted a 'Restarted' lifecycle row"

if [ -z "$report_body" ]; then
  echo "FAIL (35d): compact daily report was not queued"
  sqlite3 "$DB" "SELECT id, category, substr(body,1,100) FROM notifications ORDER BY id;"
  cat /tmp/test35-run2.log
  exit 1
fi
printf '%s\n' "$report_body" | grep -q '^📊 Daily report · ' \
  || { echo "FAIL (35d): compact report title missing"; printf '%s\n' "$report_body"; exit 1; }
printf '%s\n' "$report_body" | grep -q '^E2E Restart UPS  0.008 kWh$' \
  || { echo "FAIL (35d): display_name or five-minute energy tier missing"; printf '%s\n' "$report_body"; exit 1; }
printf '%s\n' "$report_body" | grep -q '^  no outages · no restarts$' \
  || { echo "FAIL (35d): compact summary missing"; printf '%s\n' "$report_body"; exit 1; }
if printf '%s\n' "$report_body" | grep -q 'TestUPS@localhost:3493'; then
  echo "FAIL (35d): raw NUT address leaked into report body"
  printf '%s\n' "$report_body"
  exit 1
fi
echo "PASS (35d): compact report uses display_name, energy tier, and period summary"

echo ""
echo "=== Test 35 PASSED: single notification per restart verified ==="
)

# ======================================================================
# Test 75: Lifecycle notification suppression and 24h recovery cap (#147)
#
# Contract:
#   - `notifications.suppress: [DAEMON_LIFECYCLE]` mutes DAEMON_START,
#     DAEMON_STOP, DAEMON_RESTARTED, DAEMON_UPGRADED, and DAEMON_RECOVERED.
#   - Bookkeeping stays intact: events rows land with notification_sent=0,
#     shutdown markers are written/consumed, and POWER_RESTORED still
#     closes the outage band on recovery.
#   - Suppressed DAEMON_RECOVERED does NOT coalesce/cancel pending
#     safety-critical shutdown rows.
#   - The 5th DAEMON_RECOVERED inside a rolling 24h window breaks through
#     as a warning notification and resets the ledger.
#   - DAEMON_AFTER_CRASH is safety-critical and never suppressed.
# ======================================================================
(
echo ""
echo ">>> Running: Test 75: Lifecycle notification suppression and recovery cap (issue #147)"

rm -rf /tmp/eneru-e2e-lifecycle-suppress /tmp/eneru-e2e-lifecycle-suppress-*
mkdir -p /tmp/eneru-e2e-lifecycle-suppress
apply_scenario online-charging

CFG="/tmp/config-e2e-lifecycle-suppress.yaml"
cat > "$CFG" << 'EOF'
ups:
  name: "TestUPS@localhost:3493"
  display_name: "E2E Lifecycle Suppress UPS"
  check_interval: 1

triggers:
  low_battery_threshold: 5
  critical_runtime_threshold: 1
  depletion:
    window: 300
    critical_rate: 1000.0
    grace_period: 300
  extended_time:
    enabled: false

statistics:
  db_directory: "/tmp/eneru-e2e-lifecycle-suppress"
  retention:
    raw_hours: 24
    agg_5min_days: 30
    agg_hourly_days: 1825

behavior:
  dry_run: true

logging:
  file: null
  state_file: "/tmp/eneru-e2e-lifecycle-suppress-state"
  battery_history_file: "/tmp/eneru-e2e-lifecycle-suppress-history"
  shutdown_flag_file: "/tmp/eneru-e2e-lifecycle-suppress-shutdown-flag"

notifications:
  enabled: true
  urls:
    - "json://192.0.2.1/notify"
  timeout: 1
  retry_interval: 1
  retry_backoff_max: 5
  max_attempts: 0
  suppress:
    - DAEMON_LIFECYCLE

local_shutdown:
  enabled: false
EOF

DB="/tmp/eneru-e2e-lifecycle-suppress/default.db"
MARKER="/tmp/eneru-e2e-lifecycle-suppress/.shutdown_state.json"
VER=$(python3 -c "from eneru.version import __version__; print(__version__)")

wait_for_sql_ge() {
  local query="$1"
  local expected="$2"
  local val=""
  for _ in $(seq 1 40); do
    val=$(sqlite3 "$DB" "$query" 2>/dev/null || echo "0")
    if [ -n "$val" ] && [ "$val" -ge "$expected" ] 2>/dev/null; then
      return 0
    fi
    sleep 0.5
  done
  echo "Timed out waiting for SQL ($query) >= $expected (got '$val')"
  return 1
}

# Validate accepts DAEMON_LIFECYCLE.
eneru validate --config "$CFG" > /tmp/test75-validate.log 2>&1 || {
  echo "FAIL (75a): eneru validate rejected DAEMON_LIFECYCLE"
  cat /tmp/test75-validate.log
  exit 1
}

# --- Run 1: fresh start + graceful SIGTERM stop ---
eneru run --config "$CFG" > /tmp/test75-run1.log 2>&1 &
ENERU_PID=$!
wait_for_sql_ge "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START';" 1 || {
  kill -TERM $ENERU_PID 2>/dev/null || true
  wait $ENERU_PID 2>/dev/null || true
  cat /tmp/test75-run1.log
  exit 1
}
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

lifecycle_rows=$(sqlite3 "$DB" "SELECT COUNT(*) FROM notifications WHERE category='lifecycle';")
start_muted=$(sqlite3 "$DB" "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START' AND notification_sent=0;")
stop_muted=$(sqlite3 "$DB" "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_STOP' AND notification_sent=0;")
if [ "$lifecycle_rows" != "0" ] || [ "$start_muted" != "1" ] || [ "$stop_muted" != "1" ] || [ ! -f "$MARKER" ]; then
  echo "FAIL (75a): lifecycle_rows=$lifecycle_rows start_muted=$start_muted stop_muted=$stop_muted marker=$(test -f "$MARKER" && echo yes || echo no)"
  cat /tmp/test75-run1.log
  exit 1
fi
echo "PASS (75a): DAEMON_START and DAEMON_STOP muted while events and shutdown marker persist"

# --- Run 2: quick restart within 30s ---
eneru run --config "$CFG" > /tmp/test75-run2.log 2>&1 &
ENERU_PID=$!
wait_for_sql_ge "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START';" 2 || {
  kill -TERM $ENERU_PID 2>/dev/null || true
  wait $ENERU_PID 2>/dev/null || true
  cat /tmp/test75-run2.log
  exit 1
}
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

lifecycle_rows=$(sqlite3 "$DB" "SELECT COUNT(*) FROM notifications WHERE category='lifecycle';")
restarted_muted=$(sqlite3 "$DB" "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_RESTARTED' AND notification_sent=0;")
if [ "$lifecycle_rows" != "0" ] || [ "$restarted_muted" != "1" ]; then
  echo "FAIL (75b): lifecycle_rows=$lifecycle_rows restarted_muted=$restarted_muted"
  cat /tmp/test75-run2.log
  exit 1
fi
echo "PASS (75b): DAEMON_RESTARTED muted with notification_sent=0"

# --- Run 3: suppressed DAEMON_RECOVERED (1st in 24h) preserves pending shutdown row ---
# Seed an older decoy `general` row ahead of the `shutdown` row so the
# worker blocks on the decoy's 1s connect timeout while startup runs and
# the `shutdown` row is guaranteed to be `status='pending'` when
# `_emit_lifecycle_startup_notification` evaluates coalescing.
NOW=$(date +%s)
printf '{"shutdown_at": %s, "version": "%s", "reason": "sequence_complete"}\n' "$((NOW - 5))" "$VER" > "$MARKER"
sqlite3 "$DB" \
  "INSERT INTO notifications (ts, body, notify_type, category, status, attempts) \
   VALUES ($((NOW - 100)), 'E2E worker busy decoy', 'info', 'general', 'pending', 0), \
          ($((NOW - 8)), 'EMERGENCY SHUTDOWN INITIATED!\nReason: E2E battery critical', 'failure', 'shutdown', 'pending', 0);"

eneru run --config "$CFG" > /tmp/test75-run3.log 2>&1 &
ENERU_PID=$!
wait_for_sql_ge "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START';" 3 || {
  kill -TERM $ENERU_PID 2>/dev/null || true
  wait $ENERU_PID 2>/dev/null || true
  cat /tmp/test75-run3.log
  exit 1
}
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

lifecycle_rows=$(sqlite3 "$DB" "SELECT COUNT(*) FROM notifications WHERE category IN ('lifecycle', 'lifecycle_alert');")
rec_muted=$(sqlite3 "$DB" "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_RECOVERED' AND notification_sent=0;")
pr_rows=$(sqlite3 "$DB" "SELECT COUNT(*) FROM events WHERE event_type='POWER_RESTORED';")
shutdown_preserved=$(sqlite3 "$DB" "SELECT COUNT(*) FROM notifications WHERE category='shutdown' AND status IN ('pending', 'delivering') AND cancel_reason IS NULL;")
if [ "$lifecycle_rows" != "0" ] || [ "$rec_muted" != "1" ] || [ "$pr_rows" -lt "1" ] || [ "$shutdown_preserved" != "1" ]; then
  echo "FAIL (75c): lifecycle_rows=$lifecycle_rows rec_muted=$rec_muted pr_rows=$pr_rows shutdown_preserved=$shutdown_preserved"
  sqlite3 "$DB" "SELECT id, category, status, cancel_reason, substr(body,1,60) FROM notifications;"
  cat /tmp/test75-run3.log
  exit 1
fi
echo "PASS (75c): suppressed DAEMON_RECOVERED keeps pending shutdown row uncoalesced and logs POWER_RESTORED"

# --- Run 4: 5th DAEMON_RECOVERED within 24h breaks through as warning ---
NOW=$(date +%s)
sqlite3 "$DB" \
  "INSERT INTO meta(key,value) VALUES('recovered_suppressed_timestamps','[$((NOW - 3600)),$((NOW - 2400)),$((NOW - 1200)),$((NOW - 600))]') \
   ON CONFLICT(key) DO UPDATE SET value=excluded.value;"
printf '{"shutdown_at": %s, "version": "%s", "reason": "sequence_complete"}\n' "$((NOW - 5))" "$VER" > "$MARKER"

eneru run --config "$CFG" > /tmp/test75-run4.log 2>&1 &
ENERU_PID=$!
wait_for_sql_ge "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START';" 4 || {
  kill -TERM $ENERU_PID 2>/dev/null || true
  wait $ENERU_PID 2>/dev/null || true
  cat /tmp/test75-run4.log
  exit 1
}
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

breakthrough_rows=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle_alert' AND notify_type='warning' \
     AND status != 'cancelled' AND cancel_reason IS NULL \
     AND body LIKE '%5 power-loss recoveries within 24h%';")
ledger_after=$(sqlite3 "$DB" "SELECT value FROM meta WHERE key='recovered_suppressed_timestamps';")
if [ "$breakthrough_rows" != "1" ] || [ "$ledger_after" != "[]" ]; then
  echo "FAIL (75d): breakthrough_rows=$breakthrough_rows ledger_after='$ledger_after'"
  sqlite3 "$DB" "SELECT id, category, notify_type, status, cancel_reason, substr(body,1,120) FROM notifications;"
  cat /tmp/test75-run4.log
  exit 1
fi
echo "PASS (75d): 5th DAEMON_RECOVERED within 24h broke through as warning and reset ledger"

# --- Run 5: DAEMON_AFTER_CRASH is never suppressed AND prior breakthrough survives restart ---
rm -f "$MARKER"
eneru run --config "$CFG" > /tmp/test75-run5.log 2>&1 &
ENERU_PID=$!
wait_for_sql_ge "SELECT COUNT(*) FROM events WHERE event_type='DAEMON_START';" 5 || {
  kill -TERM $ENERU_PID 2>/dev/null || true
  wait $ENERU_PID 2>/dev/null || true
  cat /tmp/test75-run5.log
  exit 1
}
kill -TERM $ENERU_PID 2>/dev/null || true
wait $ENERU_PID 2>/dev/null || true

breakthrough_survived=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle_alert' AND notify_type='warning' \
     AND status != 'cancelled' AND cancel_reason IS NULL \
     AND body LIKE '%5 power-loss recoveries within 24h%';")
crash_rows=$(sqlite3 "$DB" \
  "SELECT COUNT(*) FROM notifications \
   WHERE category='lifecycle_alert' AND status != 'cancelled' \
     AND body LIKE '%after crash%';")
if [ "$breakthrough_survived" != "1" ] || [ "$crash_rows" != "1" ]; then
  echo "FAIL (75e): breakthrough_survived=$breakthrough_survived crash_rows=$crash_rows"
  sqlite3 "$DB" "SELECT id, category, notify_type, status, cancel_reason, substr(body,1,120) FROM notifications;"
  cat /tmp/test75-run5.log
  exit 1
fi
echo "PASS (75e): DAEMON_AFTER_CRASH still notified despite DAEMON_LIFECYCLE suppression"

echo ""
echo "=== Test 75 PASSED: lifecycle notification suppression verified ==="
)

echo ""
echo "=== Group 'stats' completed successfully ==="
