"""Stateful lifecycle classifier + coalescing helpers for v5.2.

Today's startup is stateless: every ``_initialize()`` emits a generic
"🚀  Started" notification regardless of how the previous instance
exited. v5.2 distinguishes:

- **Started**: cold start (no marker, fresh install or first ever boot).
- **Restarted**: graceful exit + new start within ~30 s.
- **Recovered**: graceful exit triggered by a power-loss shutdown
  sequence; the user sees one message that retroactively explains why
  the system went down and confirms it's back.
- **Upgraded**: deb/rpm postinstall set the upgrade marker before
  ``systemctl restart``; the daemon reads it and emits a single
  "📦  Upgraded vX → vY" message instead of stop+start.
- **Started after crash**: marker absent but ``meta.last_seen_version``
  is set — the previous instance died without writing its marker.

Two on-disk markers (under the stats directory) drive the
classification:

- ``.shutdown_state.json`` — written on graceful exit, contains
  ``shutdown_at`` (unix), ``version``, and ``reason`` (one of
  ``signal`` / ``sequence_complete`` / ``fatal``).
- ``.upgrade_marker.json`` — written by ``packaging/scripts/postinstall.sh``
  before restarting the unit, contains ``old_version`` and ``new_version``.

The pip path has no postinstall hook, so for pip users the upgrade is
detected by comparing ``meta.last_seen_version`` (in the stats DB) to
the current ``__version__`` on startup.
"""

from __future__ import annotations

import json
import shlex
import time
from pathlib import Path
from typing import List, Optional, Tuple

from eneru.utils import format_seconds


SHUTDOWN_MARKER_NAME = ".shutdown_state.json"
UPGRADE_MARKER_NAME = ".upgrade_marker.json"

# Below this many seconds, a shutdown+start cycle reads as a restart
# rather than a fresh start. Picked to match the typical
# `systemctl restart` window without being so wide that an unrelated
# manual stop+start gets misclassified.
RESTART_DOWNTIME_THRESHOLD_SECS = 30

# Valid `reason` values for the shutdown marker. Anything else gets
# treated as "signal" by the classifier.
REASON_SIGNAL = "signal"
REASON_SEQUENCE_COMPLETE = "sequence_complete"
REASON_FATAL = "fatal"


def poweroff_command_parts(command: object) -> List[str]:
    """Split a configured ``local_shutdown.command`` into argv, tolerating
    ``None``.

    ISS-013/ISS-015: an EMPTY result means "no valid poweroff command",
    and callers MUST NOT write the ``SHUTDOWN_SEQUENCE_COMPLETE`` recovery
    marker in that case — otherwise the next boot logs a false "Recovered"
    even though the host never powered off. The single-UPS (``monitor.py``)
    and coordinator (``multi_ups.py``) shutdown paths share this so the
    validate-before-marker contract has one definition instead of two
    copies that already drifted once (the ISS-015 ordering bug).

    F-023: split with ``shlex`` (the same splitter ``validate_config`` uses), not
    naive ``str.split()``. ELI5: a quoted argument like ``"message with spaces"``
    is one suitcase, not three loose socks -- ``shlex`` keeps it packed as one
    argv element instead of exploding it into ``"message``, ``with``, ``spaces"``
    on the real shutdown path. A malformed quote (unbalanced ``"``) makes
    ``shlex`` raise ``ValueError``; we treat that as "no valid command" (empty
    list) so callers still refuse to write the recovery marker.
    """
    try:
        return shlex.split(str(command or ""))
    except ValueError:
        return []


def _marker_path(directory: Path, name: str) -> Path:
    return Path(directory) / name


def _as_marker_dict(value: object) -> Optional[dict]:
    """Return ``value`` only when it is a dict, else ``None`` (F-024).

    ELI5: the marker file is supposed to hold a labelled form (a dict of
    ``shutdown_at`` / ``version`` / ``reason``). A corrupt marker that parses to a
    bare list or number is like handing ``classify_startup`` a grocery receipt
    where it expected a passport -- it would later call ``.get(...)`` on a list
    and raise ``AttributeError`` mid-startup. Treat anything that isn't a dict as
    absent/corrupt so startup classification degrades gracefully instead of
    crashing.
    """
    return value if isinstance(value, dict) else None


