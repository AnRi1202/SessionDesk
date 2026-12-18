import Foundation

/// 日本語は文字の連続、英数字は単語単位で比較する。非公開の会話本文は検索索引に保存しない。
struct Topics {
    let sessions: [Session]
    let vectors: [[String:Double]]

    init(_ sessions: [Session]) {
        self.sessions = sessions
        var counts: [String:Int] = [:]
        let terms = sessions.map { item in
            let words = Self.features(item.title)
            for term in words { counts[term,default:0] += 1 }
            return words
        }
        vectors = terms.map { words in
            var weights = [String:Double]()
            var norm = 0.0
            for word in words {
                let idf = log(Double(sessions.count + 1)/Double((counts[word] ?? 0)+1)) + 1
                let weight = (word.hasPrefix("@") ? 1.9 : 1.0) * idf
                weights[word] = weight
                norm += weight * weight
            }
            return weights.mapValues { $0/sqrt(norm) }
        }
    }

    private static func features(_ title: String) -> Set<String> {
        var result = Set<String>()
        var previous: Character?
        var latin = ""
        func flush() {
            if latin.count >= 3 && !["the","for","and","with","from","this","http","https","www","com"].contains(latin) {
                result.insert("@"+latin)
            }
            latin = ""
        }
        for char in title.lowercased() {
            if char.isASCII && (char.isLetter || char.isNumber) {
                latin.append(char)
                previous = nil
            } else {
                flush()
                if char.isLetter && !char.isASCII {
                    if let previous {
                        let pair = String([previous,char])
                        if !["確認","する","して","した","です","ます","たい","から","しい","くだ","ださ","さい","につ","つい","いて"].contains(pair) {
                            result.insert(pair)
                        }
                    }
                    previous = char
                } else { previous = nil }
            }
        }
        flush()
        return result
    }

    func similarity(_ a: Int,_ b: Int) -> Double {
        let u = vectors[a], v = vectors[b]
        return u.reduce(0.0) { $0 + $1.value * (v[$1.key] ?? 0) }
    }

    func related(to id: String) -> [Session] {
        guard let i = sessions.firstIndex(where:{ $0.id == id }) else { return [] }
        return sessions.indices.filter { $0 != i }.map { ($0, similarity(i,$0)) }
            .filter { $0.1 >= 0.30 }
            .sorted { $0.1 > $1.1 }.prefix(3).map { sessions[$0.0] }
    }

    /// TextRank で直近の会話を代表する件名を選ぶ。関係が薄いときは新しい順を優先。
    func representative() -> Session? {
        let n = sessions.count
        guard n > 1 else { return sessions.first }
        var matrix = Array(repeating:[Double](repeating:0,count:n),count:n)
        for i in 0..<n {
            for j in 0..<i {
                let value = similarity(i,j)
                if value >= 0.22 {
                    matrix[i][j] = value
                    matrix[j][i] = value
                }
            }
        }
        let sums = matrix.map { $0.reduce(0,+) }
        var scores = Array(repeating:1.0,count:n)
        for _ in 0..<12 {
            var next = Array(repeating:0.15,count:n)
            for i in 0..<n where sums[i] > 0 {
                for j in 0..<n { next[j] += 0.85 * scores[i] * matrix[i][j] / sums[i] }
            }
            scores = next
        }
        guard let index = scores.indices.max(by:{ scores[$0] < scores[$1] }) else { return nil }
        return sessions[index]
    }
}
