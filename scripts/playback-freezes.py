#!/usr/bin/env python3
"""Count how often a film froze, from the app's own diagnostic log.

    scripts/playback-freezes.py build/fixture-simulator-check/iphone/app-diagnostics.jsonl

A freeze is a wait for data after the film was already playing. The start of a stream, a seek, a
quality change and resuming after a pause are not freezes. A freeze counts even if the viewer or the app
cuts it short, or the log ends during it. A change the app made by itself is listed with how long the
film then stood still. Times count from the first request to play. Each launch of the app is listed separately. Lengths come
from the app's clock (`waited_ms`), or are whole seconds for a freeze that was cut short. Start times are
whole seconds, as the log stores them. Older parts of the log (`app-diagnostics.jsonl.1` and so on) are
read too when they are beside it.
"""
from __future__ import annotations

import datetime
import json
import sys
from pathlib import Path

RESTARTS = {"item_loaded", "user_seek", "quality_change", "retry", "remote_reopen", "start_streaming",
            "play_requested", "adaptive_bitrate_change", "failure_surfaced", "startup_deadline_retry",
            "session_expired_reopen"}


def cut_short(run: dict, since: int) -> None:
    """Record a wait that ended without the event that gives its length."""
    if run["waiting"] is not None and since > run["waiting"]:
        run["freezes"].append((run["waiting"], since - run["waiting"]))
    run["waiting"] = None


def summarize(events: list[dict]) -> list[dict]:
    runs: dict[str, dict] = {}
    for event in events:
        name, fields = event["name"].removeprefix("playback."), event.get("fields", {})
        if event["name"] == name:
            continue  # Not about playback.
        at = datetime.datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00")).timestamp()
        run = runs.setdefault(str(fields.get("process_run_id")),
                              {"began": at, "picture": None, "played": False, "waiting": None, "restarted": None,
                               "freezes": [], "events": []})
        run["last"] = since = round(at - run["began"])
        if name == "time_control_status":
            if fields["status"] == "playing":
                run["picture"] = since if run["picture"] is None else run["picture"]
                run["played"] = True  # The length of the wait that just ended comes in the next event.
                if run["restarted"] is not None:
                    run["events"].append(f"{since} s: plays again, {since - run['restarted']} s after the change")
                    run["restarted"] = None
            else:
                cut_short(run, since)
                run["waiting"] = since if run["played"] and fields["status"].startswith("waiting") else None
        elif name == "stall_watchdog_cancelled" and run["waiting"] is not None:
            run["freezes"].append((run["waiting"], round(fields.get("waited_ms", 0) / 1000, 1)))
            run["waiting"] = None
        elif name in RESTARTS:
            cut_short(run, since)
            run["played"] = False
        if name == "adaptive_bitrate_change":
            run["events"].append(f"{since} s: {fields['from_kbps']} to {fields['to_kbps']} kbps ({fields['reason']})")
            run["restarted"] = since
        elif name == "failure_surfaced":
            after = "" if run["restarted"] is None else f", {since - run['restarted']} s after the change"
            run["events"].append(f"{since} s: failed{after}")
            run["restarted"] = None
        elif name == "stall_watchdog_deferred":
            run["events"].append(f"{since} s: still waiting, data arriving")
        elif name in ("startup_deadline_retry", "session_expired_reopen"):
            run["events"].append(f"{since} s: the app reopened the stream ({name})")
    for run in runs.values():
        if run["waiting"] is not None:
            run["events"].append(f"{run['last']} s: still frozen when the log ends")
            cut_short(run, run["last"])
    return list(runs.values())


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    log = Path(sys.argv[1])
    older = sorted(log.parent.glob(f"{log.name}.*[0-9]"), key=lambda part: -int(part.suffix[1:]))
    lines = [line for part in (*older, log) for line in part.read_text().splitlines()]
    for run in summarize([json.loads(line) for line in lines if line.strip()]):
        lengths = [seconds for _, seconds in run["freezes"]]
        print("never played" if run["picture"] is None else f"first picture at {run['picture']} s")
        print(f"  {len(lengths)} freezes in {run['last']} s, {sum(lengths):.1f} s frozen, longest {max(lengths, default=0)} s")
        print("  " + (", ".join(f"{seconds} s at {at}" for at, seconds in run["freezes"]) or "none"))
        for event in run["events"]:
            print(f"  {event}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
