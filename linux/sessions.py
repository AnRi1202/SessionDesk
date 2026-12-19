"""Session Desk の Linux 用読み取りと SSH 経由の受け渡し。標準ライブラリのみ。"""

import argparse
import base64
import contextlib
import datetime
import json
import hashlib
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import unicodedata
from pathlib import Path
from urllib.parse import unquote, urlparse
from usage import epoch, tail_lines

HOME = Path.home()
UUID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
SOURCES = {"codex": "Codex", "code": "Claude Code", "cowork": "Cowork", "cli": "Claude CLI",
           "grok": "Grok Bot", "gravity": "Antigravity CLI"}
ACTIVE, DONE, CHECK, UNREAD, HISTORY = "実行中", "応答済み", "要確認", "未読", "履歴"
WAITING = "操作待ち"
CODEX_ASYNC_INPUT = "request_user_input_async"
CODEX_QUESTION_REPLY = "send_user_message_question_reply"
ACTIVE_STATES = {ACTIVE, WAITING}
ATTENTION = {WAITING, CHECK, UNREAD, "エラー"}
SECRET = re.compile(r"(?i)\b(sk-[\w-]{15,}|gh[pousr]_[\w]{15,}|bearer\s+\S+|(?:api[_-]?key|password|token)\s*[:=]\s*\S+)")


def clean(text, size=300, preserve_lines=False):
    if not isinstance(text, str):
        return ""
    text = text[:2500].split("<oai-mem-citation>")[0]
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    text = SECRET.sub("•••", text).replace("**", "").replace(chr(96), "")
    if preserve_lines:
        text = "\n".join(line.strip() for line in text.splitlines()).strip()
        text = re.sub(r"\n{3,}", "\n\n", text)
        return text[:size] + "…" if len(text) > size else text
    return " ".join(text.split())[:size]


def valid(kind, key):
    if not isinstance(key, str) or kind not in SOURCES:
        return False
    if kind in ("code", "cowork"):
        if not key.startswith("local_"):
            return False
        key = key[6:]
    return UUID.fullmatch(key) is not None


def record(kind, key, stamp, title, detail="", status=HISTORY, folder="", request="", waiting_since=None,
           completion_at=None, account_id=None, account_name=None, live_process=False, awaiting_approval=False,
           awaiting_answer=False):
    if not valid(kind, key):
        return None
    stamp = float(stamp or 0)
    if stamp > 1e11:
        stamp /= 1000
    if status == ACTIVE and not live_process and time.time() - stamp > 1800:
        status = HISTORY
    return dict(kind=kind, key=key, updated=stamp, title=clean(title, 105) or SOURCES[kind],
                detail=clean(detail,1600,preserve_lines=True), status=status, folder=folder if isinstance(folder, str) else "",
                request=clean(request,1600,preserve_lines=True), waitingSince=waiting_since, completionAt=completion_at,
                awaitingApproval=awaiting_approval, awaitingAnswer=awaiting_answer,
                accountID=account_id, accountName=account_name, liveProcess=live_process)


def database(file):
    flags = "?mode=ro"
    if not Path(str(file) + "-wal").exists():
        flags += "&immutable=1"
    db = sqlite3.connect(file.as_uri() + flags, uri=True, timeout=0.4)
    db.execute("PRAGMA query_only=ON")
    return db


def codex_tool_object(value):
    if isinstance(value, str):
        with contextlib.suppress(ValueError):
            value = json.loads(value)
    return value if isinstance(value, dict) else {}


