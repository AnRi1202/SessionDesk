#!/usr/bin/python3
"""XFCE の Session Desk。通信を必要とせず、このPCの履歴を表示する。"""
import collections
import datetime
import os
import sys
import tempfile
import time
from pathlib import Path

from PyQt5.QtCore import (Qt, QTimer, QThread, QProcess, pyqtSignal, QSize, QSettings, QRect,
    QVariantAnimation, QEasingCurve, QEvent)
from PyQt5.QtGui import QColor, QFont, QIcon, QFontMetrics, QKeySequence, QPainter, QPixmap
from PyQt5.QtNetwork import QLocalSocket, QLocalServer
from PyQt5.QtWidgets import (QApplication, QWidget, QVBoxLayout, QHBoxLayout, QLabel,
    QListWidget, QListWidgetItem, QLineEdit, QPushButton, QStyledItemDelegate, QMenu,
    QShortcut, QStyle, QSystemTrayIcon, QMessageBox, QAbstractItemView, QInputDialog)

from sessions import scan, launch, resume_command, SOURCES, ACTIVE, DONE, UNREAD, WAITING, HISTORY, ATTENTION
import usage

ROOT = Path(__file__).resolve().parent.parent
ICON = ROOT / "SessionDesk.png"
ALL, BOARD, TODO, PINS = "セッション履歴", "稼働状況", "要確認・未読", "ピン留め"
COLORS = {"Codex": "#08776e", "Claude": "#b35630", "Grok Bot": "#435273", "Antigravity": "#275eb9"}


def source(row):
    return "Claude" if row["kind"] in ("code", "cowork", "cli") else SOURCES[row["kind"]].split(" CLI")[0]


def source_label(row):
    return "Codex CLI" if row.get("codexCLI") else SOURCES[row["kind"]]


def identity(row):
    return row["kind"] + "/" + row["key"]


def status_label(row):
    if row["status"] == WAITING:
        if row.get("awaitingApproval"):
            return "承認を待ってる"
        if row.get("awaitingAnswer"):
            return "回答待ち"
    return row["status"]


def account_label(row):
    account = row.get("accountID")
    if not account:
        return "アカウント不明" if source(row) in ("Codex", "Claude") else ""
    code = "/".join(part[-6:] for part in account.split("/"))
    return row["accountName"] + " · " + code if row.get("accountName") else "ID …" + code


MAX_UNREAD_HOURS = 168


def agent_rank(row):
    if row["status"] == WAITING:
        return 0
    if row["status"] == ACTIVE:
        return 1
    if row["status"] == UNREAD:
        return 2
    return 3


