import SwiftUI
import UIKit
import WebKit

// MARK: - Account model

struct Account: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var colorIndex: Int

    init(id: UUID = UUID(), name: String, colorIndex: Int) {
        self.id = id
        self.name = name
        self.colorIndex = colorIndex
    }
}

let accountColors: [Color] = [
    .blue, .green, .orange, .purple, .pink, .teal, .indigo, .red
]

// MARK: - WebView store
// One WKWebView per account, each with its own WKWebsiteDataStore
// (iOS 17+), so cookies / localStorage / login sessions never mix.

final class WebViewStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    private var webViews: [UUID: WKWebView] = [:]
    @Published var isLoading = false
    /// Called with the account id whenever one of its pages finishes loading.
    var onPageFinished: ((UUID) -> Void)?

    func webView(for account: Account) -> WKWebView {
        if let existing = webViews[account.id] {
            return existing
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.id)
        configuration.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        webViews[account.id] = webView
        if let url = URL(string: "https://muse.ai") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func discard(accountID: UUID) {
        webViews[accountID]?.stopLoading()
        webViews[accountID] = nil
        Task {
            try? await WKWebsiteDataStore.remove(forIdentifier: accountID)
        }
    }

    @objc private func handleRefresh(_ sender: UIRefreshControl) {
        // Refresh whichever web view owns this control.
        for webView in webViews.values where webView.scrollView.refreshControl === sender {
            webView.reload()
        }
        sender.endRefreshing()
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        if let entry = webViews.first(where: { $0.value === webView }) {
            onPageFinished?(entry.key)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme != "http", scheme != "https", scheme != "about" {
            // tel:, mailto: and other app links go to the system.
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // MARK: WKUIDelegate

    // target="_blank" links load in the same web view instead of vanishing.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Main view
// Layout follows the account-card pattern used by multi-account tools
// (e.g. 叠号): an account list with quota cards first, tap a card to
// enter that account's full-screen web session, slim top bar + capsule
// switcher inside. Native SwiftUI, follows system light/dark.

struct ContentView: View {
    @StateObject private var store = WebViewStore()
    @StateObject private var quotaStore = QuotaStore()
    @State private var sortByQuota = false
    @AppStorage("musemulti.hideAccountBar") private var hideAccountBar = false
    @AppStorage("musemulti.hideTopBar") private var hideTopBar = false
    @State private var showingQuotaDetail = false
    @State private var accounts: [Account] = []
    @State private var selectedID: UUID?
    @AppStorage("musemulti.inChat.v1") private var inChat = false
    @State private var showingRename = false
    @State private var renameText = ""
    @State private var renameTargetID: UUID?
    @State private var showingDeleteConfirm = false
    @State private var deleteTargetID: UUID?

    private let accountsKey = "musemulti.accounts.v1"
    private let selectedKey = "musemulti.selected.v1"
    private let sortKey = "musemulti.sortByQuota.v1"

    private var selectedAccount: Account? {
        accounts.first { $0.id == selectedID } ?? accounts.first
    }

    private var displayedAccounts: [Account] {
        guard sortByQuota else { return accounts }
        return accounts.sorted {
            (quotaStore.quota(for: $0.id)?.score ?? -1)
                > (quotaStore.quota(for: $1.id)?.score ?? -1)
        }
    }

    private func smartSwitch() {
        let ranked = accounts
            .compactMap { account -> (Account, Double)? in
                guard let quota = quotaStore.quota(for: account.id),
                      quota.score >= 0 else { return nil }
                return (account, quota.score)
            }
            .sorted { $0.1 > $1.1 }
        if let best = ranked.first {
            selectedID = best.0.id
            inChat = true
            saveAccounts()
        }
    }

    var body: some View {
        Group {
            if inChat, let account = selectedAccount {
                chatView(account: account)
            } else {
                accountList
            }
        }
        .onAppear {
            loadAccounts()
            quotaStore.webViewProvider = { [weak store] accountID in
                accounts.first(where: { $0.id == accountID })
                    .map { store?.webView(for: $0) } ?? nil
            }
            // Auto quota once, delayed + serial queue (immediate parallel
            // fetch on launch crashed).
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await quotaStore.refreshAll(accounts: accounts)
            }
        }
        .sheet(isPresented: $showingQuotaDetail) { quotaDetailSheet }
        .alert("重命名账号", isPresented: $showingRename) {
            TextField("名称", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") { renameTarget() }
        }
        .confirmationDialog(
            "删除这个账号？",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除账号和它的登录数据", role: .destructive) { deleteTarget() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删本机这个账号的登录状态，不影响 Muse 账号本身。")
        }
    }

    // MARK: Account list (home)

    private var accountList: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    smartSwitchBanner
                    ForEach(displayedAccounts) { account in
                        accountCard(account)
                    }
                    addCard
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Muse 账号")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await quotaStore.refreshAll(accounts: accounts) }
                    } label: {
                        if quotaStore.isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel("刷新额度")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle(isOn: $sortByQuota) {
                            Label("按额度排序", systemImage: "arrow.up.arrow.down")
                        }
                        .onChange(of: sortByQuota) { _, _ in saveAccounts() }
                        Button {
                            showingQuotaDetail = true
                        } label: {
                            Label("额度详情", systemImage: "chart.bar")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .refreshable {
                await quotaStore.refreshAll(accounts: accounts)
            }
        }
    }

    private var smartSwitchBanner: some View {
        Button {
            smartSwitch()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "bolt.fill")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("智能切号")
                        .font(.headline)
                    Text("进入额度最多的账号")
                        .font(.caption)
                        .opacity(0.85)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .opacity(0.8)
            }
            .foregroundStyle(.white)
            .padding(16)
            .background(
                LinearGradient(
                    colors: [.blue, .indigo],
                    startPoint: .leading, endPoint: .trailing)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func accountCard(_ account: Account) -> some View {
        let quota = quotaStore.quota(for: account.id)
        let color = accountColors[account.colorIndex % accountColors.count]
        return Button {
            selectedID = account.id
            inChat = true
            saveAccounts()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(color.opacity(0.16))
                        if quota?.notLoggedIn == false,
                           let path = Bundle.module.path(forResource: "muse-avatar", ofType: "png"),
                           let ui = UIImage(contentsOfFile: path) {
                            Image(uiImage: ui).resizable().scaledToFill()
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.fill")
                                .foregroundStyle(color)
                        }
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(quota?.planLabel ?? (quota?.notLoggedIn == true ? "未登录" : "Muse"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(quota?.capsuleText ?? "未查询")
                        .font(.headline)
                        .foregroundStyle(
                            quota?.isDepleted == true ? Color.red : Color.blue)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                if let remaining = quota?.remainingPercent, quota?.isUnlimited != true {
                    ProgressView(value: remaining, total: 100)
                        .tint(remaining < 15 ? .red : color)
                }
                HStack(spacing: 8) {
                    if let reset = quota?.resetLabel {
                        Text(reset)
                    } else if let resetsAt = quota?.resetsAt {
                        Text("\(resetsAt.formatted(.dateTime.month().day())) 重置")
                    } else if quota?.notLoggedIn == true {
                        Text("点按进入登录")
                    }
                    Spacer()
                    if let balance = quota?.topupBalance, balance > 0 {
                        Text("额外额度 \(Int(balance * 25 / 100_000_000))亿")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(Capsule())
                            .foregroundStyle(.blue)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                renameTargetID = account.id
                renameText = account.name
                showingRename = true
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button(role: .destructive) {
                deleteTargetID = account.id
                showingDeleteConfirm = true
            } label: {
                Label("删除账号", systemImage: "trash")
            }
        }
    }

    private var addCard: some View {
        Button {
            addAccount()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                Text("新增账号")
                    .font(.headline)
            }
            .foregroundStyle(.blue)
            .frame(maxWidth: .infinity)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: Chat (web session)

    private func chatView(account: Account) -> some View {
        VStack(spacing: 0) {
            if !hideTopBar {
                chatTopBar(account: account)
                Divider()
            }
            WebViewContainer(webView: store.webView(for: account))
                .id(account.id)
            if !hideAccountBar {
                Divider()
                accountBar
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if hideTopBar {
                Button {
                    hideTopBar = false
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
                .accessibilityLabel("显示顶部栏")
            }
        }
    }

    private func chatTopBar(account: Account) -> some View {
        HStack(spacing: 14) {
            Button {
                inChat = false
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                    Text("账号")
                }
            }
            HStack(spacing: 6) {
                Text(account.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let quota = quotaStore.quota(for: account.id) {
                    Text(quota.capsuleText)
                        .font(.caption2)
                        .foregroundStyle(quota.isDepleted ? Color.red : Color.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if store.isLoading {
                ProgressView().controlSize(.small)
            }
            Button {
                smartSwitch()
            } label: {
                Image(systemName: "bolt.fill")
            }
            .accessibilityLabel("智能切号")
            Button {
                store.webView(for: account).reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("刷新页面")
            Menu {
                Button {
                    showingQuotaDetail = true
                } label: {
                    Label("额度详情", systemImage: "chart.bar")
                }
                Button {
                    Task { await quotaStore.refreshAll(accounts: accounts) }
                } label: {
                    Label("刷新额度", systemImage: "gauge.with.needle")
                }
                Toggle(isOn: $hideTopBar) {
                    Label("隐藏顶部栏", systemImage: "arrow.up.to.line")
                }
                Toggle(isOn: $hideAccountBar) {
                    Label("隐藏底部切号栏", systemImage: "eye.slash")
                }
                Toggle(isOn: $sortByQuota) {
                    Label("按额度排序", systemImage: "arrow.up.arrow.down")
                }
                .onChange(of: sortByQuota) { _, _ in saveAccounts() }
                Divider()
                Button {
                    renameTargetID = account.id
                    renameText = account.name
                    showingRename = true
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button {
                    if let url = URL(string: "https://muse.ai") {
                        store.webView(for: account).load(URLRequest(url: url))
                    }
                } label: {
                    Label("回到 muse.ai 首页", systemImage: "house")
                }
                Divider()
                Button(role: .destructive) {
                    deleteTargetID = account.id
                    showingDeleteConfirm = true
                } label: {
                    Label("删除这个账号", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var accountBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(displayedAccounts) { account in
                    Button {
                        selectedID = account.id
                        saveAccounts()
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(accountColors[account.colorIndex % accountColors.count])
                                .frame(width: 8, height: 8)
                            Text(account.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            if let quota = quotaStore.quota(for: account.id) {
                                Text(quota.capsuleText)
                                    .font(.caption2)
                                    .foregroundStyle(
                                        quota.isDepleted ? Color.red : Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            account.id == selectedAccount?.id
                                ? Color.accentColor.opacity(0.18)
                                : Color.secondary.opacity(0.12)
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
    }

    // MARK: Quota detail

    private var quotaDetailSheet: some View {
        NavigationStack {
            List(displayedAccounts) { account in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(accountColors[account.colorIndex % accountColors.count])
                            .frame(width: 8, height: 8)
                        Text(account.name).font(.headline)
                        Spacer()
                        Text(quotaStore.quota(for: account.id)?.capsuleText ?? "未查询")
                            .foregroundStyle(.secondary)
                    }
                    if let quota = quotaStore.quota(for: account.id) {
                        if let remaining = quota.remainingPercent, !quota.isUnlimited {
                            ProgressView(value: remaining, total: 100)
                                .tint(remaining < 15 ? .red : .accentColor)
                        }
                        if let plan = quota.planLabel {
                            Text(plan).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let value = quota.valueLabel {
                            Text(value).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let reset = quota.resetLabel {
                            Text(reset).font(.subheadline).foregroundStyle(.secondary)
                        } else if let resetsAt = quota.resetsAt {
                            Text("重置于 \(resetsAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let balance = quota.topupBalance, let total = quota.topupTotal,
                           total > 0 {
                            Text("额外额度 \(Int(balance * 25 / 100_000_000))亿 / \(Int(total * 25 / 100_000_000))亿")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("额度")
            .toolbar {
                Button("刷新") {
                    Task { await quotaStore.refreshAll(accounts: accounts) }
                }
                Button("完成") { showingQuotaDetail = false }
            }
        }
    }

    // MARK: Account operations

    private func addAccount() {
        let account = Account(
            name: "账号 \(accounts.count + 1)",
            colorIndex: accounts.count
        )
        accounts.append(account)
        selectedID = account.id
        saveAccounts()
    }

    private func renameTarget() {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = accounts.firstIndex(where: { $0.id == renameTargetID })
        else { return }
        accounts[index].name = name
        saveAccounts()
    }

    private func deleteTarget() {
        guard let id = deleteTargetID,
              let account = accounts.first(where: { $0.id == id }) else { return }
        store.discard(accountID: account.id)
        accounts.removeAll { $0.id == account.id }
        if selectedID == account.id {
            selectedID = accounts.first?.id
            inChat = false
        }
        saveAccounts()
    }

    // MARK: Persistence

    private func loadAccounts() {
        guard accounts.isEmpty else { return }
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: accountsKey),
           let decoded = try? JSONDecoder().decode([Account].self, from: data),
           !decoded.isEmpty {
            accounts = decoded
        } else {
            accounts = (1...4).map { Account(name: "账号 \($0)", colorIndex: $0 - 1) }
        }
        sortByQuota = defaults.bool(forKey: sortKey)
        if let saved = defaults.string(forKey: selectedKey),
           let uuid = UUID(uuidString: saved),
           accounts.contains(where: { $0.id == uuid }) {
            selectedID = uuid
        } else {
            selectedID = accounts.first?.id
        }
        saveAccounts()
    }

    private func saveAccounts() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: accountsKey)
        }
        defaults.set(selectedID?.uuidString, forKey: selectedKey)
        defaults.set(sortByQuota, forKey: sortKey)
    }
}