def codex_question_replies(payload):
    if payload.get("role") != "user":
        return
    opening, closing = f"<{CODEX_QUESTION_REPLY}>", f"</{CODEX_QUESTION_REPLY}>"
    for block in payload.get("content", []):
        if not isinstance(block, dict) or block.get("type") != "input_text":
            continue
        text = block.get("text")
        if not isinstance(text, str):
            continue
        text = text.strip()
        if text.startswith(opening) and text.endswith(closing):
            with contextlib.suppress(ValueError, AttributeError, TypeError):
                for reply in json.loads(text[len(opening):-len(closing)]):
                    key = json.loads(reply["questionItemId"]) if isinstance(reply, dict) and "questionItemId" in reply else None
                    if (isinstance(key, list) and len(key) == 3 and key[0] == CODEX_ASYNC_INPUT
                            and isinstance(key[1], str) and type(key[2]) is int):
                        yield key[1], key[2]


def codex_rollout(name, root, recent_only):
    if not name or not Path(name).is_absolute():
        return None
    with contextlib.suppress(OSError, RuntimeError):
        path = Path(name).resolve()
        if not path.is_relative_to(root) or path.suffix != ".jsonl" or not path.is_file():
            return None
        modified = path.stat().st_mtime
        if recent_only and time.time() - modified > 1800:
            return None
        endings = {}
        latest_end = wait = async_wait = None
        answered = set()
        async_answers = {}
        turn_marker, call_marker = b'"turn_id"', b'"call_id"'
        async_marker, reply_marker = CODEX_ASYNC_INPUT.encode(), CODEX_QUESTION_REPLY.encode()
        lines = tail_lines(path)
        has_start = any(turn_marker in line and b'"event_msg"' in line and b'task_started' in line for line in lines)
        has_async_input = any(call_marker in line and async_marker in line for line in lines)
        if not has_start and (has_async_input or not recent_only):
            lines = tail_lines(path, size=4 * 1024 * 1024)
        for line in reversed(lines):
            if turn_marker not in line and call_marker not in line and reply_marker not in line:
                continue
            with contextlib.suppress(ValueError, AttributeError, TypeError):
                event = json.loads(line)
                payload = event.get("payload", {})
                kind = payload.get("type")
                call_id = payload.get("call_id")
                timestamp = epoch(event.get("timestamp"))
                timestamp = timestamp if 0 < timestamp < float("inf") else 0
                if event.get("type") == "response_item":
                    if kind == "message" and reply_marker in line:
                        for call, index in codex_question_replies(payload):
                            async_answers.setdefault(call, set()).add(index)
                    if not isinstance(call_id, str) or not call_id:
                        continue
                    if kind == "function_call_output":
                        if b'accepted' not in line or codex_tool_object(payload.get("output")).get("accepted") is not True:
                            answered.add(call_id)
                    elif kind == "function_call" and call_id not in answered:
                        name = payload.get("name")
                        if name == CODEX_ASYNC_INPUT and async_wait is None:
                            questions = codex_tool_object(payload.get("arguments")).get("questions", [])
                            pending = [q for i, q in enumerate(questions)
                                       if isinstance(q, dict) and i not in async_answers.get(call_id, ())]
                            if pending:
                                detail = "\n".join(q["title"] for q in pending if isinstance(q.get("title"), str))
                                async_wait = (timestamp or None, False, detail)
                                if wait is None:
                                    wait = async_wait
                        elif wait is None and name in ("request_user_input", "request_permissions"):
                            questions = codex_tool_object(payload.get("arguments")).get("questions", [])
                            detail = "\n".join(q["question"] for q in questions
                                               if isinstance(q, dict) and isinstance(q.get("question"), str))
                            wait = (timestamp or None, name == "request_permissions", detail)
                    continue
                turn = payload.get("turn_id")
                if event.get("type") != "event_msg" or kind not in ("task_started", "task_complete", "turn_aborted"):
                    continue
                if not isinstance(turn, str) or not turn:
                    continue
                if kind == "task_started":
                    status, observed, response = endings.get(turn, (ACTIVE, timestamp, ""))
                    pending = wait if status == ACTIVE else async_wait if status == DONE else None
                    return (turn, status, observed, timestamp, response, pending), modified
                if turn not in endings:
                    status = "中断" if kind == "turn_aborted" else DONE
                    response = payload.get("last_agent_message")
                    response = response if isinstance(response, str) else ""
                    endings[turn] = status, timestamp, response
                    if latest_end is None:
                        latest_end = turn, status, timestamp, None, response, None
        return latest_end, modified
    return None


