import CryptoKit
import Foundation
import SwiftUI
import WebKit

// MARK: - Protocol probe (phase 2 step 1)
// Minimal Muse protocol path per PROTOCOL_NOTES.md (derived from the
// open-source 叠号 project, Apache-2.0): cookie -> wake/lease/token/
// notary -> Noise XX -> subscribe -> send one text, collect deltas.
// Diagnostic only; group chat builds on this once verified on device.

enum ProbeError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let text): return text }
    }
}

private func probeFail(_ text: String) -> ProbeError { .message(text) }

// MARK: Credentials

struct GatewayCreds {
    var vmID: String
    var gatewayURL: String
    var authToken: String
    var notaryToken: String?
}

enum CredentialChain {
    static func cookieHeader(accountID: UUID) async throws -> String {
        let store = WKWebsiteDataStore(forIdentifier: accountID).httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        let muse = cookies.filter {
            $0.domain.contains("muse.ai") || $0.domain.contains("meta.com")
        }
        guard muse.contains(where: { $0.name == "hatch_sess" }) else {
            throw probeFail("该账号未登录（无 hatch_sess Cookie），先点进账号登录")
        }
        return muse.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private static func request(
        path: String, cookie: String, body: [String: Any]?, timeout: TimeInterval
    ) -> URLRequest {
        var req = URLRequest(url: URL(string: "https://muse.ai" + path)!)
        req.timeoutInterval = timeout
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("https://muse.ai", forHTTPHeaderField: "Origin")
        req.setValue("https://muse.ai/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(
            "\"Chromium\";v=\"136\", \"Google Chrome\";v=\"136\", \"Not.A/Brand\";v=\"99\"",
            forHTTPHeaderField: "sec-ch-ua")
        req.setValue("?0", forHTTPHeaderField: "sec-ch-ua-mobile")
        req.setValue("\"macOS\"", forHTTPHeaderField: "sec-ch-ua-platform")
        req.setValue("same-origin", forHTTPHeaderField: "sec-fetch-site")
        req.setValue("cors", forHTTPHeaderField: "sec-fetch-mode")
        req.setValue("empty", forHTTPHeaderField: "sec-fetch-dest")
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private static func post(
        path: String, cookie: String, body: [String: Any], timeout: TimeInterval = 15
    ) async throws -> (status: Int, json: [String: Any], raw: String) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: attempt == 1 ? 350_000_000 : 950_000_000)
            }
            do {
                let (data, response) = try await session.data(
                    for: request(path: path, cookie: cookie, body: body, timeout: timeout))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if [429, 502, 503, 504].contains(status), attempt < 2 { continue }
                let raw = String(data: data, encoding: .utf8) ?? ""
                let json = (try? JSONSerialization.jsonObject(with: data))
                    as? [String: Any] ?? [:]
                return (status, json, raw)
            } catch {
                lastError = error
            }
        }
        throw probeFail("\(path) 网络失败：\(lastError?.localizedDescription ?? "未知")")
    }

    static func fetchCreds(cookie: String, log: @escaping (String) -> Void) async throws
        -> GatewayCreds
    {
        // Lease loop (wake is best-effort at rounds 0/3/6/9/12).
        var gatewayURL = ""
        var vmID = ""
        var vmName = ""
        let fatal: Set<String> = [
            "error", "failed", "disconnected", "suspended", "banned", "denied", "disabled",
        ]
        for round in 0..<14 {
            if round % 3 == 0 {
                _ = try? await post(
                    path: "/api/hatch/vm/wake", cookie: cookie,
                    body: ["retry_count": round], timeout: 4)
                log("wake 第 \(round) 轮已发")
            }
            var leased = false
            for vmType in ["standard", "hatch_vm"] {
                let result = try await post(
                    path: "/api/hatch/lease-vm", cookie: cookie,
                    body: ["vmType": vmType])
                if result.status == 401 || result.status == 403 {
                    throw probeFail("lease-vm HTTP \(result.status)：登录过期或风控")
                }
                let status = (result.json["status"] as? String ?? "").lowercased()
                log("lease-vm(\(vmType)) HTTP \(result.status) status=\(status.isEmpty ? "空" : status)")
                if fatal.contains(status) {
                    throw probeFail("lease-vm 状态 \(status)，终止")
                }
                if status == "assigned" {
                    gatewayURL = result.json["gatewayUrl"] as? String ?? ""
                    let name = result.json["vmName"] as? String ?? ""
                    let id = result.json["vmId"] as? String ?? ""
                    vmID = id.isEmpty ? name : id
                    vmName = name.isEmpty ? vmID : name
                    leased = !gatewayURL.isEmpty && !vmID.isEmpty
                    if leased { break }
                }
            }
            if leased { break }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
        }
        guard !gatewayURL.isEmpty, !vmID.isEmpty else {
            throw probeFail("lease-vm 14 轮未分配到 VM，稍后重试或用网页窗口")
        }
        log("已租 VM：\(vmName)")

        let tokenResult = try await post(
            path: "/api/hatch/token", cookie: cookie,
            body: ["vmAddress": gatewayURL, "vmName": vmName], timeout: 30)
        if tokenResult.status == 401 {
            throw probeFail("token HTTP 401：登录过期")
        }
        if tokenResult.status == 403 {
            let waf = tokenResult.raw.hasPrefix("<")
                || tokenResult.raw.lowercased().contains("cloudflare")
                || tokenResult.raw.lowercased().contains("captcha")
            throw probeFail(waf ? "token 被风控拦截，回退网页窗口" : "token HTTP 403：登录过期")
        }
        guard (200..<300).contains(tokenResult.status),
              let token = tokenResult.json["token"] as? String, !token.isEmpty
        else {
            throw probeFail("token HTTP \(tokenResult.status) 无 token 字段")
        }
        var notary = tokenResult.json["notary_token"] as? String
        if notary == nil || notary?.isEmpty == true {
            if let extra = try? await post(
                path: "/api/hatch/noise-notary-token", cookie: cookie,
                body: ["vmName": vmName]) {
                notary = (extra.json["notaryToken"] as? String)
                    ?? (extra.json["notary_token"] as? String)
            }
        }
        if let notary, notary.hasPrefix("delegation.") {
            throw probeFail("机密 VM（notary delegation），协议无解，回退网页窗口")
        }
        log("凭据齐：token 有，notary \(notary == nil ? "无" : "有")")
        return GatewayCreds(
            vmID: vmID, gatewayURL: gatewayURL, authToken: token, notaryToken: notary)
    }

    static func webSocketURL(creds: GatewayCreds) -> URL {
        var base = creds.gatewayURL
        if base.hasPrefix("https://") { base = "wss://" + base.dropFirst(8) }
        if base.hasPrefix("http://") { base = "ws://" + base.dropFirst(7) }
        if !base.contains("://") { base = "wss://" + base }
        var components = URLComponents(string: base)
        let host = components?.host ?? ""
        let allowed = host == "hatch.metaaivm.com"
            || host.hasSuffix(".metaaivm.com") || host.hasSuffix(".muse.ai")
            || host.hasSuffix(".meta.ai")
        if !allowed {
            components = URLComponents(string: "wss://hatch.metaaivm.com/v1/noise")
        }
        if components?.path.hasSuffix("/v1/noise") != true {
            components?.path = "/v1/noise"
        }
        var items = [
            URLQueryItem(name: "vm_id", value: creds.vmID),
            URLQueryItem(name: "auth_token", value: creds.authToken),
        ]
        if let notary = creds.notaryToken, !notary.isEmpty {
            items.append(URLQueryItem(name: "notary_token", value: notary))
        }
        items.append(URLQueryItem(name: "app_id", value: "hatch-web"))
        items.append(URLQueryItem(name: "request_id", value: UUID().uuidString))
        components?.queryItems = items
        return components?.url ?? URL(string: "wss://hatch.metaaivm.com/v1/noise")!
    }
}

