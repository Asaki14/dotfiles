#!/usr/bin/env python3
"""Emit local Antigravity (agy) transcript cache/token metrics and cached quota JSON."""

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
CACHE_DIR = pathlib.Path.home() / ".cache" / "tern-agy-status"
USAGE_CACHE = CACHE_DIR / "usage.json"
USAGE_TTL_SECONDS = 300


def fmt_tokens(value: int) -> str:
    if value >= 1_000_000:
        return f"{value / 1_000_000:.2f}M"
    if value >= 1_000:
        return f"{value / 1_000:.1f}K"
    return str(value)


def fmt_reset(iso_text: str) -> str:
    if not iso_text:
        return ""
    try:
        target = dt.datetime.fromisoformat(iso_text.replace("Z", "+00:00"))
        now = dt.datetime.now(dt.timezone.utc)
        delta = max(0, int((target - now).total_seconds()))
        days, rem = divmod(delta, 86400)
        hours, rem = divmod(rem, 3600)
        mins = rem // 60
        if days > 0:
            return f"{days}d {hours}h"
        if hours > 0:
            return f"{hours}h {mins}m"
        return f"{mins}m"
    except ValueError:
        return iso_text


def parse_iso(text: Any) -> float | None:
    if not text or not isinstance(text, str):
        return None
    try:
        return dt.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def read_transcript() -> dict[str, Any]:
    if not BRAIN_DIR.is_dir():
        return {"available": False, "error": "brain dir missing"}

    candidates = list(BRAIN_DIR.glob("*/.system_generated/logs/transcript.jsonl"))
    if not candidates:
        return {"available": False, "error": "no transcript found"}

    latest = max(candidates, key=lambda p: p.stat().st_mtime)
    total_in = 0
    total_cache = 0
    total_out = 0
    turns = 0
    last_model = ""
    last_in = 0
    last_cache = 0
    last_out = 0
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
                inp = int(row.get("input_tokens") or 0)
                cac = int(row.get("cache_read_tokens") or 0)
                out = int(row.get("output_tokens") or 0)
                total_in += inp
                total_cache += cac
                total_out += out
                last_in = inp
                last_cache = cac
                last_out = out
                if row.get("model"):
                    last_model = str(row["model"])
                turns += 1
    except OSError as exc:
        return {"available": False, "error": str(exc)}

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
    last_ctx = last_in + last_cache
    return {
        "available": True,
        "conv_id": latest.parent.parent.parent.name,
        "mtime": int(latest.stat().st_mtime),
        "model": last_model,
        "turns": turns,
        "hit_pct": hit_pct,
        "tps": tps,
        "last_ctx": last_ctx,
        "last_ctx_fmt": fmt_tokens(last_ctx),
        "total_in": total_in,
        "total_in_fmt": fmt_tokens(total_in),
        "total_cache": total_cache,
        "total_cache_fmt": fmt_tokens(total_cache),
        "total_out": total_out,
        "total_out_fmt": fmt_tokens(total_out),
        "total_fmt": fmt_tokens(total_in + total_cache + total_out),
    }


def read_cached_usage() -> dict[str, Any]:
    if not USAGE_CACHE.is_file():
        return {"available": False}
    try:
        data = json.loads(USAGE_CACHE.read_text(encoding="utf-8"))
        if isinstance(data, dict) and data.get("available"):
            data["reset_in"] = fmt_reset(str(data.get("reset_at") or ""))
            data["age_s"] = max(0, int(time.time()) - int(data.get("fetched_at") or 0))
            data["stale"] = data["age_s"] > USAGE_TTL_SECONDS
            return data
    except (OSError, json.JSONDecodeError):
        pass
    return {"available": False}


def fetch_usage() -> dict[str, Any]:
    prev = read_cached_usage()
    try:
        proc = subprocess.run(
            ["agy", "usage"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        if prev.get("available"):
            prev["stale"] = True
            prev["error"] = str(exc)
            return prev
        return {"available": False, "error": str(exc)}

    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip().splitlines()[0]
        if prev.get("available"):
            prev["stale"] = True
            prev["error"] = msg
            return prev
        return {"available": False, "error": msg}

    items: list[dict[str, Any]] = []
    for raw in proc.stdout.splitlines():
        parts = [p.strip() for p in raw.split("\t")]
        if len(parts) < 3:
            continue
        group, label, pct_raw = parts[0], parts[1], parts[2]
        reset_at = parts[3] if len(parts) >= 4 else ""
        pct_num = None
        if pct_raw.endswith("%"):
            try:
                pct_num = float(pct_raw[:-1])
            except ValueError:
                pct_num = None
        if pct_num is None:
            continue
        items.append(
            {
                "group": group,
                "label": label,
                "pct": pct_num,
                "reset_at": reset_at,
                "reset_in": fmt_reset(reset_at),
            }
        )

    if not items:
        if prev.get("available"):
            prev["stale"] = True
            prev["error"] = "empty agy usage output"
            return prev
        return {"available": False, "error": "empty agy usage output"}

    primary = items[0]
    payload: dict[str, Any] = {
        "available": True,
        "fetched_at": int(time.time()),
        "group": primary["group"],
        "label": primary["label"],
        "pct": primary["pct"],
        "reset_at": primary["reset_at"],
        "reset_in": primary["reset_in"],
        "items": items,
        "stale": False,
    }
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = USAGE_CACHE.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, USAGE_CACHE)
    except OSError:
        pass
    return payload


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
    refresh_usage = "--refresh-usage" in sys.argv[1:]
    usage = fetch_usage() if refresh_usage else read_cached_usage()
    if not refresh_usage and not usage.get("available"):
        # Populate once if missing
        usage = fetch_usage()
    out = {
        "active": is_agy_active(),
        "transcript": read_transcript(),
        "usage": usage,
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