def codex(home):
    root = home / ".codex"
    rollouts = (root / "sessions").resolve()
    with contextlib.ExitStack() as stack:
        db = stack.enter_context(contextlib.closing(database(root / "state_5.sqlite")))
        log = None
        with contextlib.suppress(sqlite3.Error):
            log = stack.enter_context(contextlib.closing(database(root / "thread_history_1.sqlite")))
        unread = set()
        with contextlib.suppress(sqlite3.Error):
            unread = {key for key, in db.execute("SELECT thread_id FROM thread_read_receipts WHERE first_unread_turn <> ''")}
        turn_columns = {row[1] for row in log.execute("PRAGMA table_info(thread_turns)")} if log else set()
        completion_column = "completed_at" if "completed_at" in turn_columns else "NULL"
        start_column = "started_at" if "started_at" in turn_columns else "NULL"
        columns = {row[1] for row in db.execute("PRAGMA table_info(threads)")}
        account_column = "creator_account_id" if "creator_account_id" in columns else "NULL"
        rollout_column = "rollout_path" if "rollout_path" in columns else "NULL"
        name_column = "name" if "name" in columns else "NULL"
        preview_column = "preview" if "preview" in columns else "title"
        attached_filter = "AND attached_thread_parent_id IS NULL" if "attached_thread_parent_id" in columns else ""
        origin_column = "originator" if "originator" in columns else "NULL"
        # The shared app server can record terminal sessions with source = 'vscode'.
        origin = f"lower(coalesce({origin_column},''))"
        cli_thread = f"""({origin} IN ('codex-tui','codex_exec')
                          OR (source IN ('cli','exec') AND {origin} NOT LIKE '%desktop%'))"""
        rows = db.execute(f"""SELECT id,coalesce(nullif({name_column},''),nullif(title,''),{preview_column}),
                         {preview_column},updated_at,cwd,{account_column},{rollout_column},{cli_thread}
                         FROM threads WHERE archived=0 {attached_filter} AND source NOT LIKE '%subagent%'
                         AND ({preview_column}<>'' OR coalesce({name_column},'')<>'' OR {cli_thread})
                         ORDER BY updated_at DESC""")
        for i, (key, title, preview, stamp, cwd, account, rollout, cli) in enumerate(rows):
            detail, status, completion = "", HISTORY, None
            turn_id, end_time, projected_at = "", None, 0
            waiting_since, awaiting_approval, awaiting_answer = None, False, False
            thread_preview = preview
            native_unread = key in unread
            include_turn = native_unread or i < 120 or stamp > time.time() - 604800
            if include_turn and log:
                with contextlib.suppress(sqlite3.Error, ValueError, TypeError, AttributeError):
                    turn = log.execute(f"""SELECT turn_id,status,{completion_column},{start_column} FROM thread_turns WHERE thread_id=?
                        ORDER BY rollout_ordinal DESC LIMIT 1""", (key,)).fetchone()
                    if turn:
                        status = {"completed": DONE, "failed": "エラー", "inProgress": ACTIVE,
                                  "interrupted": "中断"}.get(turn[1], HISTORY)
                        turn_id, end_time = turn[0], turn[2]
                        projected_at = max(epoch(turn[2]), epoch(turn[3]))
                        for typ in ("agentMessage", "userMessage"):
                            entry = log.execute("""SELECT item_json FROM thread_items WHERE thread_id=?
                                AND turn_id=? AND item_type=? ORDER BY rollout_ordinal DESC LIMIT 1""",
                                                (key, turn[0], typ)).fetchone()
                            if entry:
                                item = json.loads(entry[0])
                                if typ == "agentMessage":
                                    detail = item.get("text")
                                else:
                                    preview = next((c.get("text") for c in item.get("content", [])
                                                    if c.get("type") == "text"), preview)
            if (include_turn or cli) and (activity := codex_rollout(rollout, rollouts, recent_only=status != ACTIVE)):
                event, modified = activity
                if event:
                    event_id, event_status, event_time, started, response, wait = event
                    same_finished = event_id == turn_id and status == ACTIVE and event_status != ACTIVE
                    if started is not None and not projected_at:
                        recent = started > 0 and int(started) >= int(stamp)
                    else:
                        recent = (started or event_time) > (projected_at or stamp)
                    newer = event_id != turn_id and (status != ACTIVE or started is not None) and recent
                    if not turn_id or same_finished or newer:
                        status, end_time = event_status, event_time
                        stamp = max(stamp, event_time)
                        if turn_id != event_id:
                            detail = response
                            preview = thread_preview
                            turn_id = event_id
                        elif response:
                            detail = response
                    elif event_id == turn_id and event_status == DONE and status == DONE and not detail:
                        detail = response
                if status == ACTIVE and (not event or event[0] == turn_id and event[1] == ACTIVE):
                    stamp = max(stamp, modified)
                if event and event[0] == turn_id and status == event[1] and wait is not None:
                    status = WAITING
                    waiting_since, awaiting_approval, question = wait
                    awaiting_answer = not awaiting_approval
                    if question:
                        detail = question
            if status == DONE:
                completion = epoch(end_time or stamp)
                if native_unread:
                    status = UNREAD
            if cli and not title:
                if status == HISTORY:
                    continue
                title = "Codex CLI"
            row = record("codex", key, stamp, title, detail, status, cwd, preview,
                         completion_at=completion, account_id=account or None,
                         waiting_since=waiting_since, awaiting_approval=awaiting_approval, awaiting_answer=awaiting_answer)
            if row and cli:
                row["codexCLI"] = True
            yield row


