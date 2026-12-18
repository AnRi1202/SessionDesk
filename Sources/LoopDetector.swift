import Foundation

struct TokenUsage: Equatable, Sendable {
    var input = 0, output = 0, cached = 0
    var partial = false
    var label: String { (partial ? "末尾 " : "") + "入\(input) 出\(output) 読込\(cached)" }
}

struct LoopDetector {
    static let window = 20, warning = 4, growthLimit = 20000, errorLimit = 3
    static let byteLimit = 524288
    private var baseline: (String,Int)?
    private(set) var testFailed = false

    mutating func observe(_ git: GitInsight) -> Int {
        guard let usage, !git.delta.isEmpty else { return level }
        let count = usage.input + usage.output
        let key = git.branch + "/" + git.delta
        if let (prior,start) = baseline, prior == key, count >= start {
            if count - start >= Self.growthLimit { return max(1,level) }
        } else { baseline = (key,count) }
        return level
    }

    private mutating func testResult(_ text: String) {
        if text.range(of:#"(?m)^(?:Tests:\s+[1-9]\d* failed|test result: FAILED\.|[1-9]\d* failed(?:, | in )|Executed \d+ tests?, with [1-9]\d* failures?)"#,options:.regularExpression) != nil {
            testFailed = true
        } else if text.range(of:#"(?m)^(?:Tests:\s+\d+ passed, \d+ total|test result: ok\.|\d+ passed in |Executed \d+ tests?, with 0 failures?)"#,options:.regularExpression) != nil {
            testFailed = false
        }
    }

    private var stamp: FileStamp?
    private var pending = Data()
    private var partial = false
    private var messages: [String] = []
    private var actions: [Int] = []
    private var errors: [Int] = []
    private(set) var usage: TokenUsage?

    var level: Int {
        func repeats(_ values: [Int]) -> Int {
            guard let last = values.last else { return 0 }
            return values.filter { $0 == last }.count
        }
        let calls = repeats(actions)
        if repeats(errors) >= Self.errorLimit { return 2 }
        return calls >= Self.warning ? 1 : 0
    }

    private mutating func record(_ value: Any, error: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.fragmentsAllowed]) else { return }
        if error {
            errors.append(data.hashValue)
            errors = Array(errors.suffix(Self.window))
        } else {
            actions.append(data.hashValue)
            actions = Array(actions.suffix(Self.window))
        }
    }

    mutating func consume(_ event: Object) {
        if let payload = event["payload"] as? Object {
            switch payload["type"] as? String {
            case "task_started":
                baseline = nil
                testFailed = false
                actions = []
                errors = []
            case "token_count":
                if let info = payload["info"] as? Object, let total = info["total_token_usage"] as? Object,
                   let input = total["input_tokens"] as? Int, let output = total["output_tokens"] as? Int {
                    usage = TokenUsage(input:input,output:output,cached:total["cached_input_tokens"] as? Int ?? 0)
                }
            case "function_call","custom_tool_call":
                if let name = payload["name"] as? String, let raw = (payload["arguments"] ?? payload["input"]) as? String {
                    let args = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? Object
                    record([name,args?["cmd"] ?? args?["command"] ?? raw] as [Any])
                }
            case "function_call_output":
                if let result = payload["output"] as? String { testResult(result) }
                if let result = payload["output"] as? String,
                   result.range(of:#"(?m)^(Process exited with code |Exit code: )[1-9][0-9]*$"#,options:.regularExpression) != nil,
                   let body = result.components(separatedBy:"Output:\n").last, !body.isEmpty {
                    record(body,error:true)
                } else { errors = [] }
            default: break
            }
        }
        guard let message = event["message"] as? Object else { return }
        if let u = message["usage"] as? Object, let input = u["input_tokens"] as? Int, let output = u["output_tokens"] as? Int {
            let id = message["id"] as? String
            if id == nil || !messages.contains(id!) {
                if let id { messages = Array((messages + [id]).suffix(200)) }
                var total = usage ?? TokenUsage(partial:partial)
                total.input += input
                total.output += output
                total.cached += u["cache_read_input_tokens"] as? Int ?? 0
                usage = total
            }
        }
        if event["type"] as? String == "user", message["content"] is String {
            baseline = nil
            testFailed = false
            actions = []
            errors = []
        }
        for block in message["content"] as? [Object] ?? [] {
            switch block["type"] as? String {
            case "tool_use":
                if let name = block["name"] as? String, let args = block["input"] as? Object {
                    record([name,args] as [Any])
                }
            case "tool_result":
                if let text = block["content"] as? String { testResult(text) }
                if block["is_error"] as? Bool == true, let content = block["content"] {
                    record(content,error:true)
                } else { errors = [] }
            default: break
            }
        }
    }

    mutating func update(_ url: URL) {
        guard let next = FileStamp.read(url), next != stamp,
              let file = try? FileHandle(forReadingFrom:url) else { return }
        defer { try? file.close() }
        var start = stamp?.size ?? 0
        if stamp?.inode != next.inode || next.size <= start || next.size - start > Self.byteLimit {
            self = LoopDetector()
            start = max(0,next.size - Int64(Self.byteLimit))
            partial = start > 0
        }
        guard (try? file.seek(toOffset:UInt64(start))) != nil,
              let bytes = try? file.read(upToCount:Int(next.size - start)) else { return }
        if partial && stamp == nil {
            pending = Data(bytes.drop(while: { $0 != 10 }))
        } else { pending.append(bytes) }
        let lines = pending.split(separator:10,omittingEmptySubsequences:false)
        for line in lines.dropLast() where !line.isEmpty {
            if let event = try? JSONSerialization.jsonObject(with:line) as? Object { consume(event) }
        }
        pending = Data(lines.last ?? Data())
        if pending.count > Self.byteLimit { pending = Data() }
        stamp = next
    }
}

extension Session {
    var insightWarning: Bool { testFailed || git.failed || loopLevel > 0 }
    var insightLabel: String {
        [testFailed ? "テスト失敗" : "",loopLevel > 0 ? "空回りの可能性" : "",git.pr,git.branch,git.delta,git.upstream,tokens?.label ?? ""]
            .filter { !$0.isEmpty }.joined(separator:" · ")
    }
    var insightDetail: String {
        ([insightLabel] + git.files).joined(separator:"\n")
    }
}
