import AppKit
import SwiftUI

// 日報・週報の閲覧・生成シート、書き出し設定シート、grokのタスク（AI_TODO.md）表示部品。

struct ReportSheet: View {
    @ObservedObject var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var kind: PeriodReportKind
    @ViewState private var target: PeriodReportTarget = .current
    @ViewState private var copied = false

    init(desk: Desk, initialKind: PeriodReportKind) {
        self.desk = desk
        _kind = ViewState(wrappedValue: initialKind)
    }

    private var report: PeriodReport? {
        desk.currentReport(for: kind)
    }

    private var isGenerating: Bool {
        desk.generatingReportKind != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(kind.label).font(.title2.bold())
                Picker("種類", selection: $kind) {
                    ForEach(PeriodReportKind.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                Picker("対象期間", selection: $target) {
                    Text(kind == .daily ? "今日" : "直近7日").tag(PeriodReportTarget.current)
                    Text(kind == .daily ? "昨日" : "先週").tag(PeriodReportTarget.previous)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                Spacer()
                Button {
                    Task { await generateNow() }
                } label: {
                    if isGenerating {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("作成中…")
                        }
                    } else {
                        Label("今すぐ作る", systemImage: "sparkles")
                    }
                }.buttonStyle(.borderedProminent).tint(Color.lagoon).disabled(isGenerating)
            }

            if let report {
                summaryBar(report.summary)
                exportBanner(report)
                ScrollView {
                    Text(report.markdown)
                        .font(.system(size: 13))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.rule))
            } else if isGenerating {
                VStack(spacing: 10) {
                    ProgressView("集計して\(kind.label)を作成しています…")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Text("\(kind.label)はまだ作成されていません。")
                        .foregroundStyle(.secondary)
                    Button("今すぐ作る") {
                        Task { await generateNow() }
                    }.buttonStyle(.bordered)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 10) {
                if let report {
                    let meta = report.usedAI
                        ? "外部 AI（\(report.serviceName ?? desk.monitorService.label)）で文章化"
                        : "ソフトウェア集計で作成"
                    Text("\(meta) · \(report.generatedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let report {
                    Button(copied ? "コピーしました" : "Markdown をコピー") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report.markdown, forType: .string)
                        copied = true
                    }.buttonStyle(.bordered)
                }
                Button("書き出し設定…") {
                    desk.sheet = .reportSettings
                }.buttonStyle(.bordered)
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 680, height: 560)
        .onAppear {
            if report == nil {
                Task { await generateNow(allowAI:false) }
            }
        }
        .onChange(of: kind) { _, _ in
            copied = false
            if report == nil {
                Task { await generateNow(allowAI:false) }
            }
        }
        .onChange(of: target) { _, _ in
            copied = false
        }
    }

    private func generateNow(allowAI: Bool = true) async {
        copied = false
        _ = await desk.generatePeriodReport(kind: kind, target: target, allowAI:allowAI)
    }