// MARK: Noise XX (initiator, CryptoKit)

final class NoiseXX {
    private var h: Data
    private var ck: Data
    private var k: Data?
    private var n: UInt64 = 0
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private let localStatic = Curve25519.KeyAgreement.PrivateKey()
    private var remoteEphemeral: Data?
    private(set) var sendKey: Data?
    private(set) var recvKey: Data?
    private var sendNonce: UInt64 = 0
    private var recvNonce: UInt64 = 0

    init() {
        let name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        var padded = name
        while padded.count < 32 { padded.append(0) }
        h = padded
        ck = padded
        mixHash(Data()) // empty prologue
    }

    private func sha256(_ parts: [Data]) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    private func mixHash(_ data: Data) { h = sha256([h, data]) }

    private func hmac(key: Data, data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(
            for: data, using: SymmetricKey(data: key))
        return Data(code)
    }

    private func hkdf(salt: Data, ikm: Data) -> (Data, Data) {
        let temp = hmac(key: salt, data: ikm)
        let out1 = hmac(key: temp, data: Data([1]))
        let out2 = hmac(key: temp, data: out1 + Data([2]))
        return (out1, out2)
    }

    private func mixKey(_ ikm: Data) {
        let (newCK, newK) = hkdf(salt: ck, ikm: ikm)
        ck = newCK
        k = newK
        n = 0
    }

