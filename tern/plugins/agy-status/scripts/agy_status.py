#!/usr/bin/env python3
"""Emit local Antigravity (agy) transcript metrics, composer prediction, and handoff state."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import pathlib
import sqlite3
import subprocess
import sys
import time
import urllib.parse
from typing import Any

BRAIN_DIR = pathlib.Path.home() / ".gemini" / "antigravity-cli" / "brain"
CONVERSATION_DB = pathlib.Path.home() / ".gemini" / "antigravity-cli" / "conversation_summaries.db"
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


def _norm_path(raw: str | None) -> str:
    if not raw:
        return ""
    text = raw.strip()
    if text.startswith("file://"):
        text = urllib.parse.unquote(urllib.parse.urlparse(text).path)
    try:
        return str(pathlib.Path(text).expanduser().resolve()).rstrip("/")
    except OSError:
        return text.rstrip("/")


def _workspace_matches(workspace_uris: Any, target_cwd: str) -> bool:
    if not target_cwd or not workspace_uris:
        return False
    try:
        uris = json.loads(workspace_uris) if isinstance(workspace_uris, str) else workspace_uris
    except json.JSONDecodeError:
        return False
    if not isinstance(uris, list):
        return False
    return any(_norm_path(str(u)) == target_cwd for u in uris)


def _transcript_for(conv_id: str) -> pathlib.Path | None:
    if not conv_id:
        return None
    p = BRAIN_DIR / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
    return p if p.is_file() else None


def resolve_transcript(cwd: str | None, title: str | None) -> pathlib.Path | None:
    norm_cwd = _norm_path(cwd)
    clean_title = (title or "").strip()
    if clean_title.lower() in {"agy", "antigravity"} or clean_title.startswith(("/", "~")):
        clean_title = ""

    if (norm_cwd or clean_title) and CONVERSATION_DB.is_file():
        try:
            con = sqlite3.connect(f"file:{CONVERSATION_DB}?mode=ro", uri=True, timeout=1.0)
            try:
                rows = con.execute(
                    """
                    SELECT conversation_id, title, workspace_uris
                    FROM conversation_summaries
                    WHERE non_top_level = 0
                    ORDER BY last_modified_time DESC
                    LIMIT 50
                    """
                ).fetchall()
            finally:
                con.close()
        except sqlite3.Error:
            rows = []

        # Priority 1: exact title + cwd match.
        if clean_title and norm_cwd:
            for cid, r_title, ws_uris in rows:
                if (r_title or "").strip() == clean_title and _workspace_matches(ws_uris, norm_cwd):
                    found = _transcript_for(str(cid))
                    if found:
                        return found

        # Priority 2: exact title match.
        if clean_title:
            for cid, r_title, _ in rows:
                if (r_title or "").strip() == clean_title:
                    found = _transcript_for(str(cid))
                    if found:
                        return found

        # Priority 3: most recently modified conversation in the same workspace.
        if norm_cwd:
            for cid, _, ws_uris in rows:
                if _workspace_matches(ws_uris, norm_cwd):
                    found = _transcript_for(str(cid))
                    if found:
                        return found

    candidates = list(BRAIN_DIR.glob("*/.system_generated/logs/transcript.jsonl"))
    if not candidates:
        return None
    return max(candidates, key=lambda p: p.stat().st_mtime)


def read_transcript(cwd: str | None = None, title: str | None = None) -> tuple[dict[str, Any], pathlib.Path | None, int]:
    if not BRAIN_DIR.is_dir():
        return {"available": False, "error": "brain dir missing"}, None, -1

    latest = resolve_transcript(cwd, title)
    if latest is None:
        return {"available": False, "error": "no transcript found"}, None, -1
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
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--cwd", default="")
    parser.add_argument("--title", default="")
    args, _ = parser.parse_known_args()

    transcript, artifact_dir, latest_user_step = read_transcript(
        cwd=args.cwd or None,
        title=args.title or None,
    )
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
