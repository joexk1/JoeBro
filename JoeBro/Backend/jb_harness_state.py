"""Read harness status on the machine that owns the provider session.

The broker runs this file's source with the harness's normal user environment.
Only parsed quota, model capabilities, and completion state leave that machine.
"""
import json
import os
import pathlib
import subprocess
import sys
from datetime import datetime, timedelta


def windows(report):
    rates = report.get("rateLimitsByLimitId") or {}
    rates = rates.get("codex") or report.get("rateLimits") or report
    if (rates.get("limitId") or rates.get("limit_id")) not in (None, "codex"):
        return {}
    result = {}
    for role, fallback in (("primary", 300), ("secondary", 10080)):
        data = rates.get(role) or {}
        used = data.get("usedPercent", data.get("used_percent"))
        duration = data.get("windowDurationMins", data.get("window_minutes")) or fallback
        if isinstance(used, (int, float)) and duration in (300, 10080):
            result["five_hour" if duration == 300 else "seven_day"] = {
                "used": max(0, min(1, used / 100)), "resets": data.get("resetsAt", data.get("resets_at")),
            }
    return result


def _timestamp(value):
    try:
        if isinstance(value, (int, float)):
            return value / 1000 if value > 100_000_000_000 else value
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError, TypeError):
        return None


def _run(*argv):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=7)
        return p.stdout if p.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _json(*argv):
    try:
        return json.loads(_run(*argv))
    except ValueError:
        return {}


def _tail(path):
    with path.open("rb") as f:
        f.seek(max(0, path.stat().st_size - 384 * 1024))
        for line in reversed(f.read().splitlines()):
            try:
                row = json.loads(line)
                if row.get("type") == "event_msg":
                    yield row.get("timestamp"), row.get("payload") or {}
            except (ValueError, AttributeError):
                continue


def _codex(req):
    root = pathlib.Path(os.environ.get("CODEX_HOME") or pathlib.Path.home() / ".codex") / "sessions"
    wanted = set(req.get("child_ids") or ())
    parents = set(req.get("parent_ids") or ())
    result = {"finished_children": [], "finished_parents": {}}
    today = datetime.now().date()
    days = {today - timedelta(days=i) for i in range(8)}
    for sid in wanted | parents:
        if len(sid) == 36 and sid[14:15] == "7":
            try:
                local_day = datetime.fromtimestamp(int(sid.replace("-", "")[:12], 16) / 1000).date()
                days.update((local_day, local_day - timedelta(days=1), local_day + timedelta(days=1)))
            except (ValueError, OverflowError, OSError):
                continue
    candidates = (file for day in days for file in
                  (root / day.strftime("%Y/%m/%d")).glob("rollout-*.jsonl"))
    files = sorted(candidates, key=lambda p: p.stat().st_mtime, reverse=True)
    for index, file in enumerate(files):
        child = next((sid for sid in wanted if file.stem.endswith(sid)), None)
        parent = next((sid for sid in parents if file.stem.endswith(sid)), None)
        find_limits = index < 12 and not result.get("limits")
        if not (parent or child or find_limits):
            continue
        try:
            for stamp, event in _tail(file):
                if not isinstance(event, dict):
                    continue
                kind = event.get("type")
                # Reverse order: a newer start always fences off previous errors.
                if parent and kind in ("task_complete", "turn_aborted", "task_started", "user_message"):
                    if kind in ("task_complete", "turn_aborted") and stamp:
                        error = event.get("error") or {}
                        message = error.get("message") if isinstance(error, dict) else error
                        try:
                            result["finished_parents"][parent] = {
                                "at": datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp(),
                                "notice": str(message or "")[:300]}
                        except (TypeError, ValueError, AttributeError):
                            pass
                    parents.remove(parent)
                    parent = None
                if child and kind in ("task_complete", "turn_aborted", "task_started"):
                    if kind != "task_started":
                        result["finished_children"].append(child)
                    wanted.remove(child)
                    child = None
                if find_limits and kind == "token_count" and event.get("rate_limits"):
                    snapshot = windows(event["rate_limits"])
                    if snapshot:
                        result["limits"] = snapshot
                        result["limits_time"] = file.stat().st_mtime
                        find_limits = False
                if not (parent or child or find_limits):
                    break
        except OSError:
            continue
    return result


def _agy(req):
    usage = _json("agy", "usage", "--json")
    groups = {}
    for group in ((usage.get("command") or {}).get("data") or {}).get("groups", []):
        name = "claude" if "claude" in group["name"].lower() else "gemini"
        groups[name] = {{"5h": "five_hour", "weekly": "seven_day"}[b["window"]]: {
            "used": max(0, min(1, 1 - b["remaining_fraction"])), "resets": _timestamp(b.get("reset_time")),
        } for b in group.get("buckets", []) if b.get("window") in ("5h", "weekly")
           and isinstance(b.get("remaining_fraction"), (float, int))}
    models = [l.partition("\t")[0] for l in _run("agy", "models").splitlines() if "\t" in l]
    return {"limit_groups": groups, "models": models}


def _opencode(req):
    directory = "location[directory]=" + req["cwd"]
    usage = _json("opencode", "api", "--param", directory, "GET", "/api/experimental/usage/limits")
    go = (usage.get("data") or {}).get("go") or {}
    limits = {}
    for key, name in (("rolling", "five_hour"), ("weekly", "seven_day"), ("monthly", "monthly")):
        meter = go.get(key) or {}
        percent = meter.get("percent")
        if isinstance(percent, (float, int)):
            limits[name] = {"used": 1 if meter.get("limited") else max(0, min(1, percent / 100)),
                            "resets": _timestamp(meter.get("resetsAt"))}
    catalog = _json("opencode", "api", "--param", directory, "GET", "/api/model")
    variants = {}
    for item in catalog.get("data") or []:
        if isinstance(item, dict) and item.get("providerID") and item.get("id"):
            variants[item["providerID"] + "/" + item["id"]] = [v["id"] for v in item.get("variants") or []
                                                                if isinstance(v, dict) and v.get("id")]
    return {"limits": limits, "variants": variants}


if __name__ == "__main__":
    req = json.loads(sys.argv[1])
    probe = {"agy": _agy, "codex": _codex, "opencode": _opencode}.get(req["harness"])
    print(json.dumps(probe(req) if probe else {}))