    private func nonceData(_ value: UInt64) -> Data {
        var data = Data(count: 4)
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        return data
    }

    private func encryptAndHash(_ plaintext: Data) throws -> Data {
        guard let k else {
            mixHash(plaintext)
            return plaintext
        }
        let sealed = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: k),
            nonce: AES.GCM.Nonce(data: nonceData(n)),
            authenticating: h)
        n += 1
        let ciphertext = sealed.ciphertext + sealed.tag
        mixHash(ciphertext)
        return ciphertext
    }

    private func decryptAndHash(_ ciphertext: Data) throws -> Data {
        guard let k else {
            mixHash(ciphertext)
            return ciphertext
        }
        guard ciphertext.count >= 16 else { throw probeFail("Noise 密文太短") }
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonceData(n)),
            ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        let plaintext = try AES.GCM.open(
            box, using: SymmetricKey(data: k), authenticating: h)
        n += 1
        mixHash(ciphertext)
        return plaintext
    }

    private func dh(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey, _ publicData: Data
    ) throws -> Data {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: publicData)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return secret.withUnsafeBytes { Data($0) }
    }

    func message1() throws -> Data {
        let e = ephemeral.publicKey.rawRepresentation
        mixHash(e)
        return e + (try encryptAndHash(Data()))
    }

    /// Returns msg2 payload (for confidential-VM detection).
    func readMessage2(_ message: Data) throws -> Data {
        guard message.count >= 96 else {
            throw probeFail("Noise Msg2 长度 \(message.count)，期望 ≥96")
        }
        let re = message.prefix(32)
        remoteEphemeral = Data(re)
        mixHash(Data(re))
        mixKey(try dh(ephemeral, Data(re))) // ee
        let remoteStatic = try decryptAndHash(Data(message[32..<80]))
        mixKey(try dh(ephemeral, remoteStatic)) // es
        return try decryptAndHash(Data(message[80...]))
    }

    func message3() throws -> Data {
        let encryptedStatic = try encryptAndHash(localStatic.publicKey.rawRepresentation)
        guard let remoteEphemeral else { throw probeFail("缺对端临时公钥") }
        mixKey(try dh(localStatic, remoteEphemeral)) // se
        let encryptedPayload = try encryptAndHash(Data())
        let (k1, k2) = hkdf(salt: ck, ikm: Data())
        sendKey = k1
        recvKey = k2
        return encryptedStatic + encryptedPayload
    }

    func encryptTransport(_ plaintext: Data) throws -> Data {
        guard let sendKey else { throw probeFail("Noise 未完成握手") }
        let sealed = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: sendKey),
            nonce: AES.GCM.Nonce(data: nonceData(sendNonce)))
        sendNonce += 1
        return sealed.ciphertext + sealed.tag
    }

    func decryptTransport(_ ciphertext: Data) throws -> Data {
        guard let recvKey, ciphertext.count >= 16 else {
            throw probeFail("Noise 传输帧无效")
        }
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonceData(recvNonce)),
            ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: recvKey))
        recvNonce += 1
        return plaintext
    }
}

// MARK: Mini protobuf

enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value > 0 { byte |= 0x80 }
            out.append(byte)
        } while value > 0
        return out
    }

    static func uintField(_ field: Int, _ value: UInt64) -> Data {
        varint(UInt64(field << 3)) + varint(value)
    }

    static func bytesField(_ field: Int, _ value: Data) -> Data {
        varint(UInt64((field << 3) | 2)) + varint(UInt64(value.count)) + value
    }

    static func stringField(_ field: Int, _ value: String) -> Data {
        bytesField(field, Data(value.utf8))
    }

    struct Field {
        var number: Int
        var uint: UInt64?
        var bytes: Data?
    }

    static func parse(_ data: Data) -> [Field] {
        var fields: [Field] = []
        var index = data.startIndex
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        while index < data.endIndex {
            guard let tag = readVarint(), tag > 0 else { break }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = readVarint() else { return fields }
                fields.append(Field(number: number, uint: value, bytes: nil))
            case 2:
                guard let length = readVarint(),
                      index + Int(length) <= data.endIndex
                else { return fields }
                let bytes = Data(data[index..<index + Int(length)])
                index += Int(length)
                fields.append(Field(number: number, uint: nil, bytes: bytes))
            case 1:
                index += 8
            case 5:
                index += 4
            default:
                return fields
            }
        }
        return fields
    }
}

// MARK: Channel (WS + chunking + stream demux + line buffer)

final class ProbeChannel {
    private var task: URLSessionWebSocketTask?
    private let noise = NoiseXX()
    private var chunks: [UInt64: [Int: Data]] = [:]
    private var chunkTotals: [UInt64: Int] = [:]
    private var lineBuffer = ""
    private(set) var lines: [String] = []
    var onLine: ((String) -> Void)?
    var onStreamEnd: ((UInt64) -> Void)?
    private var receiveTask: Task<Void, Never>?

    func connect(url: URL, log: @escaping (String) -> Void) async throws {
        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()
        try await task.send(.data(try noise.message1()))
        log("Noise Msg1 已发，等 Msg2…")
        let reply = try await withTimeout(seconds: 15) { try await task.receive() }
        guard case .data(let msg2) = reply else {
            throw probeFail("Noise Msg2 不是 Binary 帧")
        }
        let payload = try noise.readMessage2(msg2)
        if String(data: payload, encoding: .utf8)?.contains("confidential") == true {
            throw probeFail("机密 VM（Msg2 confidential），回退网页窗口")
        }
        try await task.send(.data(try noise.message3()))
        log("Noise 握手完成")
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
    }

    func close() {
        receiveTask?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
    }

    func sendRequest(
        streamID: UInt64, service: UInt64, verb: String, path: String, body: Data?
    ) async throws {
        var app = Proto.stringField(1, verb)
        app += Proto.stringField(2, path)
        var accept = Proto.stringField(1, "Accept-Encoding")
        accept += Proto.stringField(2, "identity")
        app += Proto.bytesField(3, accept)
        if verb != "GET" || body != nil {
            var contentType = Proto.stringField(1, "content-type")
            contentType += Proto.stringField(2, "application/json")
            app += Proto.bytesField(3, contentType)
        }
        if let body, !body.isEmpty {
            app += Proto.bytesField(4, body)
        }
        app += Proto.uintField(5, 1)
        var frame = Proto.uintField(1, streamID)
        frame += Proto.bytesField(2, app)
        var serviceRequest = Data()
        if service != 0 {
            serviceRequest += Proto.uintField(1, service)
        }
        serviceRequest += Proto.bytesField(2, frame)

        let chunkID = UInt64.random(in: 1...UInt64.max)
        let parts = stride(from: 0, to: max(serviceRequest.count, 1), by: 60_000).map {
            Data(serviceRequest[$0..<min($0 + 60_000, serviceRequest.count)])
        }
        for (index, part) in parts.enumerated() {
            var envelope = Proto.uintField(1, chunkID)
            envelope += Proto.uintField(2, UInt64(index))
            envelope += Proto.uintField(3, UInt64(parts.count))
            envelope += Proto.bytesField(4, part)
            try await task?.send(.data(try noise.encryptTransport(envelope)))
        }
    }