def claude_processes(home):
    root = home / ".claude/sessions"
    if not root.is_dir():
        return None
    statuses = {}
    for path in root.glob("*.json"):
        if not path.stem.isascii() or not path.stem.isdecimal() or path.is_symlink():
            continue
        with contextlib.suppress(OSError, ValueError, AttributeError, TypeError, OverflowError):
            pid = int(path.stem)
            if pid <= 0:
                continue
            os.kill(pid, 0)
            item = json.loads(path.read_bytes())
            key, status = item.get("sessionId"), item.get("status")
            if item.get("pid") == pid and isinstance(key, str) and status in ("busy", "waiting", "idle"):
                since = epoch(item.get("statusUpdatedAt"))
                previous, previous_since = statuses.get(key, ("idle", 0))
                if since > 0 and previous_since > 0 and since != previous_since:
                    if since < previous_since:
                        continue
                elif previous == "waiting" or previous == "busy" and status == "idle":
                    continue
                statuses[key] = status, since
    return statuses


def claude_process_status(status, process, finished_at=0, started_at=0):
    if status != WAITING and process is not None:
        state, since = process
        if status == ACTIVE and 0 < since < started_at:
            return status, False
        if state in ("busy", "waiting") and not 0 < since <= finished_at:
            return (ACTIVE if state == "busy" else WAITING), True
        if state == "idle" and status == ACTIVE:
            return HISTORY, False
    return status, False


