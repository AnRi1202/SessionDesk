import SwiftUI

struct BodySearchResults: View {
    @ObservedObject var desk: Desk
    @ViewState private var hits = [String:BodyMatch]()
    @ViewState private var finishedQuery: String?
    @ViewState private var searchFailed = false

    var body: some View {
        let query = desk.query.trimmingCharacters(in:.whitespacesAndNewlines)
        VStack(alignment:.leading,spacing:10) {
            Text(desk.bodyIndexEnabled ? desk.indexProgress : "本文の索引は設定でオフになっています")
                .foregroundStyle(.secondary)
            if desk.bodyIndexEnabled && !query.isEmpty {
                let items = desk.snapshot.sessions.filter { !$0.remote && hits[$0.id] != nil }
                if finishedQuery != query { ProgressView() }
                else if searchFailed { Text("索引を読み込めませんでした") }
                else if items.isEmpty { Text("一致するセッションがありません") }
                else {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:12) {
                            ForEach(items) { item in
                                Button { desk.open(item.app,item) } label: {
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(item.title).fontWeight(.medium)
                                        if !desk.privateView, let hit = hits[item.id] {
                                            Text("\(Text(verbatim:hit.before))\(Text(verbatim:hit.match).bold().foregroundStyle(Color.lagoon))\(Text(verbatim:hit.after))")
                                        }
                                        Text([item.updated.formatted(),item.sourceLabel,item.folder].filter { !$0.isEmpty }.joined(separator:" · "))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            Spacer(minLength:0)
        }.padding().frame(maxWidth:.infinity,alignment:.leading)
        .task(id:[query,desk.indexProgress,String(desk.privateView),String(desk.bodyIndexEnabled)]) {
            guard desk.bodyIndexEnabled, !query.isEmpty else { hits = [:]; finishedQuery = nil; return }
            let index = desk.searchIndex, previews = !desk.privateView
            do {
                try await Task.sleep(for:.milliseconds(160))
                let result = try await Task.detached(priority:.utility) { try index.search(query,previews:previews) }.value
                try Task.checkCancellation()
                hits = result
                searchFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                hits = [:]
                searchFailed = true
            }
            finishedQuery = query
        }
    }
}