def write_shutdown_marker(directory: Path, *, version: str,
                          reason: str = REASON_SIGNAL,
                          shutdown_at: Optional[int] = None) -> None:
    """Persist the shutdown context that the next startup will read.

    Best-effort: a write failure logs nothing and silently degrades the
    next startup classification to "Started after crash" — no harm
    done, just a less informative notification.
    """
    path = _marker_path(directory, SHUTDOWN_MARKER_NAME)
    payload = {
        "shutdown_at": int(shutdown_at if shutdown_at is not None
                           else time.time()),
        "version": str(version),
        "reason": str(reason),
    }
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload))
    except OSError:
        pass


def read_shutdown_marker(directory: Path) -> Optional[dict]:
    """Return the shutdown marker dict, or ``None`` if absent / unreadable."""
    path = _marker_path(directory, SHUTDOWN_MARKER_NAME)
    if not path.exists():
        return None
    try:
        return _as_marker_dict(json.loads(path.read_text()))
    except (OSError, ValueError):
        return None


def delete_shutdown_marker(directory: Path) -> None:
    """Remove the shutdown marker. Idempotent."""
    try:
        _marker_path(directory, SHUTDOWN_MARKER_NAME).unlink(missing_ok=True)
    except OSError:
        pass


def read_upgrade_marker(directory: Path) -> Optional[dict]:
    """Return the upgrade marker dict, or ``None`` if absent / unreadable.

    The marker is dropped by ``packaging/scripts/postinstall.sh`` BEFORE
    ``systemctl restart``, so the daemon's startup classifier finds it
    and emits a single "Upgraded" notification instead of stop+start.
    """
    path = _marker_path(directory, UPGRADE_MARKER_NAME)
    if not path.exists():
        return None
    try:
        return _as_marker_dict(json.loads(path.read_text()))
    except (OSError, ValueError):
        return None


def delete_upgrade_marker(directory: Path) -> None:
    """Remove the upgrade marker. Idempotent."""
    try:
        _marker_path(directory, UPGRADE_MARKER_NAME).unlink(missing_ok=True)
    except OSError:
        pass


def _resolve_old_version(*, upgrade_marker: Optional[dict],
                         shutdown_marker: Optional[dict],
                         last_seen_version: Optional[str]) -> str:
    """Resolve the previous-version string for an Upgraded notification.

    Primary source is ``upgrade_marker.old_version``, populated by
    ``packaging/scripts/preinstall.sh`` via ``rpm -q eneru`` /
    ``dpkg-query -W eneru`` BEFORE the new package files unpack.

    The fallback chain handles edge cases where preinstall didn't fire
    (manual ``rpm -ivh --force``, partial install, container-build paths
    that bypass scriptlets) and the marker landed with the literal
    ``"unknown"`` sentinel from ``postinstall.sh``'s pre-5.2.1 default:

    1. ``upgrade_marker.old_version`` (if not ``unknown``/``?``/empty)
    2. ``shutdown_marker.version`` (always populated on graceful exit)
    3. ``last_seen_version`` (``meta.last_seen_version`` in the stats DB)
    4. literal ``"?"`` — only if every source is missing
    """
    candidates = []
    if upgrade_marker:
        candidates.append(upgrade_marker.get("old_version"))
    if shutdown_marker:
        candidates.append(shutdown_marker.get("version"))
    candidates.append(last_seen_version)
    for raw in candidates:
        candidate = str(raw or "").strip()
        if candidate and candidate.lower() not in ("unknown", "?"):
            return candidate
    return "?"


