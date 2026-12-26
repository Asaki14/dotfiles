#!/usr/bin/python3
"""omp_usage.py - AI usage for omacosy-bar (bar-items.conf `codexbar` directive).

omp already fetches Claude and Codex rate limits for its own logins and caches
the reports in ~/.omp/agent/agent.db; for Gemini it queries `agy usage --json`.
This prints the requested provider in the codexbar JSON shape omacosy-bar parses:
  usage --provider claude|codex|gemini --format json ...
For claude/codex, no network calls and no tokens leave omp, and a report older
than STALE_AFTER prints nothing so the bar keeps its previous cache and dims it.
For gemini, failures print nothing to stdout for the same reason.
"""

import datetime
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time

DB = os.path.expanduser("~/.omp/agent/agent.db")
PROVIDERS = {"claude": "anthropic", "codex": "openai-codex"}
SLOTS = {"5h": "primary", "7d": "secondary", "weekly": "secondary"}
AGY_WINDOW_MINUTES = {"5h": 300, "weekly": 10080, "7d": 10080}
AGY_WINDOW_LABELS = {"5h": "5h", "weekly": "7d", "7d": "7d"}
AGY_WINDOW_ORDER = {"5h": 0, "weekly": 1, "7d": 1}
# provider -> (usage field, credit reset_type) read by the bar's aiResetRow
RESET_CREDITS = {"anthropic": ("claudeResetCredits", "claude_rate_limits"),
                 "openai-codex": ("codexResetCredits", "codex_rate_limits")}
STALE_AFTER = 900  # seconds; matches the bar's own dim threshold


def iso(ms):
    if not ms:
        return None
    stamp = datetime.datetime.fromtimestamp(ms / 1000, datetime.timezone.utc)
    return stamp.strftime("%Y-%m-%dT%H:%M:%SZ")


def iso_text(stamp):
    """Drop fractional seconds; the bar's ISO8601DateFormatter rejects them."""
    try:
        parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return None
    return parsed.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def latest_report(provider):
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    try:
        rows = con.execute(
            "SELECT value FROM cache WHERE key LIKE ?",
            (f"usage_cache:report:%:{provider}:%",)).fetchall()
    finally:
        con.close()
    reports = []
    for (value,) in rows:
        try:
            report = json.loads(value)["value"]
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(report, dict) and report.get("fetchedAt"):
            reports.append(report)
    return max(reports, key=lambda r: r["fetchedAt"], default=None)