def claude_transcript(path, prompt="", cwd="", allow_desktop=False):
    response, title, status = "", "", HISTORY
    completion = None
    started_at = 0
    with contextlib.suppress(OSError):
        stat = path.stat()
        with path.open("rb") as stream:
            stream.seek(max(0, stat.st_size - 65536))
            for line in stream:
                with contextlib.suppress(ValueError, AttributeError, TypeError):
                    item = json.loads(line)
                    if item.get("isSidechain"):
                        continue
                    title = item.get("customTitle") or item.get("aiTitle") or title
                    cwd = item.get("cwd") or cwd
                    msg = item.get("message") or {}
                    content = msg.get("content")
                    if item.get("type") == "user" and not item.get("isMeta"):
                        blocks = content if isinstance(content, list) else []
                        if any(block.get("type") == "tool_result" for block in blocks):
                            continue
                        text = content if isinstance(content, str) else "\n".join(
                            block["text"] for block in blocks
                            if block.get("type") == "text" and isinstance(block.get("text"), str))
                        if not text or text.startswith("<"):
                            continue
                        prompt, response = text, ""
                        started_at = epoch(item.get("timestamp"))
                        status = "中断" if prompt.startswith("[Request interrupted") else ACTIVE
                    elif item.get("type") == "assistant":
                        reason = msg.get("stop_reason")
                        if reason in ("end_turn", "stop_sequence"):
                            status = DONE
                            completion = epoch(item.get("timestamp")) or stat.st_mtime
                        elif reason == "tool_use":
                            status = ACTIVE
                        response = next((c.get("text") for c in reversed(content or [])
                                         if c.get("type") == "text"), response)
        if allow_desktop or prompt or title:
            row = record("cli", path.stem, stat.st_mtime, title or prompt, response, status, cwd, prompt,
                         completion_at=completion if status == DONE else None)
            return row, started_at
    return None, 0


def claude(home):
    root = home / ".config/Claude"
    linked = set()
    if not root.exists() and not (home / ".claude/projects").exists():
        raise FileNotFoundError()
    processes = claude_processes(home)
    transcripts = [path for path in (home / ".claude/projects").glob("*/*.jsonl") if not path.is_symlink()]
    by_id = {path.stem:path for path in transcripts}
    desktop_items = []
    account_names = {}
    for dirname, kind in [("claude-code-sessions", "code"), ("local-agent-mode-sessions", "cowork")]:
        for path in (root / dirname).glob("*/*/local_*.json"):
            if path.is_symlink():
                continue
            with contextlib.suppress(ValueError, TypeError, AttributeError, OSError):
                item = json.loads(path.read_bytes())
                linked.add(item.get("cliSessionId"))
                for field in ("priorCliSessionIds", "priorRemoteCliSessionIds"):
                    linked.update(x for x in (item.get(field) or []) if isinstance(x, str))
                if item.get("isArchived"):
                    continue
                brief = item.get("postTurnSummary") or {}
                status, detail = HISTORY, brief.get("status_detail") or ""
                action = clean(brief.get("needs_action"))
                edge = item.get("lastTurnEdgeAt") or 0
                stamp = item.get("lastActivityAt") or item.get("createdAt")
                if item.get("interruptedAwaitingPerson") is True:
                    status = WAITING
                    detail = (action + " " + detail).strip()
                elif (item.get("latestUserFrameAt") or 0) > edge:
                    status, detail = ACTIVE, ""
                elif brief.get("status_category") in ("blocked", "review_ready") or action:
                    status, detail = CHECK, (action + " " + detail).strip()
                elif kind == "code" and item.get("lastTurnCutShort"):
                    status = "中断"
                elif (brief.get("status_category") == "completed"
                      or (kind == "code" and edge > 0 and (item.get("completedTurns") or 0) > 0)):
                    status = DONE
                stamp = stamp or path.stat().st_mtime
                finished_at = epoch((edge if kind == "code" and status == DONE else 0) or stamp) if status in (DONE, "中断") else 0
                transcript = by_id.get(item.get("cliSessionId"))
                if status in (HISTORY, ACTIVE) and transcript and time.time() - transcript.stat().st_mtime <= 7 * 86400:
                    reply, _ = claude_transcript(transcript, allow_desktop=True)
                    completed = (reply or {}).get("completionAt")
                    if completed is not None and completed >= epoch(item.get("latestUserFrameAt")):
                        status, finished_at, detail = DONE, completed, reply["detail"]
                        stamp = max(epoch(stamp), completed)
                process = processes.get(item.get("cliSessionId")) if processes is not None else None
                status, live = claude_process_status(status, process, finished_at)
                completion = finished_at if kind == "code" and status == DONE else None
                account_id = path.parent.parent.name + "/" + path.parent.name
                account_name = clean(item.get("accountName"), 40) or None
                if account_name:
                    account_names[account_id] = account_name
                session = record(kind, item.get("sessionId"), stamp, item.get("title"), detail, status, item.get("cwd"),
                                 item.get("initialMessage"), waiting_since=process[1] if live and status == WAITING else None,
                                 completion_at=completion, account_id=account_id,
                                 account_name=account_name, live_process=live)
                if session:
                    desktop_items.append(session)
    for item in desktop_items:
        item["accountName"] = item["accountName"] or account_names.get(item["accountID"])
        yield item
    history = {}
    with contextlib.suppress(OSError):
        with (home / ".claude/history.jsonl").open("rb") as lines:
            for line in lines:
                if len(line) >= 500000:
                    continue
                with contextlib.suppress(ValueError, AttributeError, TypeError):
                    item = json.loads(line)
                    prompt = item.get("display")
                    if prompt and not prompt.startswith("/"):
                        history[item.get("sessionId")] = (prompt[:400], item.get("project"))
    for path in transcripts:
        key = path.stem
        if key in linked or not valid("cli", key):
            continue
        prompt, cwd = history.get(key, ("", ""))
        item, started_at = claude_transcript(path, prompt, cwd)
        if item:
            process = processes.get(key, ("idle", 0)) if processes is not None else None
            status = item["status"]
            finished_at = (item["completionAt"] or item["updated"]) if status in (DONE, "中断") else 0
            status, live = claude_process_status(status, process, finished_at, started_at)
            item["status"], item["liveProcess"] = status, live
            if status != DONE:
                item["completionAt"] = None
            if live and status == WAITING:
                item["waitingSince"] = process[1]
            yield item


