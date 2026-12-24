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

struct ContentView: View {
    @StateObject private var store = WebViewStore()
    @StateObject private var quotaStore = QuotaStore()
    @State private var sortByQuota = false
    @State private var showingQuotaDetail = false
    @State private var accounts: [Account] = []
    @State private var selectedID: UUID?
    @State private var showingRename = false
    @State private var renameText = ""
    @State private var showingDeleteConfirm = false

    private let accountsKey = "musemulti.accounts.v1"
    private let selectedKey = "musemulti.selected.v1"
    private let sortKey = "musemulti.sortByQuota.v1"

    private var selectedAccount: Account? {
        accounts.first { $0.id == selectedID } ?? accounts.first
    }

    /// Feature 3 (sorting): optionally order the switcher bar by quota.
    private var displayedAccounts: [Account] {
        guard sortByQuota else { return accounts }
        return accounts.sorted {
            (quotaStore.quota(for: $0.id)?.score ?? -1)
                > (quotaStore.quota(for: $1.id)?.score ?? -1)
        }
    }

    /// Feature 3 (smart switch): jump to the account with most quota left.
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
            saveAccounts()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let account = selectedAccount {
                WebViewContainer(webView: store.webView(for: account))
                    .id(account.id)
            } else {
                Spacer()
                Text("暂无账号")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Divider()
            accountBar
        }
        .onAppear {
            loadAccounts()
            store.onPageFinished = { accountID in
                // A finished page load may mean a fresh login; recheck quota.
                if let account = accounts.first(where: { $0.id == accountID }) {
                    Task { await quotaStore.refresh(account: account) }
                }
            }
            Task { await quotaStore.refreshAll(accounts: accounts) }
        }
        .sheet(isPresented: $showingQuotaDetail) {
            quotaDetailSheet
        }
        .alert("重命名账号", isPresented: $showingRename) {
            TextField("名称", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") { renameSelected() }
        }
        .confirmationDialog(
            "删除这个账号？",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除账号和它的登录数据", role: .destructive) { deleteSelected() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删本机这个账号的登录状态，不影响 Muse 账号本身。")
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 16) {
            if let account = selectedAccount {
                Circle()
                    .fill(accountColors[account.colorIndex % accountColors.count])
                    .frame(width: 10, height: 10)
                Text(account.name)
                    .font(.headline)
                    .lineLimit(1)
            }
            Spacer()
            if store.isLoading {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                smartSwitch()
            } label: {
                Image(systemName: "bolt.fill")
            }
            .accessibilityLabel("智能切号")
            Button {
                Task { await quotaStore.refreshAll(accounts: accounts) }
            } label: {
                if quotaStore.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "gauge.with.needle")
                }
            }
            .accessibilityLabel("刷新额度")
            Button {
                selectedAccount.map { store.webView(for: $0).goBack() }
            } label: {
                Image(systemName: "chevron.left")
            }
            Button {
                selectedAccount.map { store.webView(for: $0).goForward() }
            } label: {
                Image(systemName: "chevron.right")
            }
            Button {
                selectedAccount.map { store.webView(for: $0).reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            Menu {
                Button {
                    showingQuotaDetail = true
                } label: {
                    Label("额度详情", systemImage: "chart.bar")
                }
                Toggle(isOn: $sortByQuota) {
                    Label("按额度排序", systemImage: "arrow.up.arrow.down")
                }
                .onChange(of: sortByQuota) { _, _ in saveAccounts() }
                Divider()
                Button {
                    renameText = selectedAccount?.name ?? ""
                    showingRename = true
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button {
                    if let account = selectedAccount,
                       let url = URL(string: "https://muse.ai") {
                        store.webView(for: account).load(URLRequest(url: url))
                    }
                } label: {
                    Label("回到 muse.ai 首页", systemImage: "house")
                }
                Divider()
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Label("删除这个账号", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: Account switcher bar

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
                                .font(.subheadline)
                                .lineLimit(1)
                            if let quota = quotaStore.quota(for: account.id) {
                                Text(quota.capsuleText)
                                    .font(.caption2)
                                    .foregroundStyle(
                                        quota.isDepleted ? Color.red : Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            account.id == selectedAccount?.id
                                ? Color.accentColor.opacity(0.18)
                                : Color.secondary.opacity(0.12)
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    addAccount()
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    // MARK: Quota detail (feature 2)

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
                            Text("额外额度 \(Int(balance)) / \(Int(total))")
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

    private func renameSelected() {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = accounts.firstIndex(where: { $0.id == selectedAccount?.id })
        else { return }
        accounts[index].name = name
        saveAccounts()
    }

    private func deleteSelected() {
        guard let account = selectedAccount else { return }
        store.discard(accountID: account.id)
        accounts.removeAll { $0.id == account.id }
        selectedID = accounts.first?.id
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
