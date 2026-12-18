"""CodexBar のような使用量表示。ローカルのファイルだけを読む。通信も認証情報の読み取りもしない。

Codex   ~/.codex/sessions の rollout にある token_count イベントの rate_limits
Claude  statusline.py が保存した rate_limits（Claude Code CLI のステータスライン経由）
        と、会話ログに残る「上限到達」(rate_limit_info rejected) の記録
"""

import contextlib
import datetime
import json
import os
import time
from pathlib import Path

HOME = Path.home()
CACHE = Path(os.environ.get("XDG_CACHE_HOME", HOME / ".cache")) / "session-desk"
CLAUDE_CACHE = CACHE / "claude-rate-limits.json"


def window_name(minutes):
    if not minutes:
        return "枠"
    if minutes <= 360:
        return "%d時間" % round(minutes / 60)
    if minutes >= 10000:
        return "週"
    return "%d日" % round(minutes / 1440)


def epoch(value):
    if isinstance(value, (int, float)):
        return float(value) / (1000 if value > 1e11 else 1)
    if isinstance(value, str) and value:
        with contextlib.suppress(ValueError):
            return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        with contextlib.suppress(ValueError):
            return epoch(float(value))
    return 0.0


def meter(name, used, resets, now):
    used, resets = float(used or 0), epoch(resets)
    if resets and resets < now:
        used = None  # 窓が切り替わった後は値が古い
    return dict(name=name, used=used, resets=resets)


def tail_lines(path, size=262144):
    with path.open("rb") as stream:
        end = stream.seek(0, os.SEEK_END)
        stream.seek(max(0, end - size))
        if end > size:
            stream.readline()
        return stream.read().splitlines()


def codex(home=HOME, now=None):
    now = now or time.time()
    files = sorted((home / ".codex/sessions").glob("*/*/*/rollout-*.jsonl"),
                   key=lambda p: p.stat().st_mtime, reverse=True)[:6]
    best, seen = None, 0.0
    for path in files:
        if path.stat().st_mtime < seen:
            break
        with contextlib.suppress(OSError):
            for line in reversed(tail_lines(path)):
                if b'"rate_limits"' not in line:
                    continue
                with contextlib.suppress(ValueError, AttributeError, TypeError):
                    item = json.loads(line)
                    limits = item["payload"]["rate_limits"]
                    stamp = epoch(item.get("timestamp"))
                    if limits and stamp > seen:
                        best, seen = limits, stamp
                    break
    if not best:
        return None
    meters = [meter(window_name(w.get("window_minutes")), w.get("used_percent"), w.get("resets_at"), now)
              for w in (best.get("primary"), best.get("secondary")) if w]
    credits = best.get("credits") or {}
    note = "クレジット %s" % credits["balance"] if credits.get("balance") not in (None, "", "0") else ""
    if best.get("rate_limit_reached_type"):
        note = "上限到達"
    return dict(name="Codex", meters=sorted(meters, key=lambda m: m["name"] != "5時間"),
                observed=seen, plan=best.get("plan_type") or "", note=note)


def claude_meters(limits, now):
    meters = []
    for key, name in (("five_hour", "5時間"), ("seven_day", "週"), ("seven_day_opus", "週 Opus"),
                      ("seven_day_sonnet", "週 Sonnet")):
        w = (limits or {}).get(key)
        if isinstance(w, dict):
            used = w.get("used_percentage", w.get("utilization"))
            if used is not None:
                meters.append(meter(name, used, w.get("resets_at"), now))
    return meters


def claude(home=HOME, now=None):
    """Claude はアカウントごとに statusline.py が保存した値を読む。最後に使ったアカウントを返す"""
    now = now or time.time()
    meters, seen, note, label = [], 0.0, "", ""
    with contextlib.suppress(OSError, ValueError, AttributeError, TypeError):
        saved = json.loads(CLAUDE_CACHE.read_bytes())
        entries = list((saved.get("accounts") or {}).values()) or [saved]  # 旧形式にも対応
        latest = max(entries, key=lambda e: float(e.get("saved") or 0))
        seen, label = float(latest["saved"]), latest.get("label") or ""
        meters = claude_meters(latest.get("rate_limits"), now)
    # 上限に達した記録は CLI でもデスクトップ版でも会話ログに残る
    blocked = 0.0
    recent = [p for p in (home / ".claude/projects").glob("*/*.jsonl") if p.stat().st_mtime > now - 18000]
    for path in recent:
        with contextlib.suppress(OSError):
            for line in tail_lines(path, 131072):
                if b'"rate_limit_info"' not in line or b'"rejected"' not in line:
                    continue
                with contextlib.suppress(ValueError, AttributeError, TypeError):
                    info = json.loads(line)
                    info = info.get("rate_limit_info") or (info.get("message") or {}).get("rate_limit_info") or {}
                    blocked = max(blocked, epoch(info.get("resetsAt")))
    if blocked > now:
        note = "上限到達  " + datetime.datetime.fromtimestamp(blocked).strftime("%H:%M") + " に解除"
        if not any(m["name"] == "5時間" and m["used"] is not None for m in meters):
            meters = [m for m in meters if m["name"] != "5時間"]
            meters.insert(0, dict(name="5時間", used=100.0, resets=blocked))
    if not meters and not note:
        return None
    return dict(name="Claude", meters=meters, observed=seen, plan="", note=note, account=label)


def scan(home=HOME):
    result = []
    for reader in (codex, claude):
        with contextlib.suppress(OSError, ValueError, TypeError, KeyError, AttributeError):
            found = reader(home)
            if found:
                result.append(found)
    return result


def until(stamp, now=None):
    gap = stamp - (now or time.time())
    if gap <= 0:
        return ""
    if gap < 3600:
        return "%d分後" % max(1, gap // 60)
    if gap < 86400:
        return "%d時間%02d分後" % (gap // 3600, gap % 3600 // 60)
    return datetime.datetime.fromtimestamp(stamp).strftime("%m/%d %H:%M")


def headline(provider):
    """トレイのツールチップやメニューに出す1行。"""
    parts = []
    for m in provider["meters"]:
        value = "—" if m["used"] is None else "%d%%" % round(m["used"])
        parts.append(m["name"] + " " + value)
    return provider["name"] + "   " + "  ·  ".join(parts) + ("   " + provider["note"] if provider["note"] else "")


if __name__ == "__main__":
    for p in scan():
        print(headline(p))
        for m in p["meters"]:
            print("   ", m["name"], m["used"], until(m["resets"]))