    private func summaryBar(_ summary: PeriodReportSummary) -> some View {
        HStack(spacing: 12) {
            metricPill("完了", "\(summary.completed.count)件", tint: Color.lagoon)
            let waitText = summary.waitingTotalSeconds > 0
                ? "\(summary.waitingCount)回（\(PeriodReportBuilder.formatDuration(summary.waitingTotalSeconds))）"
                : "\(summary.waitingCount)回"
            metricPill("操作待ち", waitText, tint: StateTag.waiting.tint)
            metricPill("実行中", "\(summary.stillWorking.count)件", tint: StateTag.working.tint)
            metricPill("エラー", "\(summary.errors.count)件", tint: summary.errors.isEmpty ? .secondary : .orange)
            Spacer()
            Text("Mac \(summary.macSessionCount) / myDesktop \(summary.remoteSessionCount)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func metricPill(_ label: String, _ value: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).foregroundStyle(tint)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Color.rule.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder
    private func exportBanner(_ report: PeriodReport) -> some View {
        switch report.exportOutcome {
        case .written(let path):
            HStack(spacing: 8) {
                Image(systemName: "doc.text.fill").foregroundStyle(Color.lagoon)
                Text("Obsidian に保存済み: \((path as NSString).lastPathComponent)")
                    .font(.caption).lineLimit(1).help(path)
                Spacer()
                Button("Finder で表示") {
                    revealInFinder(path: path)
                }.buttonStyle(.link).font(.caption)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.lagoon.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        case .skippedHumanFile(let path):
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled").foregroundStyle(.orange)
                Text("既存ファイルに自動生成マーカーがないため上書きしませんでした")
                    .font(.caption).foregroundStyle(.orange).help(path)
                Spacer()
                Button("Finder で表示") {
                    revealInFinder(path: path)
                }.buttonStyle(.link).font(.caption)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
        case .failed(let message):
            Text("書き出しに失敗しました: \(message)")
                .font(.caption).foregroundStyle(.orange)
        case .disabled:
            EmptyView()
        }
    }
}

struct ReportSettingsSheet: View {
    @ObservedObject var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @ViewState private var directory = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("日報・週報の書き出し設定").font(.title2.bold())
            Toggle("Obsidian に書き出す", isOn: $desk.reportExportEnabled)
            VStack(alignment: .leading, spacing: 6) {
                Text("出力先フォルダ").font(.callout.weight(.semibold))
                TextField("~/Documents/obsidian/planning/agent-reports", text: $directory)
                    .textFieldStyle(.roundedBorder)
                Text("先頭に generated_by: session-desk があるファイルだけ上書きします。人が書いたファイルは上書きしません。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("アプリ起動中、日付が変わった最初の更新で前日分の日報（月曜は前週分の週報も）を自動作成します。外部 AI の自動呼び出しは 1 日 1 回までに制限します。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("既定に戻す") {
                    directory = ""
                }
                Spacer()
                Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    desk.setReportExportDirectory(directory)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 470)
        .onAppear { directory = desk.reportExportDirectory }
    }
}

struct AITodoSection: View {
    @ObservedObject var desk: Desk
    @ViewState private var expanded = false
    @ViewState private var showDone = false

    private var entries: [AITodoEntry] {
        let all = desk.aiTodo.entries
        if showDone { return all }
        let active = all.filter { $0.status != .done }
        return active.isEmpty ? all : active
    }

    var body: some View {
        let todo = desk.aiTodo
        if todo.exists {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("grokのタスク").font(.system(size: 12, weight: .semibold))
                        }
                    }.buttonStyle(.plain)
                    Spacer(minLength: 4)
                    statusCount("処理中", todo.inProgressCount, color: Color.lagoon)
                    statusCount("待機", todo.pendingCount, color: .secondary)
                    statusCount("完了", todo.doneCount, color: .green)
                    if todo.blockedCount > 0 {
                        statusCount("不可", todo.blockedCount, color: .orange)
                    }
                }
                if expanded {
                    if todo.entries.isEmpty {
                        Text("キューにタスクはありません。").font(.caption).foregroundStyle(.secondary)
                    } else {
                        if todo.doneCount > 0 && todo.doneCount < todo.entries.count {
                            HStack {
                                Spacer()
                                Button(showDone ? "未完了のみ" : "完了も表示（全\(todo.entries.count)件）") {
                                    showDone.toggle()
                                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.lagoon)
                            }
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(entries) { entry in
                                    todoRow(entry)
                                }
                            }
                        }.frame(maxHeight: 168)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 18).padding(.bottom, 10)
        }
    }

    private func statusCount(_ label: String, _ count: Int, color: Color) -> some View {
        Text("\(label) \(count)")
            .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
            .foregroundStyle(count > 0 ? color : Color.secondary.opacity(0.55))
    }

    private func todoRow(_ entry: AITodoEntry) -> some View {
        HStack(spacing: 7) {
            Button {
                if let sessionID = entry.linkedSessionID,
                   let session = desk.snapshot.sessions.first(where: { $0.id == sessionID }) {
                    desk.open(session.app, session)
                }
            } label: {
                HStack(spacing: 7) {
                    Circle().fill(tint(for: entry.status)).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(entry.status.rawValue)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(tint(for: entry.status))
                            Text(entry.task.id)
                                .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                            if let machine = entry.linkedSessionMachine {
                                Text(machine).font(.system(size: 10)).foregroundStyle(.tertiary)
                            }
                        }
                        Text(entry.task.title)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                        if !entry.task.reason.isEmpty && entry.status == .blocked {
                            Text(entry.task.reason)
                                .font(.system(size: 10.5)).foregroundStyle(.orange).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if entry.linkedSessionID != nil {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(entry.linkedSessionID == nil)
            .help(entry.linkedSessionTitle.map { "紐づくセッションを開く: \($0)" } ?? "紐づくセッションが見つかりません")

            if let path = entry.primaryResultPath {
                Button {
                    revealInFinder(path: path)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11)).foregroundStyle(Color.lagoon)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help("Finder で結果ファイルを表示: \((path as NSString).lastPathComponent)")
                .accessibilityLabel("Finder で結果ファイルを表示")
            }
        }
        .padding(.horizontal, 6)
        .background(Color.rule.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
    }

    private func tint(for status: AITodoStatus) -> Color {
        switch status {
        case .inProgress: Color.lagoon
        case .pending: .secondary
        case .done: .green
        case .blocked: .orange
        }
    }
}

func revealInFinder(path: String) {
    let url = URL(fileURLWithPath: path)
    let fm = FileManager.default
    if fm.fileExists(atPath: url.path) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
        let parent = url.deletingLastPathComponent()
        if fm.fileExists(atPath: parent.path) {
            NSWorkspace.shared.open(parent)
        }
    }
}
