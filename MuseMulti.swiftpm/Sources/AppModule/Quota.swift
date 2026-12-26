import Foundation
import WebKit

// MARK: - Quota model (feature 2: remaining quota + reset time)

struct QuotaInfo: Equatable, Codable {
    /// 0...100, nil when unknown / unlimited.
    var remainingPercent: Double?
    var planLabel: String?
    var valueLabel: String?
    var resetsAt: Date?
    var resetLabel: String?
    var topupBalance: Double?
    var topupTotal: Double?
    var isUnlimited = false
    var isDepleted = false
    /// Set when the account has no login cookie in its data store.
    var notLoggedIn = false
    /// Short human-readable failure reason, nil on success.
    var error: String?
    var fetchedAt: Date?
    var avatarURL: String?

    /// Score used by smart switch / sorting (feature 3). Higher is better.
    var score: Double {
        if notLoggedIn || error != nil { return -1 }
        if isUnlimited { return 1_000 }
        if isDepleted { return 0 }
        var value = remainingPercent ?? 0
        // Extra (topup) quota breaks ties between equal plan percentages.
        if let balance = topupBalance, balance > 0 {
            value += min(balance, 999) / 1_000
        }
        return value
    }

    var capsuleText: String {
        if notLoggedIn { return "未登录" }
        if let error { return error }
        if isUnlimited { return "无限" }
        if isDepleted { return "已用尽" }
        if let remainingPercent {
            return "剩 \(Int(remainingPercent.rounded()))%"
        }
        return valueLabel ?? "额度未知"
    }
}

// MARK: - Quota fetching
//
// Muse has no public quota API. Like other multi-account tools, this
// calls the same Next.js server action the muse.ai web page itself
// uses (fetchSubscriptionAction) with the account's own login cookie,
// and reads usage.percentUsed / usage.resetsAt / topupBalance from the
// RSC response. The action id changes when muse.ai redeploys, so on
// failure we rediscover it from the page's JS bundles, the same way
// the open-source 叠号 (ldjx7/multi-agent-account-manager, Apache-2.0)
// does; the request shape below follows that project's protocol notes.