    private func receiveLoop() async {
        while let task, !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard case .data(let ciphertext) = message else { continue }
                let plaintext = try noise.decryptTransport(ciphertext)
                handleEnvelope(plaintext)
            } catch {
                return
            }
        }
    }

    private func handleEnvelope(_ data: Data) {
        let fields = Proto.parse(data)
        guard let chunkID = fields.first(where: { $0.number == 1 })?.uint,
              let index = fields.first(where: { $0.number == 2 })?.uint,
              let total = fields.first(where: { $0.number == 3 })?.uint,
              let part = fields.first(where: { $0.number == 4 })?.bytes
        else { return }
        chunks[chunkID, default: [:]][Int(index)] = part
        chunkTotals[chunkID] = Int(total)
        guard chunks[chunkID]?.count == Int(total) else { return }
        var assembled = Data()
        for i in 0..<Int(total) {
            assembled += chunks[chunkID]?[i] ?? Data()
        }
        chunks[chunkID] = nil
        chunkTotals[chunkID] = nil
        handleServiceResponse(assembled)
    }

    private func handleServiceResponse(_ data: Data) {
        guard let frameData = Proto.parse(data)
            .first(where: { $0.number == 1 })?.bytes
        else { return }
        let frame = Proto.parse(frameData)
        let streamID = frame.first(where: { $0.number == 1 })?.uint ?? 0
        if let response = frame.first(where: { $0.number == 3 })?.bytes {
            let fields = Proto.parse(response)
            if let body = fields.first(where: { $0.number == 3 })?.bytes {
                feedLines(body)
            }
            if (fields.first(where: { $0.number == 4 })?.uint ?? 0) != 0 {
                flushLines()
                onStreamEnd?(streamID)
            }
        } else if let chunk = frame.first(where: { $0.number == 4 })?.bytes {
            let fields = Proto.parse(chunk)
            if let body = fields.first(where: { $0.number == 1 })?.bytes {
                feedLines(body)
            }
            if (fields.first(where: { $0.number == 2 })?.uint ?? 0) != 0 {
                flushLines()
                onStreamEnd?(streamID)
            }
        } else if frame.first(where: { $0.number == 5 }) != nil {
            onStreamEnd?(streamID)
        }
    }

    private func feedLines(_ data: Data) {
        lineBuffer += String(data: data, encoding: .utf8) ?? ""
        while let newline = lineBuffer.firstIndex(of: "\n") {
            let line = String(lineBuffer[..<newline])
                .trimmingCharacters(in: .whitespaces)
            lineBuffer = String(lineBuffer[lineBuffer.index(after: newline)...])
            emit(line)
        }
        let rest = lineBuffer.trimmingCharacters(in: .whitespaces)
        if rest.hasSuffix("}"),
           (try? JSONSerialization.jsonObject(with: Data(rest.utf8))) != nil {
            lineBuffer = ""
            emit(rest)
        }
    }

    private func flushLines() {
        let rest = lineBuffer.trimmingCharacters(in: .whitespaces)
        lineBuffer = ""
        if !rest.isEmpty { emit(rest) }
    }

    private func emit(_ line: String) {
        var text = line
        if text.hasPrefix("data:") {
            text = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty else { return }
        lines.append(text)
        onLine?(text)
    }
}

func withTimeout<T>(
    seconds: TimeInterval, operation: @escaping () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw probeFail("超时 \(Int(seconds))s")
        }
        guard let result = try await group.next() else {
            throw probeFail("超时")
        }
        group.cancelAll()
        return result
    }
}

// MARK: Probe run

@MainActor
final class ProbeRunner: ObservableObject {
    @Published var logLines: [String] = []
    @Published var replyText = ""
    @Published var isRunning = false
    private var sawDone = false
    private var lastEventAt = Date()

    func log(_ text: String) {
        logLines.append(text)
    }