def grok(home):
    found = False
    for path in (home / ".config/Grok Bot/sand-client-persistence").glob("*.blob"):
        if path.is_symlink():
            continue
        try:
            key = base64.b32decode(path.stem.upper() + "=" * (-len(path.stem) % 8))
        except ValueError:
            continue
        if not key.endswith(b".roster.last-roster"):
            continue
        found = True
        for row in json.loads(path.read_bytes())["value"]["rows"]:
            if row.get("isHiddenFromSidebar") or row.get("isRemovedFromSidebar"):
                continue
            waiting = row.get("awaitingUserResponse")
            since = waiting.get("since") if isinstance(waiting, dict) else None
            approval = isinstance(waiting, dict) and waiting.get("reason") == "approval"
            since = since if isinstance(since, (int, float)) and since > 0 else None
            status = WAITING if isinstance(waiting, dict) or waiting is True else UNREAD if row.get("hasUnread") else HISTORY
            stamp = max(row.get("lastActivityAt") or row.get("updatedAt") or 0, since or 0)
            yield record("grok", row.get("id"), stamp, row.get("name"), (row.get("lastEntry") or {}).get("text"),
                         status, waiting_since=since, awaiting_approval=approval)
    if not found:
        raise FileNotFoundError()


def gravity(home):
    with contextlib.closing(database(home / ".gemini/antigravity-cli/conversation_summaries.db")) as db:
        for key, title, preview, stamp, paths, status, busy, killed, steps in db.execute("""
            SELECT conversation_id,title,preview,last_modified_time,workspace_uris,status,not_fully_idle,killed,step_count
            FROM conversation_summaries WHERE coalesce(parent_conversation_id,'')=''
                AND (step_count>0 OR title<>'' OR preview<>'')"""):
            with contextlib.suppress(ValueError, TypeError, IndexError):
                if isinstance(stamp, str):
                    stamp = datetime.datetime.fromisoformat(stamp).timestamp()
                uri = urlparse((json.loads(paths or "[]") or [""])[0])
                cwd = unquote(uri.path) if uri.scheme == "file" else ""
                status = (status or "").upper()
                if "WAITING" in status:
                    tag = WAITING
                elif "ERROR" in status or "FAILED" in status:
                    tag = "エラー"
                elif killed or "CANCEL" in status:
                    tag = "中断"
                elif busy or status.endswith("RUNNING"):
                    tag = ACTIVE
                else:
                    tag = DONE if steps else HISTORY
                yield record("gravity", key, stamp, title or preview, preview if title else "", tag, cwd,
                             completion_at=epoch(stamp) if tag == DONE else None)


