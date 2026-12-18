#!/usr/bin/python3
"""Claude Code のステータスライン。rate_limits をアカウントごとに Session Desk 用に保存し、短い1行を表示する。

~/.claude/settings.json の statusLine.command に登録して使う。Mac と Linux で共用する。
アカウントは ~/.claude.json（CLAUDE_CONFIG_DIR があればその中）の oauthAccount から、
UUID・メール・組織名・プラン名だけを読む。認証情報は読まない。
"""
import json
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usage import CLAUDE_CACHE  # noqa: E402


def account():
    base = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~")
    for name in (".claude.json", "claude.json"):
        try:
            with open(os.path.join(base, name)) as stream:
                info = json.load(stream).get("oauthAccount") or {}
        except (OSError, ValueError, AttributeError):
            continue
        if info.get("accountUuid"):
            return (info["accountUuid"], info.get("emailAddress") or "", info.get("organizationType") or "",
                    info.get("organizationName") or "")
    return "", "", "", ""


try:
    data = json.load(sys.stdin)
except ValueError:
    data = {}
limits = data.get("rate_limits") if isinstance(data, dict) else None
if isinstance(limits, dict) and limits:
    try:
        try:
            saved = json.loads(CLAUDE_CACHE.read_bytes())
        except (OSError, ValueError):
            saved = {}
        accounts = saved.get("accounts") if isinstance(saved.get("accounts"), dict) else {}
        uuid, label, plan, workspace = account()
        accounts[uuid] = {"saved": time.time(), "label": label, "plan": plan, "workspace": workspace,
                          "rate_limits": limits}
        CLAUDE_CACHE.parent.mkdir(parents=True, exist_ok=True)
        fd, temp = tempfile.mkstemp(dir=CLAUDE_CACHE.parent, prefix=".claude-")
        with os.fdopen(fd, "w") as out:
            json.dump({"accounts": accounts}, out)
        os.replace(temp, CLAUDE_CACHE)
    except OSError:
        pass

parts = [((data.get("model") or {}).get("display_name") or "") if isinstance(data, dict) else ""]
for key, name in (("five_hour", "5h"), ("seven_day", "週")):
    window = (limits or {}).get(key) or {}
    if window.get("used_percentage") is not None:
        parts.append("%s %d%%" % (name, round(float(window["used_percentage"]))))
print("  ·  ".join(p for p in parts if p))