def elapsed(stamp):
    gap = max(0, time.time() - stamp)
    if gap < 60:
        return "たった今"
    if gap < 3600:
        return "%d分前" % (gap // 60)
    if gap < 86400:
        return "%d時間前" % (gap // 3600)
    return datetime.datetime.fromtimestamp(stamp).strftime("%m/%d")


class Reader(QThread):
    ready = pyqtSignal(dict)

    def run(self):
        data = scan()
        data["usage"] = usage.scan()
        self.ready.emit(data)


def level(used):
    return "#64747c" if used is None else "#c0392b" if used >= 90 else "#b45717" if used >= 70 else "#08776e"


def text_font(size, bold=False):
    font = QFont("Noto Sans CJK JP")
    font.setPixelSize(size)
    font.setBold(bold)
    return font


class Meters(QWidget):
    """各アプリの使用量を横に並べる。CodexBar のメニューに相当する。"""

    def __init__(self):
        super().__init__()
        self.providers = []
        self.setToolTip("Codex は最新の rollout、Claude は CLI のステータスラインが保存した値")

    def set(self, providers):
        self.providers = providers
        self.setFixedHeight(self.measure())
        self.update()

    def measure(self):
        if not self.providers:
            return 34
        return 8 + max(24 + 34 * len(p["meters"]) + (18 if p["note"] else 0) for p in self.providers)

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.Antialiasing)
        now, gap = time.time(), 28
        if not self.providers:
            painter.setFont(text_font(12))
            painter.setPen(QColor("#567072"))
            painter.drawText(self.rect(), Qt.AlignVCenter, "使用量はまだありません")
            return
        w = (self.width() - gap * (len(self.providers) - 1)) // len(self.providers)
        for i, p in enumerate(self.providers):
            painter.save()
            painter.translate(i * (w + gap), 0)
            y = 4
            painter.setFont(text_font(13, True))
            painter.setPen(QColor(COLORS[p["name"]]))
            painter.drawText(QRect(4, y, w, 20), Qt.AlignVCenter, p["name"])
            if p["observed"]:
                painter.setFont(text_font(11))
                painter.setPen(QColor("#7b8c90"))
                painter.drawText(QRect(4, y, w - 8, 20), Qt.AlignVCenter | Qt.AlignRight, elapsed(p["observed"]) + "の値")
            y += 24
            if p["note"]:
                painter.setFont(text_font(11, True))
                painter.setPen(QColor("#c0392b"))
                painter.drawText(QRect(4, y - 2, w - 8, 16), Qt.AlignVCenter, p["note"])
                y += 18
            for m in p["meters"]:
                painter.setFont(text_font(12))
                painter.setPen(QColor("#1b3036"))
                painter.drawText(QRect(4, y, w, 16), Qt.AlignVCenter, m["name"])
                value = "—" if m["used"] is None else "%d%%" % round(m["used"])
                painter.setFont(text_font(12, True))
                painter.setPen(QColor(level(m["used"])))
                painter.drawText(QRect(4, y, w - 8, 16), Qt.AlignVCenter | Qt.AlignRight, value)
                painter.setPen(Qt.NoPen)
                painter.setBrush(QColor("#dde7e6"))
                painter.drawRoundedRect(QRect(4, y + 18, w - 8, 5), 2, 2)
                if m["used"]:
                    painter.setBrush(QColor(level(m["used"])))
                    painter.drawRoundedRect(QRect(4, y + 18, max(4, int((w - 8) * min(m["used"], 100) / 100)), 5), 2, 2)
                left = usage.until(m["resets"], now) if m["resets"] else ""
                if left:
                    painter.setFont(text_font(10))
                    painter.setPen(QColor("#7b8c90"))
                    painter.drawText(QRect(4, y, w - 52, 16), Qt.AlignVCenter | Qt.AlignRight, "リセット " + left)
                y += 34
            painter.restore()


def tray_icon(base, providers):
    """アプリのアイコンの下に、Codex と Claude の最も厳しい枠を棒で描く。"""
    pixmap = QPixmap(64, 64)
    pixmap.fill(Qt.transparent)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.Antialiasing)
    bars = []
    for p in providers:
        values = [m["used"] for m in p["meters"] if m["used"] is not None]
        if values:
            bars.append(max(values))
    top = 64 - 12 * len(bars)
    painter.drawPixmap(QRect((64 - top) // 2, 0, top, top), base.pixmap(64, 64))
    for i, used in enumerate(bars):
        y = top + 12 * i + 2
        painter.setPen(Qt.NoPen)
        painter.setBrush(QColor(0, 0, 0, 150))
        painter.drawRoundedRect(QRect(2, y, 60, 9), 4, 4)
        painter.setBrush(QColor(level(used)).lighter(130))
        painter.drawRoundedRect(QRect(3, y + 1, max(4, int(58 * min(used, 100) / 100)), 7), 3, 3)
    painter.end()
    return QIcon(pixmap)


class Row(QStyledItemDelegate):
    def __init__(self, desk):
        super().__init__(desk)
        self.desk = desk

    def sizeHint(self, option, index):
        return QSize(300, 81)

    def paint(self, painter, option, index):
        painter.save()
        box = option.rect
        r = index.data(Qt.UserRole)
        row_id = identity(r)
        box.translate(0, self.desk.row_offset(row_id))
        last_opened = row_id == self.desk.last_opened_session
        if last_opened:
            painter.fillRect(box, QColor("#d9ece9"))
        elif option.state & (QStyle.State_MouseOver | QStyle.State_Selected):
            painter.fillRect(box, QColor("#eef8f6"))
        x, y, w = box.x(), box.y(), box.width()
        accent = COLORS[source(r)]
        painter.setPen(Qt.NoPen)
        painter.setBrush(QColor(accent))
        painter.drawRoundedRect(QRect(x+8, y+22, 35, 35), 10, 10)

        def label(value, dx, dy, width, size, color, bold=False, align=Qt.AlignLeft):
            font = QFont("Noto Sans CJK JP")
            font.setPixelSize(size)
            font.setBold(bold)
            painter.setFont(font)
            painter.setPen(QColor(color))
            text = QFontMetrics(font).elidedText(value, Qt.ElideRight, max(0,width))
            painter.drawText(QRect(x+dx, y+dy, width, 23), align | Qt.AlignVCenter, text)

        label({"Codex":"Co","Claude":"Cl","Grok Bot":"G","Antigravity":"A"}[source(r)],8,28,35,15,"white",True,Qt.AlignHCenter)
        label(r["title"],56,6,w-301,15,"#162c32",True)
        tag = r["status"]
        tint = "#b45717" if tag in ATTENTION else "#007a70" if tag == ACTIVE else "#64747c"
        label(status_label(r),w-240,6,97,12,tint,True,Qt.AlignRight)
        label(elapsed(r["updated"]),w-137,6,80,12,"#63727a",False,Qt.AlignRight)
        preview = r["detail"] or r["request"]
        if preview and tag == ACTIVE:
            preview = "作業内容  " + preview
        label(preview or source_label(r),56,29,w-150,13,"#596973")
        folder = Path(r["folder"]).name
        label("  ·  ".join(x for x in (source_label(r), account_label(r), folder) if x),56,51,w-160,11,accent)
        pin = row_id in self.desk.pins
        if tag == UNREAD:
            label("✓",w-80,27,30,19,"#00776e",True,Qt.AlignCenter)
        label("★" if pin else "☆",w-44,27,36,19,"#00776e" if pin else "#8a999f",False,Qt.AlignCenter)
        if last_opened:
            painter.setPen(QColor("#00776e"))
            painter.drawRect(box.adjusted(0,0,-1,-1))
        else:
            painter.setPen(QColor("#e6edec"))
            painter.drawLine(x+56,y+80,x+w,y+80)
        painter.restore()


class Desk(QWidget):
    def __init__(self,settings=None):
        super().__init__()
        self.setWindowTitle("Session Desk · myDesktop")
        self.setWindowIcon(QIcon(str(ICON)))
        self.setMinimumSize(870,580)
        self.resize(1110,730)
        self.settings = settings if settings is not None else QSettings("SessionDesk","SessionDesk")
        self.pins = set(self.settings.value("pins", [], type=list))
        self.seen_completions = self.settings.value("seenCompletions", {})
        self.unread_grok = self.settings.value("unreadGrok", {})
        hours = self.settings.value("unreadRetentionHours", 24, type=int)
        self.unread_hours = hours if 1 <= hours <= MAX_UNREAD_HOURS else 24
        self.raw_rows = []
        self.rows = []
        self.working_order = {}
        self.last_opened_session = None
        self.requests = {}
        self.reading = False
        self.resetting = False
        self.reset_queued = False
        self.mode = BOARD
        self.issues = []
        self.setStyleSheet("""
            QWidget { color:#1b3036; background:white; font:14px 'Noto Sans CJK JP' }
            QWidget#side, QWidget#side QLabel, QWidget#side QPushButton { background:#f2f6f6 }
            QPushButton { padding:8px 12px; text-align:left; border-radius:7px; border:0 }
            QWidget#side QPushButton:hover, QPushButton:hover { background:#e4efed }
            QWidget#side QPushButton:checked { color:#006d62; background:#d9ece9; font-weight:bold }
            QLabel#brand { font-size:18px; font-weight:bold }
            QLabel#title { font-size:23px; font-weight:bold }
            QLabel#small { font-size:12px; color:#567072 }
            QLabel#brief { background:#eaf7f5; padding:12px 16px; color:#195950; border-radius:12px }
            QLineEdit { border-radius:9px; padding:7px 12px; background:#f4f6f6; border:1px solid #dde4e6 }
            QLineEdit:focus { border:1px solid #08776e }
            QListWidget { outline:none; border:0 }
            QMenu { padding:5px; border:1px solid #d7e3e1 }
            QMenu::item { padding:6px 14px }
            QMenu::item:selected { background:#e2efed }
        """)
        root = QHBoxLayout(self)
        root.setContentsMargins(0,0,0,0)
        root.setSpacing(0)
        side = QWidget(objectName="side")
        side.setFixedWidth(220)
        root.addWidget(side)
        left = QVBoxLayout(side)
        left.setContentsMargins(14,25,14,18)
        brand = QHBoxLayout()
        logo = QLabel()
        logo.setPixmap(self.windowIcon().pixmap(46,46))
        brand.addWidget(logo)
        brand.addWidget(QLabel("Session Desk",objectName="brand"),1)
        left.addLayout(brand)
        left.addSpacing(12)
        self.buttons = {}
        for name in [BOARD,TODO,PINS,*COLORS,ALL]:
            if name == "Codex":
                left.addSpacing(12)
                left.addWidget(QLabel("   サービス別の稼働状況",objectName="small"))
            b = QPushButton(name)
            b.setCheckable(True)
            b.clicked.connect(lambda _, n=name:self.select(n))
            left.addWidget(b)
            self.buttons[name] = b
        left.addStretch()
        self.stamp = QLabel("読み込み中…", objectName="small")
        self.stamp.setWordWrap(True)
        left.addWidget(self.stamp)
        unread_settings = QPushButton("未読の表示期間…")
        unread_settings.clicked.connect(self.edit_unread_hours)
        left.addWidget(unread_settings)
        refresh = QPushButton("↻    今すぐ更新   Ctrl+R")
        refresh.clicked.connect(self.refresh)
        left.addWidget(refresh)
        self.reset_button = QPushButton("⟲    同期をリセット")
        self.reset_button.clicked.connect(self.reset_sync)
        left.addWidget(self.reset_button)
        right = QVBoxLayout()
        root.addLayout(right,1)
        right.setContentsMargins(23,24,23,15)
        right.setSpacing(14)
        header = QHBoxLayout()
        self.title = QLabel("エージェントの稼働状況",objectName="title")
        header.addWidget(self.title,1)
        self.query = QLineEdit()
        self.query.setPlaceholderText("セッションを検索   Ctrl+F")
        self.query.setClearButtonEnabled(True)
        self.query.setFixedWidth(260)
        self.query.textChanged.connect(self.render)
        header.addWidget(self.query)
        right.addLayout(header)
        self.request_button = QPushButton()
        self.request_button.setStyleSheet("background:#fff3e4; color:#8d4918")
        self.request_button.clicked.connect(self.show_requests)
        right.addWidget(self.request_button)
        self.meters = Meters()
        right.addWidget(self.meters)
        self.brief = QLabel(objectName="brief")
        self.brief.setTextFormat(Qt.PlainText)
        self.brief.setWordWrap(True)
        right.addWidget(self.brief)
        self.list = QListWidget()
        self.row_offsets = {}
        self.row_motion = QVariantAnimation(self.list)
        self.row_motion.setStartValue(1.0)
        self.row_motion.setEndValue(0.0)
        self.row_motion.setDuration(220)
        self.row_motion.setEasingCurve(QEasingCurve.InOutCubic)
        self.row_motion.valueChanged.connect(lambda _: self.list.viewport().update())
        self.row_motion.finished.connect(self.row_offsets.clear)
        self.list.viewport().installEventFilter(self)
        self.list.setItemDelegate(Row(self))
        self.list.setUniformItemSizes(True)
        self.list.setMouseTracking(True)
        self.list.setVerticalScrollMode(QAbstractItemView.ScrollPerPixel)
        self.list.itemClicked.connect(self.click)
        for key in ("Return","Enter"):
            QShortcut(QKeySequence(key),self.list,activated=self.open_selected,context=Qt.WidgetShortcut)
        self.list.setContextMenuPolicy(Qt.CustomContextMenu)
        self.list.customContextMenuRequested.connect(self.context)
        right.addWidget(self.list,1)
        self.foot = QLabel("クリックで開く     ☆ でピン留め     右クリックで詳細",objectName="small")
        right.addWidget(self.foot)
        self.reader = Reader(self)
        self.reader.ready.connect(self.apply)
        self.reader.finished.connect(self.finish_refresh)
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.refresh)
        self.timer.start(15000)
        self.tray = QSystemTrayIcon(self.windowIcon(),self)
        self.tray.setToolTip("Session Desk")
        menu = QMenu(self)
        self.usage_menu = menu
        self.usage_actions = []
        self.usage = []
        self.warned = {}
        self.usage_end = menu.addSeparator()
        menu.addAction("Session Desk を開く",self.present)
        menu.addAction("更新",self.refresh)
        menu.addAction("終了",QApplication.quit)
        self.tray.setContextMenu(menu)
        self.tray.activated.connect(lambda reason:self.present() if reason == QSystemTrayIcon.Trigger else None)
        if QSystemTrayIcon.isSystemTrayAvailable():
            self.tray.show()
        for key, fn in [("Ctrl+R",self.refresh),("Ctrl+F",self.query.setFocus),("Ctrl+Q",QApplication.quit)]:
            QShortcut(QKeySequence(key),self,activated=fn)
        self.select(BOARD)

    def present(self):
        self.showNormal()
        self.raise_()
        self.activateWindow()

    def closeEvent(self, event):
        if self.tray.isVisible():
            event.ignore()
            self.hide()
        else:
            event.accept()

    def refresh(self):
        if not self.reading:
            self.reading = True
            self.reader.start()

    def reset_sync(self):
        if self.resetting:
            return
        self.resetting = True
        self.reset_queued = self.reading
        self.reset_button.setEnabled(False)
        self.stamp.setText("同期をリセット中…")
        self.refresh()

    def finish_refresh(self):
        self.reading = False
        if self.reset_queued:
            self.reset_queued = False
            self.refresh()
        elif self.resetting:
            self.resetting = False
            self.reset_button.setEnabled(True)

    def apply(self,data):
        if self.reset_queued:
            return
        self.issues = data["issues"]
        before = self.requests
        sessions = data["sessions"]
        if data["issues"] and not self.resetting:
            received = {identity(r) for r in sessions}
            sessions = sessions + [r for key,r in before.items()
                                   if key not in received and source(r) in data["issues"]]
        self.raw_rows = sessions
        self.update_rows()
        self.stamp.setText("myDesktop   " + time.strftime("%H:%M:%S") + " 更新" +
                           ("\n取得失敗  " + ", ".join(data["issues"]) if data["issues"] else ""))
        self.show_usage(data.get("usage", []))
        self.requests = {identity(r):r for r in self.rows if r["status"] == WAITING}
        for key, row in self.requests.items():
            if key not in before or before[key].get("waitingSince") != row.get("waitingSince"):
                self.notify_request(key, row)
        self.render(animate=True)

    def edit_unread_hours(self):
        hours, accepted = QInputDialog.getInt(self, "未読の表示期間",
            "応答の完了や最終更新からの時間", self.unread_hours, 1, MAX_UNREAD_HOURS)
        if accepted:
            self.set_unread_hours(hours)

    def set_unread_hours(self,hours):
        self.unread_hours = hours
        self.settings.setValue("unreadRetentionHours",hours)
        self.settings.sync()
        self.update_rows()
        self.render()

    def update_rows(self):
        now = time.time()
        grok = {key:stamp for key,stamp in self.unread_grok.items() if stamp >= now - MAX_UNREAD_HOURS * 3600}
        for row in self.raw_rows:
            stamp = row["updated"]
            if (row["kind"] == "grok" and row["status"] == UNREAD and stamp >= now - MAX_UNREAD_HOURS * 3600
                    and self.seen_completions.get(identity(row),0) < stamp):
                grok[identity(row)] = stamp
        if grok != self.unread_grok:
            self.unread_grok = grok
            self.settings.setValue("unreadGrok",grok)
        cutoff = now - self.unread_hours * 3600
        self.rows = sorted((self.completion_status(row,cutoff) for row in self.raw_rows),
                           key=lambda row:(-row["updated"],identity(row)))
        working = [identity(row) for row in self.rows if row["status"] == ACTIVE]
        active = set(working)
        incoming = [key for key in working if key not in self.working_order]
        remaining = [key for key in self.working_order if key in active]
        self.working_order = {key:index for index,key in enumerate(incoming + remaining)}

    def completion_status(self,row,cutoff):
        status = row["status"]
        completion = row.get("completionAt")
        key = identity(row)
        if row["kind"] == "grok" and (status == UNREAD or
                status == HISTORY and self.unread_grok.get(key) == row["updated"]):
            status, completion = UNREAD, row["updated"]
        if completion is None or status not in (DONE, UNREAD):
            return row
        if self.seen_completions.get(key,0) >= completion or completion < cutoff:
            return dict(row,status=HISTORY if row["kind"] == "grok" else DONE)
        return dict(row,status=UNREAD,completionAt=completion)

    def acknowledge(self,row):
        key, completion = identity(row), row["completionAt"]
        self.seen_completions[key] = max(self.seen_completions.get(key,0),completion)
        self.settings.setValue("seenCompletions",self.seen_completions)
        self.settings.sync()
        self.update_rows()
        self.render()

    def notify_request(self,key,row):
        process = QProcess(self)

        def finished():
            current = self.requests.get(key)
            if (bytes(process.readAllStandardOutput()).strip() == b"open" and current
                    and current.get("waitingSince") == row.get("waitingSince")):
                self.open(current)
            process.deleteLater()

        process.finished.connect(finished)
        process.errorOccurred.connect(lambda error: process.deleteLater() if error == QProcess.FailedToStart else None)
        title = "入力または承認を待っています"
        if row.get("awaitingApproval"):
            title = status_label(row)
        elif row.get("awaitingAnswer"):
            title = "質問への回答を待っています"
        process.start("/usr/bin/notify-send", ["--app-name=Session Desk", "--icon=" + str(ICON),
                      "--expire-time=12000", "--action=open=セッションを開く",
                      title,
                      SOURCES[row["kind"]]])

    def show_requests(self):
        if len(self.requests) == 1:
            self.open(next(iter(self.requests.values())))
        elif self.requests:
            self.select(BOARD)

    def show_usage(self, providers):
        self.usage = providers
        self.meters.set(providers)
        lines = [usage.headline(p) for p in providers]
        for action in self.usage_actions:
            self.usage_menu.removeAction(action)
        self.usage_actions = []
        for p in providers:
            for text in [p["name"] + ("   " + p["note"] if p["note"] else "")] + [
                    "     %s  %s%s" % (m["name"], "—" if m["used"] is None else "%d%%" % round(m["used"]),
                                     "   リセット " + usage.until(m["resets"]) if usage.until(m["resets"]) else "")
                    for m in p["meters"]]:
                action = self.usage_menu.addAction(text)
                action.setEnabled(False)
                self.usage_menu.insertAction(self.usage_end, action)
                self.usage_actions.append(action)
        self.tray.setIcon(tray_icon(self.windowIcon(), providers) if providers else self.windowIcon())
        self.tray.setToolTip("\n".join(["Session Desk"] + lines))
        # 80% と 100% を超えたときに一度だけ通知する。リセットで解除
        for p in providers:
            for m in p["meters"]:
                key = p["name"] + "/" + m["name"]
                mark = 0 if m["used"] is None else 100 if m["used"] >= 100 else 80 if m["used"] >= 80 else 0
                before = self.warned.get(key)
                self.warned[key] = mark
                if before is not None and mark > before and self.tray.isVisible():
                    left = usage.until(m["resets"])
                    self.tray.showMessage("%s の%s枠が %d%%" % (p["name"], m["name"], round(m["used"])),
                                          "リセット " + left if left else "", QSystemTrayIcon.Warning, 8000)

    def select(self,name):
        self.mode = name
        self.title.setText("エージェントの稼働状況" if name == BOARD else name)
        self.query.clear()
        self.render()
        self.list.scrollToTop()

    def row_offset(self, key):
        return round(self.row_offsets.get(key, 0) * self.row_motion.currentValue())

    def eventFilter(self, target, event):
        # The list's hit targets use the final layout while its rows are in motion.
        if self.row_offsets and target == self.list.viewport() and event.type() in (
            QEvent.MouseButtonPress, QEvent.MouseButtonRelease, QEvent.MouseButtonDblClick, QEvent.ContextMenu
        ):
            return True
        return super().eventFilter(target, event)

    def visible_row_positions(self):
        positions = {}
        y = 0
        while y < self.list.viewport().height():
            item = self.list.itemAt(1, y)
            if item is None:
                break
            box = self.list.visualItemRect(item)
            key = identity(item.data(Qt.UserRole))
            positions[key] = box.y() + self.row_offset(key)
            y = box.bottom() + 1
        return positions

    def render(self, animate=False):
        count = len(self.requests)
        self.request_button.setVisible(count > 0 and self.mode not in (BOARD,*COLORS))
        self.request_button.setText(f"操作待ち {count} 件    " + ("セッションを開く" if count == 1 else "一覧を表示"))
        words = self.query.text().casefold().split()
        pos = self.list.verticalScrollBar().value()
        counts = collections.Counter()
        current = self.list.currentItem()
        selected = identity(current.data(Qt.UserRole)) if current else None
        before = self.visible_row_positions() if animate and self.list.isVisible() and not QApplication.mouseButtons() else {}
        self.row_motion.stop()
        self.row_offsets.clear()
        self.list.setUpdatesEnabled(False)
        self.list.clear()
        board = self.mode in (BOARD,*COLORS)
        ranks = collections.Counter()
        rows = sorted(self.rows,key=lambda row:(agent_rank(row),self.working_order.get(identity(row),0))) if board else self.rows
        for r in rows:
            provider = source(r)
            rank = agent_rank(r)
            labels = [ALL]
            if rank < 3 and (r["status"] == WAITING or provider not in self.issues):
                labels.extend([BOARD,provider])
            if r["status"] in ATTENTION:
                labels.append(TODO)
            if identity(r) in self.pins:
                labels.append(PINS)
            counts.update(labels)
            if self.mode not in labels:
                continue
            if words:
                text = " ".join([r["title"],r["detail"],r["folder"],r["request"],source_label(r),account_label(r),r["key"]]).casefold()
                if not all(word in text for word in words):
                    continue
            item = QListWidgetItem()
            item.setData(Qt.UserRole,r)
            self.list.addItem(item)
            ranks[rank] += 1
            if selected == identity(r):
                self.list.setCurrentItem(item)
        self.list.setUpdatesEnabled(True)
        self.list.verticalScrollBar().setValue(pos)
        for name,b in self.buttons.items():
            b.setChecked(name == self.mode)
            b.setText(name if name == ALL else name+"     "+str(counts[name]))
        self.brief.setVisible(board)
        self.brief.setText(f"操作待ち {ranks[0]}件     実行中 {ranks[1]}件     未読 {ranks[2]}件")
        self.foot.setText(f"{self.list.count()}件      クリックで開く     ✓ で確認済み     ☆ でピン留め     右クリックで詳細")
        if before:
            self.list.doItemsLayout()
            for key, y in self.visible_row_positions().items():
                if key in before and before[key] != y:
                    self.row_offsets[key] = before[key] - y
            if self.row_offsets:
                self.row_motion.start()

    def pin(self,r):
        self.pins.symmetric_difference_update([identity(r)])
        self.settings.setValue("pins",sorted(self.pins))
        self.settings.sync()
        self.render()

    def click(self,item):
        from PyQt5.QtGui import QCursor
        pos = self.list.viewport().mapFromGlobal(QCursor.pos())
        r = item.data(Qt.UserRole)
        right = self.list.viewport().width()
        if pos.x() >= right-50:
            self.pin(r)
        elif pos.x() >= right-80 and r["status"] == UNREAD:
            self.acknowledge(r)
        else:
            self.open(r)

    def open_selected(self):
        item = self.list.currentItem()
        if item:
            self.open(item.data(Qt.UserRole))

    def open(self,r):
        self.last_opened_session = identity(r)
        self.list.viewport().update()
        try:
            launch(r)
        except (ValueError, OSError, RuntimeError) as error:
            QMessageBox.warning(self,"開けません",str(error))
        else:
            if r["status"] == UNREAD:
                self.acknowledge(r)

    def context(self,pos):
        item = self.list.itemAt(pos)
        if not item:
            return
        r = item.data(Qt.UserRole)
        menu = QMenu(self)
        menu.addAction("セッションを開く",lambda:self.open(r))
        menu.addAction("ピンを外す" if identity(r) in self.pins else "ピン留め",lambda:self.pin(r))
        menu.addAction("詳細を表示",lambda:self.details(r))
        if r["status"] == UNREAD and r.get("completionAt") is not None:
            menu.addAction("この一覧で確認済みにする",lambda:self.acknowledge(r))
        command = resume_command(r)
        if command:
            menu.addAction("再開コマンドをコピー",lambda:QApplication.clipboard().setText(command))
        menu.addAction("セッションIDをコピー",lambda:QApplication.clipboard().setText(r["key"]))
        menu.exec_(self.list.viewport().mapToGlobal(pos))

    def details(self,r):
        dialog = QMessageBox(self)
        dialog.setTextFormat(Qt.PlainText)
        dialog.setWindowTitle(source_label(r) + " · " + status_label(r))
        dialog.setText(r["title"])
        dialog.setInformativeText("\n\n".join(v for v in [r["folder"],r["request"],r["detail"]] if v))
        dialog.exec_()


def main():
    app = QApplication(sys.argv)
    app.setDesktopFileName("session-desk")
    app.setApplicationName("Session Desk")
    app.setWindowIcon(QIcon(str(ICON)))
    if "--smoke" in sys.argv:
        from unittest.mock import patch

        test_config = tempfile.TemporaryDirectory()
        settings_path = str(Path(test_config.name) / "settings.ini")
        win = Desk(QSettings(settings_path,QSettings.IniFormat))
        notices = []
        win.notify_request = lambda key,row: notices.append(key)
        now = time.time()
        win.apply({"sessions":[dict(kind=k,key=str(i),title=t,detail=d,folder="/dev/demo",request="",accountID="demo-codex" if k == "codex" else None,
                       updated=now-i*1000,status=s) for i,(k,t,d,s) in enumerate([
                       ("codex","セッション管理アプリの実装","Linux の表示をテストしています。",ACTIVE),
                       ("grok","論文ウォッチ","新着論文が3件あります。",UNREAD),
                       ("code","合成結果の比較","基準を指定してください。",WAITING),
                       ("gravity","ベンチマーク","計算を実行しました。",DONE)])],"issues":[],
                   "usage":[dict(name="Codex",observed=now-120,plan="",note="",meters=[
                                 dict(name="5時間",used=34.0,resets=now+7200),dict(name="週",used=19.0,resets=now+400000)]),
                            dict(name="Claude",observed=now-60,plan="",note="上限到達  18:30 に解除",meters=[
                                 dict(name="5時間",used=100.0,resets=now+3000),dict(name="週",used=72.0,resets=now+200000)])]})
        win.show()
        app.processEvents()
        assert win.list.count()==3 and win.mode == BOARD
        assert [win.list.item(i).data(Qt.UserRole)["status"] for i in range(win.list.count())] == [WAITING, ACTIVE, UNREAD]
        assert notices == ["code/2"]
        win.apply({"sessions":win.rows,"issues":[],"usage":win.usage})
        assert notices == ["code/2"]
        assert not win.row_offsets
        initial_rows = win.raw_rows
        grok = initial_rows[1]
        moved = dict(grok, status=WAITING, waitingSince=now)
        with patch.object(win, "notify_request"):
            win.apply({"sessions":[initial_rows[0], moved, *initial_rows[2:]],
                       "issues":[],"usage":win.usage})
        assert win.list.item(0).data(Qt.UserRole)["key"] == grok["key"]
        assert win.row_offset(identity(grok)) > 0
        win.row_motion.setCurrentTime(win.row_motion.duration())
        assert win.row_offset(identity(grok)) == 0
        win.apply({"sessions":initial_rows,"issues":[],"usage":win.usage})
        win.select("Codex")
        assert win.list.count()==1 and win.list.item(0).data(Qt.UserRole)["kind"] == "codex"
        win.select(BOARD)
        session_rows = win.rows
        without_request = [r for r in session_rows if r["status"] != WAITING]
        win.apply({"sessions":without_request,"issues":["Claude"],"usage":win.usage})
        assert win.list.count()==3 and notices == ["code/2"]
        win.apply({"sessions":without_request,"issues":[],"usage":win.usage})
        assert win.list.count()==2 and not win.requests
        win.apply({"sessions":session_rows,"issues":[],"usage":win.usage})
        assert len(win.usage_actions)==6 and "Claude" in win.tray.toolTip()
        with patch(__name__ + ".launch"):
            win.open(session_rows[2])
            assert win.last_opened_session == identity(session_rows[2])
            win.open(session_rows[0])
        win.list.clearSelection()
        win.apply({"sessions":session_rows,"issues":[],"usage":win.usage})
        assert win.last_opened_session == identity(session_rows[0])
        app.processEvents()
        assert win.grab().save(sys.argv[-1])
        win.select("Claude")
        assert win.list.count()==1
        win.select(ALL)
        assert win.list.count()==4
        win.query.setText("ベンチ")
        assert win.list.count()==1
        win.select("Claude")
        finished = dict(session_rows[2], status=DONE, completionAt=now-86300, updated=now)
        old = dict(finished, key="old", status=UNREAD, completionAt=now-86500)
        win.apply({"sessions":[finished,old],"issues":[],"usage":win.usage})
        assert win.list.count()==1 and win.list.item(0).data(Qt.UserRole)["status"] == UNREAD
        win.set_unread_hours(48)
        assert win.list.count()==2 and Desk(QSettings(settings_path,QSettings.IniFormat)).unread_hours==48
        win.set_unread_hours(24)
        assert win.list.count()==1
        opened = win.list.item(0).data(Qt.UserRole)
        with patch(__name__ + ".launch"):
            win.open(opened)
        assert win.list.count()==0 and len(win.rows)==2
        finished["completionAt"] = now
        win.apply({"sessions":[finished,old],"issues":[],"usage":win.usage})
        assert win.list.count()==1
        grok = next(row for row in session_rows if row["kind"] == "grok")
        win = Desk(QSettings(settings_path,QSettings.IniFormat))
        win.apply({"sessions":[dict(grok,status=HISTORY)],"issues":[],"usage":[]})
        assert win.list.count()==1 and win.rows[0]["status"] == UNREAD
        win.acknowledge(win.rows[0])
        assert win.list.count()==0 and win.rows[0]["status"] == HISTORY
        first = dict(session_rows[0], status=ACTIVE, updated=now)
        second = dict(session_rows[2], status=ACTIVE, updated=now-10)
        win.apply({"sessions":[first,second],"issues":[],"usage":[]})
        assert identity(win.list.item(0).data(Qt.UserRole)) == identity(first)
        second = dict(second, updated=now+10, detail="実行中の作業メモ")
        win.apply({"sessions":[first,second],"issues":[],"usage":[]})
        assert identity(win.list.item(0).data(Qt.UserRole)) == identity(first)
        assert win.list.item(1).data(Qt.UserRole)["detail"] == second["detail"]
        incoming = dict(grok, status=ACTIVE, updated=now+20)
        win.apply({"sessions":[first,second,incoming],"issues":[],"usage":[]})
        assert identity(win.list.item(0).data(Qt.UserRole)) == identity(incoming)
        print("PASS desktop render, row motion, stable active rows, provider filter, Japanese search, usage meters, unread retention")
        return 0
    name = os.path.join(os.environ.get("XDG_RUNTIME_DIR","/run/user/"+str(os.getuid())),
                        "sessiondesk-"+os.environ.get("DISPLAY","").replace("/","_"))
    socket = QLocalSocket()
    socket.connectToServer(name)
    if socket.waitForConnected(500):
        socket.disconnectFromServer()
        return 0
    server = QLocalServer()
    server.setSocketOptions(QLocalServer.UserAccessOption)
    if not server.listen(name):
        if socket.error() != QLocalSocket.ConnectionRefusedError:
            return 1
        QLocalServer.removeServer(name)
        if not server.listen(name):
            return 1
    win = Desk()

    def reopen():
        while server.hasPendingConnections():
            server.nextPendingConnection().deleteLater()
        win.present()

    server.newConnection.connect(reopen)
    win.show()
    win.refresh()
    result = app.exec_()
    server.close()
    win.reader.wait()
    return result


if __name__ == "__main__":
    sys.exit(main())