def window(limit):
    amount = limit.get("amount") or {}
    win = limit.get("window") or {}
    used = amount.get("used")
    if used is None or amount.get("unit") != "percent":
        return None
    out = {"usedPercent": round(used)}
    if win.get("durationMs"):
        out["windowMinutes"] = int(win["durationMs"] // 60000)
    if win.get("resetsAt"):
        out["resetsAt"] = iso(win["resetsAt"])
    return out


def usage(provider, report):
    result = {}
    extra = []
    seen_groups = set()
    for limit in report.get("limits") or []:
        scope = limit.get("scope") or {}
        group = scope.get("sharedGroup")
        if group:
            if group in seen_groups:
                continue
            seen_groups.add(group)
        win = window(limit)
        if win is None:
            continue
        slot = SLOTS.get(scope.get("windowId")) if scope.get("shared", True) else None
        if slot and slot not in result:
            result[slot] = win
        else:
            extra.append({"id": limit.get("id", ""), "title": limit.get("label", ""), "window": win})
    if extra:
        result["extraRateWindows"] = extra
    plan = (report.get("metadata") or {}).get("planType")
    if plan:
        result["loginMethod"] = plan
    credits = (report.get("resetCredits") or {}).get("credits") or []
    tag = RESET_CREDITS.get(provider)
    if tag and credits:
        result[tag[0]] = {"credits": [
            {"reset_type": tag[1], "status": c.get("status"),
             "remaining_count": c.get("remainingCount") or 1,
             "expires_at": iso_text(c.get("expiresAt"))}
            for c in credits]}
    return result


def find_agy():
    found = shutil.which("agy")
    if found:
        return found
    for candidate in (
        os.path.expanduser("~/.local/bin/agy"),
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
    ):
        if os.access(candidate, os.X_OK):
            return candidate
    return None


def parse_timeout(argv, default=20):
    if "--web-timeout" not in argv[:-1]:
        return default
    raw = argv[argv.index("--web-timeout") + 1]
    try:
        value = float(raw)
    except ValueError:
        return default
    return max(5, min(60, value))


def agy_window(bucket):
    rem = bucket.get("remaining_fraction")
    if rem is None or isinstance(rem, bool) or not isinstance(rem, (int, float)):
        return None
    used = max(0, min(100, round((1.0 - float(rem)) * 100)))
    out = {"usedPercent": used}
    win_key = (bucket.get("window") or "").strip().lower()
    if win_key in AGY_WINDOW_MINUTES:
        out["windowMinutes"] = AGY_WINDOW_MINUTES[win_key]
    reset = iso_text(bucket.get("reset_time"))
    if reset:
        out["resetsAt"] = reset
    return out


def agy_usage(payload):
    if not isinstance(payload, dict) or payload.get("status") != "SUCCESS":
        return None
    groups = ((payload.get("command") or {}).get("data") or {}).get("groups") or []
    result = {}
    extra = []
    for group in groups:
        if not isinstance(group, dict):
            continue
        group_name = (group.get("name") or "").strip()
        is_gemini = "gemini" in group_name.lower()
        buckets = [b for b in (group.get("buckets") or []) if isinstance(b, dict)]
        buckets.sort(
            key=lambda b: AGY_WINDOW_ORDER.get((b.get("window") or "").strip().lower(), 99)
        )
        for bucket in buckets:
            win = agy_window(bucket)
            if win is None:
                continue
            win_key = (bucket.get("window") or "").strip().lower()
            if is_gemini:
                if win_key == "5h" and "primary" not in result:
                    result["primary"] = win
                elif win_key in ("weekly", "7d") and "secondary" not in result:
                    result["secondary"] = win
                else:
                    extra.append({
                        "id": bucket.get("id", ""),
                        "title": bucket.get("name") or win_key or "Window",
                        "window": win,
                    })
            else:
                low = group_name.lower()
                prefix = "Claude/GPT" if ("claude" in low and "gpt" in low) else (group_name or "Extra")
                suffix = AGY_WINDOW_LABELS.get(win_key, win_key)
                title = f"{prefix} {suffix}".strip()
                extra.append({
                    "id": bucket.get("id", ""),
                    "title": title,
                    "window": win,
                })
    if extra:
        result["extraRateWindows"] = extra
    return result or None


def fetch_agy(timeout):
    agy = find_agy()
    if agy is None:
        print("omp_usage: agy CLI not found", file=sys.stderr)
        return None
    try:
        proc = subprocess.run(
            [agy, "usage", "--json"],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"omp_usage: agy usage failed: {exc}", file=sys.stderr)
        return None
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip()
        msg = f"omp_usage: agy usage exited {proc.returncode}"
        if detail:
            msg += f": {detail}"
        print(msg, file=sys.stderr)
        return None
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        print(f"omp_usage: invalid agy JSON: {exc}", file=sys.stderr)
        return None
    data = agy_usage(payload)
    if data is None:
        print("omp_usage: agy returned no usable quota data", file=sys.stderr)
        return None
    return data


def main(argv):
    name = argv[argv.index("--provider") + 1] if "--provider" in argv[:-1] else None
    if name == "gemini":
        data = fetch_agy(parse_timeout(argv))
        if data is None:
            return 1
        print(json.dumps([{"provider": "gemini", "source": "agy", "usage": data}]))
        return 0
    provider = PROVIDERS.get(name)
    if provider is None:
        print(f"omp_usage: unsupported provider {name!r}", file=sys.stderr)
        return 1
    report = latest_report(provider)
    if report is None:
        print(f"omp_usage: omp has no {provider} usage report", file=sys.stderr)
        return 1
    if time.time() - report["fetchedAt"] / 1000 > STALE_AFTER:
        print(f"omp_usage: {provider} report is stale", file=sys.stderr)
        return 1
    print(json.dumps([{"provider": name, "source": "omp", "usage": usage(provider, report)}]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