    func run(account: Account, prompt: String) async {
        guard !isRunning else { return }
        isRunning = true
        logLines = []
        replyText = ""
        defer { isRunning = false }
        let channel = ProbeChannel()
        defer { channel.close() }
        do {
            log("账号：\(account.name)，取 Cookie…")
            let cookie = try await CredentialChain.cookieHeader(accountID: account.id)
            log("Cookie 有，开始凭据链…")
            let creds = try await CredentialChain.fetchCreds(cookie: cookie) { [weak self] in
                Task { @MainActor in self?.log($0) }
            }
            try await channel.connect(
                url: CredentialChain.webSocketURL(creds: creds)
            ) { [weak self] in
                Task { @MainActor in self?.log($0) }
            }

            sawDone = false
            lastEventAt = Date()
            channel.onLine = { [weak self] line in
                Task { @MainActor in
                    guard let self else { return }
                    self.lastEventAt = Date()
                    self.handleEvent(line)
                }
            }

            try await channel.sendRequest(
                streamID: 1, service: 0, verb: "POST", path: "/chat/subscribe",
                body: Data("{\"delta_stream\":true}".utf8))
            log("已订阅，等 1.2s…")
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            let nodeID = UUID().uuidString
            let body: [String: Any] = [
                "items": [["type": "text", "text": prompt]],
                "node_id": nodeID,
                "capabilities": ["delta_stream"],
            ]
            try await channel.sendRequest(
                streamID: 2, service: 0, verb: "POST", path: "/chat/stream",
                body: JSONSerialization.data(withJSONObject: body))
            log("测试文本已发，等增量（最长 90s）…")

            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if sawDone, Date().timeIntervalSince(lastEventAt) > 2.5 {
                    break
                }
            }
            log(sawDone ? "完成：收到 message_done 且静默 2.5s" : "结束：未见 message_done（超时或流断）")
            if replyText.isEmpty {
                log("未提取到文本增量，看上面事件日志定位")
            }
        } catch {
            log("失败：\(error)")
        }
    }

    private func handleEvent(_ line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any]
        else {
            log("非 JSON 行：\(line.prefix(120))")
            return
        }
        let payload = dict["payload"] as? [String: Any] ?? [:]
        let event = (dict["event"] as? String)
            ?? (payload["event"] as? String)
            ?? (dict["event_name"] as? String) ?? "?"
        switch event {
        case "delta.text_append":
            if let text = payload["text"] as? String {
                // Snapshot-vs-delta dedupe (notes §3.4, simplified).
                if text == replyText {
                    // duplicate snapshot
                } else if !replyText.isEmpty, text.hasPrefix(replyText) {
                    replyText = text
                } else {
                    replyText += text
                }
            }
        case "delta.message_done", "message.assistant":
            sawDone = true
            log("事件 \(event)")
            if replyText.isEmpty,
               let display = (dict["display_text"] as? String)
                ?? (payload["display_text"] as? String) {
                replyText = display
            }
        case "delta.message_start", "message.user", "agent.status":
            log("事件 \(event)")
        default:
            log("事件 \(event)：\(line.prefix(160))")
        }
    }
}

// MARK: Probe UI

struct ProbeView: View {
    let accounts: [Account]
    @Environment(\.dismiss) private var dismiss
    @StateObject private var runner = ProbeRunner()
    @State private var selectedID: UUID?
    @State private var prompt = "你好，请只回复：探针通了"

    var body: some View {
        NavigationStack {
            Form {
                Section("账号") {
                    Picker("选账号", selection: $selectedID) {
                        ForEach(accounts) { account in
                            Text(account.name).tag(Optional(account.id))
                        }
                    }
                    TextField("测试文本", text: $prompt)
                    Button {
                        if let account = accounts.first(where: { $0.id == selectedID })
                            ?? accounts.first {
                            Task { await runner.run(account: account, prompt: prompt) }
                        }
                    } label: {
                        if runner.isRunning {
                            ProgressView()
                        } else {
                            Text("发送探针")
                        }
                    }
                    .disabled(runner.isRunning)
                }
                if !runner.replyText.isEmpty {
                    Section("回复增量") {
                        Text(runner.replyText)
                            .textSelection(.enabled)
                    }
                }
                Section("日志") {
                    if runner.logLines.isEmpty {
                        Text("还没跑。选一个已登录小号点发送。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(runner.logLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("协议探针")
            .toolbar {
                Button("完成") { dismiss() }
            }
            .onAppear { selectedID = accounts.first?.id }
        }
    }
}