@MainActor
final class QuotaStore: ObservableObject {
    @Published private(set) var quotas: [UUID: QuotaInfo] = [:] {
        didSet { saveCache() }
    }
    private let cacheKey = "musemulti.quota.cache.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([UUID: QuotaInfo].self, from: data) {
            quotas = cached
        }
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(quotas) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }
    /// Set by the view: gives the account's live web view, so the quota
    /// request can run inside the page (same origin, real browser TLS).
    var webViewProvider: ((UUID) -> WKWebView?)?
    private var lastWebDiag = "未试"
    @Published private(set) var isRefreshing = false
    /// Tail of the serial fetch queue: every quota fetch, however it was
    /// triggered, runs one at a time. Page-load callbacks used to bypass
    /// refreshAll's sequencing and run JS in several web views at once,
    /// which is when the home screen crashed on refresh.
    private var fetchTail: Task<QuotaInfo, Never>?
    /// Accounts with a fetch already queued or running, so duplicate
    /// triggers (page finished + manual refresh) coalesce into one.
    private var inFlight: Set<UUID> = []

    private let actionIDKey = "musemulti.quota.actionID.v1"
    /// Fallback id seen in muse.ai bundles; rediscovery replaces it.
    private let defaultActionID = "40e0249eeae158685b6a8d0c3b203f53dd4f2c7d63"

    private var actionID: String {
        get { UserDefaults.standard.string(forKey: actionIDKey) ?? defaultActionID }
        set { UserDefaults.standard.set(newValue, forKey: actionIDKey) }
    }

    func quota(for accountID: UUID) -> QuotaInfo? {
        quotas[accountID]
    }

    /// Refresh every account, one at a time (gentle on rate limits).
    func refreshAll(accounts: [Account]) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        // Sequential: parallel JS in several web views crashes on refresh.
        for account in accounts where !inFlight.contains(account.id) {
            inFlight.insert(account.id)
            quotas[account.id] = await enqueueFetch(accountID: account.id)
            inFlight.remove(account.id)
        }
    }

    /// Queue one fetch behind every fetch already queued or running.
    private func enqueueFetch(accountID: UUID) async -> QuotaInfo {
        let previous = fetchTail
        let task = Task { @MainActor in
            _ = await previous?.value
            return await self.fetchQuota(accountID: accountID)
        }
        fetchTail = task
        return await task.value
    }

    /// Refresh one account, throttled: page-load callbacks call this often,
    /// but the quota endpoint should not be hit more than every 10 minutes
    /// unless we have no usable value yet (e.g. right after login).
    func refresh(account: Account) async {
        if let existing = quotas[account.id],
           !existing.notLoggedIn, existing.error == nil,
           let fetchedAt = existing.fetchedAt,
           Date().timeIntervalSince(fetchedAt) < 600 {
            return
        }
        guard !inFlight.contains(account.id) else { return }
        inFlight.insert(account.id)
        quotas[account.id] = await enqueueFetch(accountID: account.id)
        inFlight.remove(account.id)
    }

    // MARK: One account

    private func fetchQuota(accountID: UUID) async -> QuotaInfo {
        // Create/load the account web view first: its cookie store is
        // empty until the web view exists and the page has loaded.
        _ = webViewProvider?(accountID)
        // On cold launch the cookie store may not be readable yet; retry.
        var cookies = await Self.cookies(accountID: accountID)
        for _ in 0..<10 where !cookies.contains(where: { $0.name == "hatch_sess" }) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            cookies = await Self.cookies(accountID: accountID)
        }
        let museCookies = cookies.filter {
            $0.domain.contains("muse.ai") || $0.domain.contains("meta.com")
        }
        guard museCookies.contains(where: { $0.name == "hatch_sess" }) else {
            return QuotaInfo(notLoggedIn: true, fetchedAt: Date())
        }
        let cookieHeader = museCookies
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")

        if let info = await fetchViaWebView(accountID: accountID) { return info }
        let first = await postSubscription(cookieHeader: cookieHeader, actionID: actionID)
        if let info = first.info { return info }
        // Action id may have rotated with a muse.ai deploy: rediscover.
        guard let fresh = await discoverActionID(cookieHeader: cookieHeader) else {
            return QuotaInfo(error: "失败·\(first.diag)·网页:\(lastWebDiag)", fetchedAt: Date())
        }
        if fresh == actionID {
            return QuotaInfo(error: "失败·\(first.diag)+ID未变", fetchedAt: Date())
        }
        actionID = fresh
        let second = await postSubscription(cookieHeader: cookieHeader, actionID: fresh)
        if let info = second.info { return info }
        return QuotaInfo(error: "失败·\(second.diag)", fetchedAt: Date())
    }

    /// Run discovery + subscription POST inside the account's web page.
    private func fetchViaWebView(accountID: UUID) async -> QuotaInfo? {
        guard let webView = webViewProvider?(accountID) else {
            lastWebDiag = "无网页"; return nil
        }
        // Wait for the page to finish loading before running JS in it.
        for _ in 0..<40 where webView.isLoading
            || webView.url?.host?.contains("muse.ai") != true {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if webView.url?.host?.contains("muse.ai") != true {
            // Page wandered to auth.meta.com etc: go back home and wait.
            webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
            for _ in 0..<40 where webView.isLoading
                || webView.url?.host?.contains("muse.ai") != true {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        guard webView.url?.host?.contains("muse.ai") == true else {
            lastWebDiag = "网址\(webView.url?.host ?? "空")"; return nil
        }
        let script = "const cachedActionID = '\(actionID)';\n" + """
        try {
        const paths = [...document.querySelectorAll('script[src]')]
          .map(s => new URL(s.src).pathname)
          .filter(p => p.includes('/_next/static/') && p.endsWith('.js'));
        const uniq = [...new Set(paths)];
        let actionId = cachedActionID;
        const re = /createServerReference[)]?[(]"([0-9a-f]{32,64})"[^)]*"fetchSubscriptionAction"[)]/;
        for (const el of document.querySelectorAll('script:not([src])')) {
          const m = (el.textContent || '').match(re);
          if (m) { actionId = m[1]; break; }
        }
        for (let i = 0; i < uniq.length && !actionId; i += 20) {
          const texts = await Promise.all(uniq.slice(i, i + 20).map(async path => {
            try { return await (await fetch(path)).text(); } catch (e) { return ''; }
          }));
          for (const txt of texts) {
            const m = txt.match(re);
            if (m) { actionId = m[1]; break; }
          }
        }
        if (!actionId) return 'NOID:' + paths.length;
        const resp = await fetch('/', {
          method: 'POST',
          headers: {
            'Accept': 'text/x-component',
            'Content-Type': 'text/plain;charset=UTF-8',
            'Next-Action': actionId
          },
          body: '[{"includeAgreement":true}]'
        });
        const imgs = [...document.querySelectorAll('img')].map(i => i.currentSrc || i.src).filter(Boolean);
        const all = imgs.filter(u => u.startsWith('http'));
        const avatar = all.find(u => u.includes('avatar')) || all[0] || '';
        return 'AVATAR:' + encodeURIComponent(avatar) + ' ID:' + actionId + ' STATUS:' + resp.status + ' ' + (await resp.text());
        } catch (e) { return 'JSERR:' + (e && e.message ? e.message : String(e)); }
        """
        let result: Any?
        do {
            result = try await webView.callAsyncJavaScript(
                script, arguments: [:], in: nil, contentWorld: .page)
        } catch {
            lastWebDiag = "JS错\((error as NSError).code)"; return nil
        }
        guard let text = result as? String else {
            lastWebDiag = "JS无返回"; return nil
        }
        lastWebDiag = String(text.prefix(40)).replacingOccurrences(of: "\n", with: " ")
        var avatar: String?
        for token in text.split(separator: " ").prefix(3) {
            if token.hasPrefix("AVATAR:") {
                avatar = String(token.dropFirst(7)).removingPercentEncoding
            }
            if token.hasPrefix("ID:") { actionID = String(token.dropFirst(3)) }
        }
        var info = Self.parseSubscription(body: text)
        if info != nil, let avatar, avatar.hasPrefix("http") {
            info?.avatarURL = avatar
        }
        return info
    }

    nonisolated private static func cookies(accountID: UUID) async -> [HTTPCookie] {
        let store = WKWebsiteDataStore(forIdentifier: accountID).httpCookieStore
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    nonisolated private func makeRequest(url: URL, cookieHeader: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("https://muse.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://muse.ai/", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(
            "\"Chromium\";v=\"136\", \"Google Chrome\";v=\"136\", \"Not.A/Brand\";v=\"99\"",
            forHTTPHeaderField: "sec-ch-ua")
        request.setValue("?0", forHTTPHeaderField: "sec-ch-ua-mobile")
        request.setValue("\"macOS\"", forHTTPHeaderField: "sec-ch-ua-platform")
        request.setValue("same-origin", forHTTPHeaderField: "sec-fetch-site")
        request.setValue("cors", forHTTPHeaderField: "sec-fetch-mode")
        request.setValue("empty", forHTTPHeaderField: "sec-fetch-dest")
        return request
    }

    nonisolated private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    private func postSubscription(cookieHeader: String, actionID: String) async
        -> (info: QuotaInfo?, diag: String) {
        guard let url = URL(string: "https://muse.ai/") else { return (nil, "URL") }
        var request = makeRequest(url: url, cookieHeader: cookieHeader)
        request.httpMethod = "POST"
        request.setValue("text/x-component", forHTTPHeaderField: "Accept")
        request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(actionID, forHTTPHeaderField: "Next-Action")
        request.httpBody = Data("[{\"includeAgreement\":true}]".utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session().data(for: request)
        } catch {
            return (nil, "网络\((error as NSError).code)")
        }
        guard let http = response as? HTTPURLResponse else { return (nil, "无响应") }
        guard (200..<300).contains(http.statusCode) else {
            return (nil, "HTTP\(http.statusCode)")
        }
        guard let body = String(data: data, encoding: .utf8) else {
            return (nil, "非文本\(data.count)B")
        }
        if let info = Self.parseSubscription(body: body) { return (info, "OK") }
        let hasSub = body.contains("subscription") ? "有sub" : "无sub"
        return (nil, "解析\(body.count)字·\(hasSub)")
    }

    /// Find the current fetchSubscriptionAction id in muse.ai JS bundles.
    private func discoverActionID(cookieHeader: String) async -> String? {
        guard let home = URL(string: "https://muse.ai/"),
              let (data, _) = try? await session().data(
                  for: makeRequest(url: home, cookieHeader: cookieHeader)),
              let html = String(data: data, encoding: .utf8)
        else { return nil }

        var scriptPaths: [String] = []
        var rest = Substring(html)
        while let range = rest.range(of: "/_next/static/") {
            let tail = rest[range.lowerBound...]
            let end = tail.firstIndex(where: { $0 == "\"" || $0 == "'" }) ?? tail.endIndex
            let path = String(tail[..<end])
            if path.hasSuffix(".js"), !scriptPaths.contains(path) {
                scriptPaths.append(path)
                if scriptPaths.count >= 40 { break }
            }
            rest = tail[end...]
        }

        return await withTaskGroup(of: String?.self) { group in
            for path in scriptPaths {
                group.addTask {
                    guard let url = URL(string: "https://muse.ai" + path),
                          let (jsData, _) = try? await self.session().data(
                              for: self.makeRequest(url: url, cookieHeader: cookieHeader)),
                          let js = String(data: jsData, encoding: .utf8)
                    else { return nil }
                    return Self.extractActionID(fromScript: js)
                }
            }
            for await id in group {
                if let id { group.cancelAll(); return id }
            }
            return nil
        }
    }

    nonisolated static func extractActionID(fromScript js: String) -> String? {
        // Whole-file regex first: createServerReference)("hex",...,"fetchSubscriptionAction")
        let pattern = "createServerReference\\\\)?\\(\"([0-9a-f]{32,64})\"[^)]*\"fetchSubscriptionAction\""
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(
               in: js, range: NSRange(js.startIndex..., in: js)),
           let range = Range(match.range(at: 1), in: js) {
            return String(js[range])
        }
        guard let pos = js.range(of: "fetchSubscriptionAction") else { return nil }
        let windowStart = js.index(pos.lowerBound, offsetBy: -600, limitedBy: js.startIndex)
            ?? js.startIndex
        var slice = String(js[windowStart..<pos.lowerBound])
        if let ref = slice.range(of: "createServerReference", options: .backwards) {
            slice = String(slice[ref.lowerBound...])
        }
        for part in slice.split(separator: "\"").reversed() {
            if (32...64).contains(part.count),
               part.allSatisfy({ $0.isHexDigit }) {
                return String(part)
            }
        }
        return nil
    }

    // MARK: RSC parsing

    nonisolated static func parseSubscription(body: String) -> QuotaInfo? {
        for line in body.split(separator: "\n") {
            guard let start = line.firstIndex(where: { $0 == "{" || $0 == "[" }),
                  let data = String(line[start...]).data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data),
                  let info = findSubscription(in: value, depth: 0)
            else { continue }
            return info
        }
        return nil
    }

    nonisolated private static func findSubscription(in value: Any, depth: Int) -> QuotaInfo? {
        guard depth <= 4 else { return nil }
        if let info = mapSubscription(value) { return info }
        if let dict = value as? [String: Any] {
            for child in dict.values {
                if let info = findSubscription(in: child, depth: depth + 1) { return info }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let info = findSubscription(in: child, depth: depth + 1) { return info }
            }
        }
        return nil
    }

    nonisolated private static func mapSubscription(_ value: Any) -> QuotaInfo? {
        guard let dict = value as? [String: Any] else { return nil }
        let sub: [String: Any]
        if let nested = dict["subscription"] as? [String: Any],
           nested["usage"] is [String: Any] {
            sub = nested
        } else {
            sub = dict
        }
        guard let usage = sub["usage"] as? [String: Any] else { return nil }
        let usageKeys = ["state", "percentUsed", "percent_used", "quotaStatus", "quota_status"]
        guard usageKeys.contains(where: { usage[$0] != nil }) else { return nil }

        func string(_ dict: [String: Any], _ keys: [String]) -> String? {
            for key in keys {
                if let text = dict[key] as? String,
                   !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    return text
                }
            }
            return nil
        }
        func number(_ dict: [String: Any], _ keys: [String]) -> Double? {
            for key in keys {
                if let num = dict[key] as? NSNumber { return num.doubleValue }
            }
            return nil
        }

        let state = string(usage, ["state"]) ?? ""
        let quotaStatus = string(usage, ["quotaStatus", "quota_status"]) ?? ""
        var info = QuotaInfo(fetchedAt: Date())
        info.isUnlimited = state == "UNLIMITED"
        info.isDepleted = quotaStatus == "DEPLETED"

        if !info.isUnlimited, let used = number(usage, ["percentUsed", "percent_used"]) {
            info.remainingPercent = min(100, max(0, 100 - used))
        } else if info.isDepleted {
            info.remainingPercent = 0
        }

        let tierName = (sub["tier"] as? [String: Any]).flatMap { string($0, ["name"]) }
        info.planLabel = string(sub, ["usageRowLabel", "usage_row_label"]) ?? tierName
        info.valueLabel = string(sub, ["usageRowValueLabel", "usage_row_value_label"])
        info.resetLabel = string(
            sub, ["statusSubtitle", "status_subtitle", "usageRowFooter", "usage_row_footer"])
        if let raw = number(usage, ["resetsAt", "resets_at"]), raw > 1_000_000_000 {
            let seconds = raw > 100_000_000_000 ? raw / 1_000 : raw
            info.resetsAt = Date(timeIntervalSince1970: seconds)
        }
        info.topupBalance = number(sub, ["topupBalance", "topup_balance"])
        info.topupTotal = number(sub, ["topupTotal", "topup_total"])
        return info
    }
}
