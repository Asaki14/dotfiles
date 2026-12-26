#!/usr/bin/env python3
"""Emit local Antigravity (agy) transcript metrics, composer prediction, and handoff state."""

from __future__ import annotations

import datetime as dt
import json
import pathlib
import subprocess
import sys
import time
from typing import Any

BRAIN_DIR = pathlib.Path.home() / ".gemini" / "antigravity-cli" / "brain"
HANDOFF_READY_PATH = pathlib.Path.home() / ".omp" / "agent" / "cache" / "agy-handoff-ready.json"
PREDICTION_MAX_AGE_SEC = 1800
HANDOFF_MAX_AGE_SEC = 1800


def parse_iso(text: Any) -> float | None:
    if not text or not isinstance(text, str):
        return None
    try:
        return dt.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def read_transcript() -> tuple[dict[str, Any], pathlib.Path | None, int]:
    if not BRAIN_DIR.is_dir():
        return {"available": False, "error": "brain dir missing"}, None, -1

    candidates = list(BRAIN_DIR.glob("*/.system_generated/logs/transcript.jsonl"))
    if not candidates:
        return {"available": False, "error": "no transcript found"}, None, -1

    latest = max(candidates, key=lambda p: p.stat().st_mtime)
    artifact_dir = latest.parents[2] if len(latest.parents) >= 3 else None
    total_in = 0
    total_cache = 0
    rows: list[dict[str, Any]] = []
    latest_user_step = -1

    try:
        with latest.open("r", encoding="utf-8") as fh:
            for idx, line in enumerate(fh):
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except json.JSONDecodeError:
                    continue
                rows.append(row)
                if row.get("type") == "USER_INPUT" or row.get("source") == "USER":
                    raw_si = row.get("step_index")
                    latest_user_step = int(raw_si) if raw_si is not None else idx
                if "input_tokens" not in row and "cache_read_tokens" not in row:
                    continue
                total_in += int(row.get("input_tokens") or 0)
                total_cache += int(row.get("cache_read_tokens") or 0)
    except OSError as exc:
        return {"available": False, "error": str(exc)}, artifact_dir, latest_user_step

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
        latest_user_step,
    )


def read_prediction(artifact_dir: pathlib.Path | None, latest_user_step: int) -> dict[str, Any] | None:
    if artifact_dir is None:
        return None
    pred_path = artifact_dir / "scratch" / ".composer_prediction.json"
    if not pred_path.is_file():
        return None
    try:
        data = json.loads(pred_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None

    text = str(data.get("text") or "").strip()
    if not text:
        return None
    created = int(data.get("createdAt") or 0)
    if created and (time.time() - created) > PREDICTION_MAX_AGE_SEC:
        return None
    raw_ts = data.get("turnStartStep")
    pred_turn = int(raw_ts) if raw_ts is not None else -1
    if latest_user_step > pred_turn:
        return None

    return {
        "text": text,
        "path": str(pred_path),
        "turn_start_step": pred_turn,
    }


def read_handoff() -> dict[str, Any] | None:
    if not HANDOFF_READY_PATH.is_file():
        return None
    try:
        data = json.loads(HANDOFF_READY_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    conv_id = str(data.get("conversationId") or "").strip()
    created = int(data.get("createdAt") or 0)
    if not conv_id or (created and (time.time() - created) > HANDOFF_MAX_AGE_SEC):
        return None
    return {
        "conversation_id": conv_id,
        "title": str(data.get("title") or "Handoff"),
        "cwd": str(data.get("cwd") or ""),
        "resume_command": str(data.get("resumeCommand") or f"agy --resume {conv_id}"),
        "created_at": created,
    }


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
    transcript, artifact_dir, latest_user_step = read_transcript()
    out = {
        "active": is_agy_active(),
        "transcript": transcript,
        "prediction": read_prediction(artifact_dir, latest_user_step),
        "handoff": read_handoff(),
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
