#!/usr/bin/env python3
"""Count how often a film froze, from the app's own diagnostic log.

    scripts/playback-freezes.py build/fixture-simulator-check/iphone/app-diagnostics.jsonl

A freeze is a wait for data after the film was already playing. The start of a stream, a seek, a
quality change and a pause are not freezes. Each launch of the app is listed separately. Lengths come
from the app's clock (`waited_ms`); start times are whole seconds, as the log stores them.
"""
from __future__ import annotations

import datetime
import json
import sys
from pathlib import Path

RESTARTS = {"playback.item_loaded", "playback.user_seek", "playback.quality_change",
            "playback.retry", "playback.remote_reopen", "playback.start_streaming"}


def summarize(events: list[dict]) -> list[dict]:
    runs: dict[str, dict] = {}
    for event in events:
        name, fields = event["name"], event.get("fields", {})
        at = datetime.datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00")).timestamp()
        run = runs.setdefault(str(fields.get("process_run_id")),
                              {"started": None, "played": False, "waiting": None, "freezes": [], "events": []})
        since = round(at - run["started"]) if run["started"] is not None else 0
        if name == "playback.time_control_status":
            if fields["status"] == "playing":
                run["started"] = at if run["started"] is None else run["started"]
                run["played"] = True  # The length of the wait that just ended comes in the next event.
            else:
                run["waiting"] = since if run["played"] and fields["status"].startswith("waiting") else None
        elif name == "playback.stall_watchdog_cancelled" and run["waiting"] is not None:
            run["freezes"].append((run["waiting"], round(fields.get("waited_ms", 0) / 1000, 1)))
            run["waiting"] = None
        elif name in ("playback.adaptive_bitrate_change", "playback.failure_surfaced"):
            if run["waiting"] is not None:  # The app gave up on this wait, so nothing logs its length.
                run["freezes"].append((run["waiting"], since - run["waiting"]))
            run["played"], run["waiting"] = False, None
        elif name in RESTARTS:
            run["played"], run["waiting"] = False, None
        if name == "playback.adaptive_bitrate_change":
            run["events"].append(f"{since} s: {fields['from_kbps']} to {fields['to_kbps']} kbps ({fields['reason']})")
        elif name in ("playback.failure_surfaced", "playback.stall_watchdog_deferred"):
            run["events"].append(f"{since} s: {name.removeprefix('playback.')}")
        run["last"] = since
    return [run for run in runs.values() if run["started"] is not None]


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    lines = Path(sys.argv[1]).read_text().splitlines()
    for run in summarize([json.loads(line) for line in lines if line.strip()]):
        lengths = [seconds for _, seconds in run["freezes"]]
        print(f"{len(lengths)} freezes in {run['last']} s, {sum(lengths):.1f} s frozen, longest {max(lengths, default=0)} s")
        print("  " + (", ".join(f"{seconds} s at {at}" for at, seconds in run["freezes"]) or "none"))
        for event in run["events"]:
            print(f"  {event}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