def classify_startup(*, current_version: str,
                     shutdown_marker: Optional[dict],
                     upgrade_marker: Optional[dict],
                     last_seen_version: Optional[str],
                     now_ts: Optional[int] = None,
                     ) -> Tuple[str, str]:
    """Pick the lifecycle notification body + notify_type for this start.

    Args:
        current_version: ``__version__`` at the moment of this start.
        shutdown_marker: Result of :func:`read_shutdown_marker`.
        upgrade_marker: Result of :func:`read_upgrade_marker` (postinstall
            path) — falls back to a version-comparison check below.
        last_seen_version: Last value of ``meta.last_seen_version`` from
            the stats DB, used as the pip-path upgrade detector when no
            on-disk upgrade marker is present.
        now_ts: Override "now" for deterministic tests.

    Returns ``(body, notify_type)``. ``notify_type`` is one of
    ``info`` / ``success`` / ``warning`` / ``failure``.
    """
    now = int(now_ts if now_ts is not None else time.time())

    # 1) Postinstall-set marker: deb/rpm upgrade. Authoritative.
    if upgrade_marker:
        old = _resolve_old_version(
            upgrade_marker=upgrade_marker,
            shutdown_marker=shutdown_marker,
            last_seen_version=last_seen_version,
        )
        new = str(upgrade_marker.get("new_version", current_version))
        return (
            f"📦  **Eneru Upgraded** v{old} → v{new}\n"
            "Service is back online with the new version.",
            "success",
        )

    # 2) Pip-path upgrade detection: no postinstall, but the version
    #    string changed since the previous start.
    if (last_seen_version and last_seen_version != current_version
            and not shutdown_marker):
        # Treat as upgrade only when there's no recent shutdown marker —
        # otherwise the marker's classification (Restarted / Recovered)
        # is more informative.
        return (
            f"📦  **Eneru Upgraded** v{last_seen_version} → v{current_version}\n"
            "Service is back online with the new version.",
            "success",
        )

    if shutdown_marker:
        # Marker is on-disk JSON written by an older daemon — defend
        # against malformed values (string in shutdown_at, missing
        # keys, etc.) that would otherwise raise and break startup.
        try:
            shutdown_at = int(shutdown_marker.get("shutdown_at", now))
        except (TypeError, ValueError):
            shutdown_at = now
        downtime = max(0, now - shutdown_at)
        prev_version = str(shutdown_marker.get("version", current_version))
        reason = str(shutdown_marker.get("reason", REASON_SIGNAL))

        # Pip-path upgrade BUT we also have a shutdown marker:
        # explain both via the upgrade phrasing — the version change
        # is the bigger story, the shutdown reason is secondary.
        if (last_seen_version and last_seen_version != current_version):
            return (
                f"📦  **Eneru Upgraded** v{last_seen_version} → v{current_version}\n"
                f"Resumed after {format_seconds(downtime)} downtime.",
                "success",
            )

        if reason == REASON_SEQUENCE_COMPLETE:
            return (
                f"📊  **Eneru Recovered**\n"
                f"Resumed after {format_seconds(downtime)} downtime "
                f"following a power-loss-triggered shutdown "
                f"(was v{prev_version}).",
                "success",
            )
        if reason == REASON_FATAL:
            return (
                f"🚀  **Eneru Restarted**\n"
                f"Last instance exited fatally; back up after "
                f"{format_seconds(downtime)} (was v{prev_version}).",
                "warning",
            )
        # reason == "signal" or unknown: distinguish quick restart from
        # a true cold start (manual stop, then later start).
        if downtime < RESTART_DOWNTIME_THRESHOLD_SECS:
            return (
                f"🔄  **Eneru Restarted** (downtime: "
                f"{format_seconds(downtime)})\nService is back online.",
                "info",
            )
        return (
            f"🚀  **Eneru Started** (last seen "
            f"{format_seconds(downtime)} ago)\nResumed monitoring.",
            "info",
        )

    # 3) No marker at all. Either a fresh install (no last_seen_version
    #    either) or a hard crash that didn't get to write a marker.
    if last_seen_version:
        return (
            f"🚀  **Eneru v{current_version} Started** (after crash)\n"
            f"Last clean run was v{last_seen_version}.",
            "warning",
        )
    return (
        f"🚀  **Eneru v{current_version} Started**\n"
        "Monitoring active.",
        "info",
    )