def scan(home=HOME):
    items, issues = {}, []
    # A new SSH host may only have one CLI installed. Report read failures for
    # existing providers without treating an absent app as a connection problem.
    providers = [
        ("Codex", codex, (".codex",)),
        ("Claude", claude, (".claude/projects", ".config/Claude")),
        ("Grok Bot", grok, (".config/Grok Bot",)),
        ("Antigravity", gravity, (".gemini/antigravity-cli",)),
    ]
    for name, reader, directories in providers:
        try:
            if not any((home / path).exists() for path in directories):
                continue
            for item in reader(home):
                if item:
                    uid = item["kind"], item["key"]
                    if uid not in items or item["updated"] > items[uid]["updated"]:
                        items[uid] = item
        except (ValueError, OSError, TypeError, KeyError, AttributeError, sqlite3.Error):
            issues.append(name)
    return {"version": 1, "issues": issues,
            "sessions": sorted(items.values(), key=lambda s: (-s["updated"], s["kind"], s["key"]))}


def desktop_env(display=None):
    # VNC から開く CLI は、別の XFCE セッションがあっても VNC 側で起動する。
    env = os.environ.copy()
    allowed = {"DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR",
               "XDG_CURRENT_DESKTOP", "GTK_IM_MODULE", "QT_IM_MODULE", "XMODIFIERS"}
    for path in Path("/proc").glob("[0-9]*/comm"):
        with contextlib.suppress(OSError):
            if path.stat().st_uid != os.getuid() or path.read_text().strip() != "xfce4-session":
                continue
            session_env = {}
            for pair in (path.parent / "environ").read_bytes().split(b"\0"):
                key, _, value = pair.partition(b"=")
                if os.fsdecode(key) in allowed:
                    session_env[os.fsdecode(key)] = os.fsdecode(value)
            if display is None or session_env.get("DISPLAY") in (display, display + ".0"):
                env.update(session_env)
                break
    if not env.get("DISPLAY") or (display and env["DISPLAY"] not in (display, display + ".0")):
        raise RuntimeError("XFCE が起動していません")
    env.pop("WAYLAND_DISPLAY", None)
    env["PATH"] = str(HOME / ".local/bin") + ":" + env.get("PATH", "/usr/bin:/bin")
    return env


def resume_arguments(item):
    kind, key = item["kind"], item["key"]
    if not valid(kind, key):
        return None
    prefixes = {"codex": ("codex", "resume"), "cli": ("claude", "--resume"),
                "gravity": ("agy", "--conversation")}
    prefix = prefixes.get(kind)
    return (*prefix, key) if prefix else None


def resume_command(item):
    argv = resume_arguments(item)
    if argv is None:
        return None
    invocation = " ".join(argv)
    folder = item["folder"]
    if not folder:
        return invocation
    if not folder.startswith("/") or any(unicodedata.category(ch) in {"Cc", "Cf"} for ch in folder):
        return None
    quoted = r'"\\"'.join("'" + part.replace("'", """'"'"'""") + "'" for part in folder.split("\\"))
    return "cd " + quoted + " && " + invocation


