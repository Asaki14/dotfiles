#!/usr/bin/env python3
"""Emit local Antigravity (agy) transcript cache hit rate and estimated TPS JSON."""

from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import subprocess
import sys
import time
from typing import Any

BRAIN_DIR = pathlib.Path.home() / ".gemini" / "antigravity-cli" / "brain"
ADVISOR_STALE_SEC = max(60, int(os.environ.get("AGY_ADVISOR_TIMEOUT") or "45") + 30)


def parse_iso(text: Any) -> float | None:
    if not text or not isinstance(text, str):
        return None
    try:
        return dt.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def pid_alive(pid: Any) -> bool:
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def read_advisor(artifact_dir: pathlib.Path | None) -> dict[str, Any]:
    if os.environ.get("AGY_ADVISOR_DISABLED") == "1":
        return {"enabled": False}
    if artifact_dir is None:
        return {"enabled": True, "status": "idle", "label": "adv"}
    state_path = artifact_dir / "scratch" / ".advisor_state.json"
    if not state_path.is_file():
        return {"enabled": True, "status": "idle", "label": "adv"}
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"enabled": True, "status": "idle", "label": "adv"}
    if not isinstance(state, dict):
        return {"enabled": True, "status": "idle", "label": "adv"}

    status = str(state.get("status") or "idle")
    if status == "running":
        started = int(state.get("startedAt") or 0)
        if not (pid_alive(state.get("pid")) and (time.time() - started) <= ADVISOR_STALE_SEC):
            status = "error"
    if state.get("pendingNote"):
        status = "findings"

    labels = {
        "running": "adv ⋯",
        "findings": "adv !",
        "lgtm": "adv ✓",
        "delivered": "adv ✓",
        "error": "adv ✕",
        "idle": "adv",
    }
    return {
        "enabled": True,
        "status": status,
        "label": labels.get(status, "adv"),
    }


def read_transcript() -> tuple[dict[str, Any], pathlib.Path | None]:
    if not BRAIN_DIR.is_dir():
        return {"available": False, "error": "brain dir missing"}, None

    candidates = list(BRAIN_DIR.glob("*/.system_generated/logs/transcript.jsonl"))
    if not candidates:
        return {"available": False, "error": "no transcript found"}, None

    latest = max(candidates, key=lambda p: p.stat().st_mtime)
    artifact_dir = latest.parents[2] if len(latest.parents) >= 3 else None
    total_in = 0
    total_cache = 0
    rows: list[dict[str, Any]] = []

    try:
        with latest.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except json.JSONDecodeError:
                    continue
                rows.append(row)
                if "input_tokens" not in row and "cache_read_tokens" not in row:
                    continue
                total_in += int(row.get("input_tokens") or 0)
                total_cache += int(row.get("cache_read_tokens") or 0)
    except OSError as exc:
        return {"available": False, "error": str(exc)}, artifact_dir

    # Estimate end-to-end output throughput (tok/s) from model response -> immediate model step timestamps.
    tps_samples: list[tuple[int, float]] = []
    for idx, row in enumerate(rows):
        if row.get("type") != "PLANNER_RESPONSE":
            continue
        out = int(row.get("output_tokens") or 0)
        if out <= 0 or idx + 1 >= len(rows):
            continue
        nxt = rows[idx + 1]
        if nxt.get("source") != "MODEL":
            continue
        t0 = parse_iso(row.get("created_at"))
        t1 = parse_iso(nxt.get("created_at"))
        if t0 is None or t1 is None:
            continue
        elapsed = t1 - t0
        if 0 < elapsed <= 300:
            tps_samples.append((out, elapsed))

    tps = None
    if tps_samples:
        recent = tps_samples[-3:]
        sum_out = sum(item[0] for item in recent)
        sum_dt = sum(item[1] for item in recent)
        if sum_dt > 0:
            tps = round(sum_out / sum_dt, 1)

    denom = total_in + total_cache
    hit_pct = round(100.0 * total_cache / denom, 1) if denom > 0 else 0.0
    return (
        {
            "available": True,
            "hit_pct": hit_pct,
            "tps": tps,
        },
        artifact_dir,
    )


def is_agy_active() -> bool:
    try:
        proc = subprocess.run(
            ["ps", "-axo", "args"],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        if proc.returncode != 0:
            return False
        for line in proc.stdout.splitlines():
            if "/agy acp" in line or line.startswith("agy acp"):
                return True
        return False
    except (OSError, subprocess.SubprocessError):
        return False


def main() -> int:
    transcript, artifact_dir = read_transcript()
    out = {
        "active": is_agy_active(),
        "transcript": transcript,
        "advisor": read_advisor(artifact_dir),
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