# ==============================================================================
# Event-type classifier (mirrors classify_startup; for the events table)
# ==============================================================================

# Event-type strings written to the stats events table by
# UPSGroupMonitor._emit_lifecycle_startup_notification. New types here
# do NOT need a schema bump — events.event_type is TEXT (see
# src/eneru/AGENTS.md "Stats schema evolution"). Names follow the
# UPPER_SNAKE convention used by _log_power_event.
EVENT_TYPE_DAEMON_UPGRADED = "DAEMON_UPGRADED"
EVENT_TYPE_DAEMON_RECOVERED = "DAEMON_RECOVERED"
EVENT_TYPE_DAEMON_RESTARTED = "DAEMON_RESTARTED"
EVENT_TYPE_DAEMON_RESTARTED_AFTER_FATAL = "DAEMON_RESTARTED_AFTER_FATAL"
EVENT_TYPE_DAEMON_AFTER_CRASH = "DAEMON_AFTER_CRASH"
EVENT_TYPE_DAEMON_START = "DAEMON_START"
EVENT_TYPE_DAEMON_STOP = "DAEMON_STOP"

# Notification queue categories for daemon lifecycle messages.
# Routine lifecycle notices (Started, Stopped, Restarted, Upgraded, normal
# Recovered) use ``lifecycle`` so a quick restart can supersede a prior
# pending "Service Stopped" row. Safety-critical alerts (5th-in-24h
# breakthrough warnings, crash/fatal restarts, FATAL ERROR, Monitor Crashed)
# use ``lifecycle_alert`` so a subsequent restart sweep can NEVER discard them.
NOTIFICATION_CATEGORY_LIFECYCLE = "lifecycle"
NOTIFICATION_CATEGORY_LIFECYCLE_ALERT = "lifecycle_alert"

# Rolling-window safeguard for suppressed DAEMON_RECOVERED notifications.
# ELI5: muting an occasional power-loss recovery is fine, like silencing a
# single chirp after a brief blip. Five power-loss recoveries inside 24 hours
# means something is flapping or failing — break through suppression and warn
# the operator, then reset the ledger for the next window.
RECOVERED_SUPPRESS_META_KEY = "recovered_suppressed_timestamps"
RECOVERED_SUPPRESS_LIMIT = 5
RECOVERED_SUPPRESS_WINDOW_SECS = 86400  # 24 hours


def classify_event_type(*, current_version: str,
                        shutdown_marker: Optional[dict],
                        upgrade_marker: Optional[dict],
                        last_seen_version: Optional[str],
                        now_ts: Optional[int] = None,
                        ) -> str:
    """Return the event_type string for the stats events table that
    matches what :func:`classify_startup` would have classified the
    startup as. Same priority order; lifted out so the events table
    can carry the same lifecycle-state taxonomy the user sees in the
    notification body.

    Note: a brand-new daemon (no marker, no last_seen) classifies as
    ``DAEMON_START``, which the existing ``_start_stats`` already logs.
    Caller can detect that case (``last_seen_version is None and not
    shutdown_marker and not upgrade_marker``) and skip the duplicate
    insert.
    """
    now = int(now_ts if now_ts is not None else time.time())

    if upgrade_marker:
        return EVENT_TYPE_DAEMON_UPGRADED
    if (last_seen_version and last_seen_version != current_version
            and not shutdown_marker):
        return EVENT_TYPE_DAEMON_UPGRADED

    if shutdown_marker:
        if last_seen_version and last_seen_version != current_version:
            return EVENT_TYPE_DAEMON_UPGRADED
        try:
            shutdown_at = int(shutdown_marker.get("shutdown_at", now))
        except (TypeError, ValueError):
            shutdown_at = now
        downtime = max(0, now - shutdown_at)
        reason = str(shutdown_marker.get("reason", REASON_SIGNAL))
        if reason == REASON_SEQUENCE_COMPLETE:
            return EVENT_TYPE_DAEMON_RECOVERED
        if reason == REASON_FATAL:
            return EVENT_TYPE_DAEMON_RESTARTED_AFTER_FATAL
        if downtime < RESTART_DOWNTIME_THRESHOLD_SECS:
            return EVENT_TYPE_DAEMON_RESTARTED
        return EVENT_TYPE_DAEMON_START

    if last_seen_version:
        return EVENT_TYPE_DAEMON_AFTER_CRASH
    return EVENT_TYPE_DAEMON_START