def command(item):
    kind, key = item["kind"], item["key"]
    if not valid(kind, key):
        raise ValueError("不正なIDです")
    routes = {"codex": "codex://threads/", "code": "claude://claude.ai/epitaxy/",
              "cowork": "claude://claude.ai/cowork/", "grok": "grokbot://app/v1/agent?id="}
    codex_cli = kind == "codex" and item.get("codexCLI")
    if kind in routes and not codex_cli:
        return ["xdg-open", routes[kind] + key]
    program, flag, key = resume_arguments(item)
    folder = Path(item["folder"] or HOME)
    if not folder.is_absolute() or not folder.is_dir():
        raise FileNotFoundError("元の作業フォルダがありません")
    path = shutil.which(program, path=str(HOME / ".local/bin") + ":" + os.environ.get("PATH", ""))
    if not path:
        raise FileNotFoundError(program)
    return ["wezterm", "start", "--cwd", str(folder), "--", path, flag, key]


def launch(item, env=None):
    argv = command(item)
    if argv[0] == "wezterm":
        env = (env if env is not None else os.environ).copy()
        display = env.get("DISPLAY", "")
        runtime = env.get("XDG_RUNTIME_DIR")
        if runtime and display:
            screen = display if "." in display.rsplit(":", 1)[-1] else display + ".0"
            socket = Path(runtime) / "wezterm" / ("x11-" + screen + "-org.wezfurlong.wezterm")
            if socket.is_socket():
                env["WEZTERM_UNIX_SOCKET"] = str(socket)
                # A short-lived CLI call does not need a config watcher.
                cli = ["wezterm", "--config", "automatically_reload_config=false", "cli", "--no-auto-start"]
                try:
                    probe = subprocess.run([*cli, "list"], env=env, stdout=subprocess.DEVNULL,
                                           stderr=subprocess.DEVNULL, timeout=3)
                    if probe.returncode == 0:
                        pane = subprocess.check_output([*cli, "spawn", *argv[2:]], env=env, timeout=5).strip()
                        subprocess.run([*cli, "activate-pane", "--pane-id", pane], env=env, timeout=3)
                        return
                except subprocess.SubprocessError as error:
                    raise RuntimeError("WezTerm のタブを開けません") from error
                env.pop("WEZTERM_UNIX_SOCKET", None)
        argv = [argv[0], "--config", "automatically_reload_config=false", *argv[1:]]
    process = subprocess.Popen(argv, env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        if process.wait(timeout=0.5):
            raise RuntimeError("起動先のアプリを確認してください")
    except subprocess.TimeoutExpired:
        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    actions = parser.add_mutually_exclusive_group(required=True)
    actions.add_argument("--export", action="store_true")
    parser.add_argument("--since", default="")
    actions.add_argument("--open", nargs=2)
    actions.add_argument("--check", action="store_true")
    args = parser.parse_args()
    data = scan()
    if args.export:
        encoded = json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
        revision = hashlib.sha256(encoded.encode()).hexdigest()
        if args.since == revision:
            data["sessions"] = []
        data["unchanged"] = args.since == revision
        data["revision"] = revision
        print(json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False))
    elif args.check:
        from collections import Counter
        print("channels", dict(Counter(s["kind"] for s in data["sessions"])), "issues", data["issues"])
        print("XFCE", desktop_env()["DISPLAY"])
        print("valid IDs", all(valid(s["kind"], s["key"]) for s in data["sessions"]))
    else:
        kind, key = args.open
        item = next((s for s in data["sessions"] if (s["kind"], s["key"]) == (kind, key)), None)
        if not item:
            sys.exit(3)
        try:
            cli = kind in ("cli", "gravity") or item.get("codexCLI")
            if cli:
                # VNC のソケットが応答してから XFCE が起動するまで少し待つ。
                for attempt in range(20):
                    try:
                        env = desktop_env(":1")
                        break
                    except RuntimeError:
                        if attempt == 19:
                            raise
                        time.sleep(0.25)
            else:
                env = desktop_env()
            launch(item, env)
        except (OSError, ValueError, RuntimeError):
            sys.exit(4)
