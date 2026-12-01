import Foundation

/// Update check against the latest GitHub release. Parsing and comparison are pure (dmtest --selftest).
enum UpdateChecker {
    static let apiURL = URL(string: "https://api.github.com/repos/sapardo10/DroidMount/releases/latest")!
    static let repoURL = URL(string: "https://github.com/sapardo10/DroidMount")!
    static let helpURL = URL(string: "https://github.com/sapardo10/DroidMount#readme")!
    static let failureText = "Couldn't check for updates. Check your internet connection."

    enum Result: Equatable {
        case upToDate
        case newer(version: String, page: URL)
        case failed
    }

    /// "v1.2.3-beta" -> [1, 2, 3]. Missing parts count as 0. Nil when no digits lead.
    static func parse(_ s: String) -> [Int]? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("v") { t.removeFirst() }
        let core = t.prefix { $0.isNumber || $0 == "." }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, !parts.contains(where: { $0 == nil }) else { return nil }
        return parts.map { $0! }
    }

    /// True when `latest` is a higher version than `current`. Unparseable input is never newer.
    static func isNewer(_ latest: String, than current: String) -> Bool {
        guard let a = parse(latest), let b = parse(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Reads the release JSON. Nil when it has no usable tag.
    static func evaluate(json: Data, current: String) -> Result {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let tag = obj["tag_name"] as? String, parse(tag) != nil else { return .failed }
        guard isNewer(tag, than: current) else { return .upToDate }
        let page = (obj["html_url"] as? String).flatMap(URL.init(string:)) ?? repoURL.appendingPathComponent("releases/latest")
        return .newer(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, page: page)
    }

    /// Network fetch off the main thread; `done` runs on the main thread.
    static func check(current: String, done: @escaping (Result) -> Void) {
        var req = URLRequest(url: apiURL, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            var result = Result.failed
            if err == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200, let data {
                result = evaluate(json: data, current: current)
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }
}