# ==============================================================================
# Coalescing helpers (Slice 4 — fold related notifications into one)
# ==============================================================================

def _extract_reason_from_body(body: str) -> Optional[str]:
    """Best-effort: pull the ``Reason: ...`` line out of an emergency
    shutdown headline body. Returns ``None`` when the convention isn't
    matched."""
    for line in str(body).splitlines():
        stripped = line.strip()
        if stripped.startswith("Reason: "):
            return stripped[len("Reason: "):]
    return None


def coalesce_recovered_with_prev_shutdown(
    store, *, downtime_secs: int, now_ts: Optional[int] = None,
    shutdown_at: Optional[int] = None,
) -> Optional[str]:
    """Fold the previous instance's pending shutdown headline + summary
    into a single richer "Recovered" body that mentions when the
    shutdown was triggered, what the trigger reason was, and the
    downtime.

    Cancels the prev-instance shutdown rows with
    ``cancel_reason='coalesced'`` so the worker doesn't deliver them
    redundantly. Returns the new body string, or ``None`` if there's
    nothing to fold (caller falls back to the classifier's default).

    The coalescing only fires when classification is "Recovered"
    (sequence_complete) — see ``UPSGroupMonitor._emit_lifecycle_startup_notification``.

    ``shutdown_at`` (Cubic P2) bounds which pending rows count as "from
    this outage". Without it, an unrelated older pending shutdown
    notification (e.g. from a previous outage that never delivered)
    would also get cancelled. Defaults to "no bound" for back-compat
    but the monitor caller passes ``shutdown_marker.shutdown_at - 60``
    so anything from before this outage is left alone.
    """
    now = int(now_ts if now_ts is not None else time.time())
    floor_ts = int(shutdown_at) - 60 if shutdown_at is not None else None

    shutdown_rows = store.find_pending_by_category(
        "shutdown", since_ts=floor_ts,
    ) or []
    summary_rows = store.find_pending_by_category(
        "shutdown_summary", since_ts=floor_ts,
    ) or []
    if not shutdown_rows and not summary_rows:
        return None

    # Prefer the headline row for richer context (it carries the
    # reason). Fall back to summary if no headline survived.
    if shutdown_rows:
        head = shutdown_rows[-1]  # most recent pending shutdown headline
        head_id, head_ts, head_body, _ = head
        reason = _extract_reason_from_body(head_body) or "power loss"
        from datetime import datetime
        shutdown_str = datetime.fromtimestamp(head_ts).strftime("%H:%M:%S")
        recovered_str = datetime.fromtimestamp(now).strftime("%H:%M:%S")
        body = (
            f"📊  **Eneru Recovered**\n"
            f"Power outage triggered shutdown at {shutdown_str} "
            f"({reason}); recovered at {recovered_str} after "
            f"{format_seconds(downtime_secs)} downtime."
        )
        store.cancel_notification(head_id, "coalesced")
        # Older shutdown rows from the same outage also get folded.
        for row in shutdown_rows[:-1]:
            store.cancel_notification(row[0], "coalesced")
        for row in summary_rows:
            store.cancel_notification(row[0], "coalesced")
        return body

    # Only summary rows are pending (the headline already shipped).
    head = summary_rows[-1]
    head_id, head_ts, _, _ = head
    from datetime import datetime
    shutdown_str = datetime.fromtimestamp(head_ts).strftime("%H:%M:%S")
    recovered_str = datetime.fromtimestamp(now).strftime("%H:%M:%S")
    body = (
        f"📊  **Eneru Recovered**\n"
        f"Shutdown completed at {shutdown_str}; recovered at "
        f"{recovered_str} after {format_seconds(downtime_secs)} downtime."
    )
    for row in summary_rows:
        store.cancel_notification(row[0], "coalesced")
    return body


def evaluate_recovered_suppression(
    store,
    *,
    now_ts: Optional[int] = None,
    limit: int = RECOVERED_SUPPRESS_LIMIT,
    window_secs: int = RECOVERED_SUPPRESS_WINDOW_SECS,
) -> Tuple[bool, int]:
    """Record a suppressed ``DAEMON_RECOVERED`` in a rolling 24h window.

    Returns ``(breakthrough, count)``:
    - ``breakthrough=False`` for recoveries 1..``limit - 1`` within
      ``window_secs`` when the ledger commit succeeds (keep suppressing,
      updated ledger persisted to ``meta.recovered_suppressed_timestamps``).
    - ``breakthrough=True, count >= limit`` when the ``limit``-th recovery
      lands within ``window_secs`` (bypass suppression, reset ledger to
      ``[]`` so the next breakthrough requires another ``limit`` recoveries).
    - ``breakthrough=True, count == 0`` (fail safe) when ``store`` is
      unavailable, reading the ledger raises, or ``set_meta`` returns
      ``False`` / raises: without a reliable ledger the 5-in-24h cap cannot
      be guaranteed, so we bypass suppression and warn instead of muting
      indefinitely.
    """
    now = int(now_ts if now_ts is not None else time.time())
    if store is None or getattr(store, "_conn", None) is None:
        return (True, 0)

    cutoff = now - int(window_secs)
    try:
        raw = store.get_meta(RECOVERED_SUPPRESS_META_KEY)
    except Exception:
        return (True, 0)

    timestamps: List[int] = []
    if raw:
        try:
            parsed = json.loads(raw)
        except (ValueError, TypeError):
            parsed = None
        if isinstance(parsed, list):
            for item in parsed:
                if isinstance(item, bool):
                    continue
                try:
                    ts = int(item)
                except (TypeError, ValueError):
                    continue
                if cutoff <= ts <= now + int(window_secs):
                    timestamps.append(ts)

    timestamps.append(now)
    count = len(timestamps)
    breakthrough = count >= int(limit)
    next_payload = "[]" if breakthrough else json.dumps(timestamps)
    try:
        committed = store.set_meta(RECOVERED_SUPPRESS_META_KEY, next_payload)
    except Exception:
        committed = False
    if committed is False and not breakthrough:
        return (True, 0)
    return (breakthrough, count)


def format_recovered_breakthrough(
    body: str,
    count: int,
    window_secs: int = RECOVERED_SUPPRESS_WINDOW_SECS,
) -> str:
    """Append the rolling-window breakthrough (or ledger-error) warning to a
    Recovered body."""
    if count <= 0:
        return (
            f"{body}\n"
            "⚠️  Suppression bypassed: could not update the 24h recovery ledger."
        )
    hours = max(1, int(window_secs) // 3600)
    return (
        f"{body}\n"
        f"⚠️  Suppression bypassed: {count} power-loss recoveries "
        f"within {hours}h."
    )


def lifecycle_notification_category(
    event_type: str,
    *,
    recovered_breakthrough: bool = False,
) -> str:
    """Choose the queue category for a startup lifecycle notification.

    Breakthrough warnings and crash/fatal notifications use
    ``lifecycle_alert`` so a later restart's routine ``lifecycle`` sweep
    cannot cancel them before delivery.
    """
    if recovered_breakthrough or event_type in (
        EVENT_TYPE_DAEMON_AFTER_CRASH,
        EVENT_TYPE_DAEMON_RESTARTED_AFTER_FATAL,
    ):
        return NOTIFICATION_CATEGORY_LIFECYCLE_ALERT
    return NOTIFICATION_CATEGORY_LIFECYCLE

