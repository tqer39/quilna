import Foundation
import CryptoKit
import Security
import LocalAuthentication

public enum NativeAuthenticationError: Error, Equatable, Sendable, LocalizedError {
    case invalidOrigin, invalidCallback, cancelled, busy, superseded, expired
    case unavailable, invalidResponse, storageUnavailable, logoutUnconfirmed
    public var errorDescription: String? {
        switch self {
        case .invalidOrigin: "ログイン先には、設定されたHTTPSのサービスを指定してください。"
        case .invalidCallback: "ログイン結果を今回の操作と照合できません。"
        case .cancelled: "ログインを中止しました。"
        case .busy: "前のログイン処理の終了を待っています。"
        case .superseded: "中止または変更前のログイン結果を破棄しました。"
        case .expired: "ログインの有効期限が切れました。もう一度ログインしてください。"
        case .unavailable: "ログインサービスとの接続を確認できません。自動で再送しません。"
        case .invalidResponse: "ログインサービスの応答を確認できません。"
        case .storageUnavailable: "ログイン情報を安全に保存・削除できません。"
        case .logoutUnconfirmed: "このアプリではログアウトしましたが、サーバー側の失効は確認できません。有効期限までは残る場合があります。"
        }
    }
}

public struct NativeLoginAttempt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let callbackScheme = "work.tqer39.tsumikitext"
    public let authorizationURL: URL
    fileprivate let id = UUID()
    private let verifier: String
    private let state: String
    public var description: String { "NativeLoginAttempt(redacted)" }
    public var debugDescription: String { description }

    fileprivate init(origin: URL) {
        func secret() -> String { SymmetricKey(size: .bits256).withUnsafeBytes { Self.base64url(Data($0)) } }
        verifier = secret(); state = secret()
        var parts = URLComponents(url: origin.appendingPathComponent("api/native/authorize"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "challenge", value: Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))), URLQueryItem(name: "state", value: state)]
        authorizationURL = parts.url!
    }
    fileprivate func exchangeBody(callback: URL) throws -> Data {
        guard callback.absoluteString.utf8.count <= 4096,
              let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme == Self.callbackScheme, parts.host == nil, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil, parts.percentEncodedPath == "/auth/callback",
              let items = parts.queryItems, items.count == 2,
              Set(items.map(\.name)).count == 2,
              items.first(where: { $0.name == "state" })?.value == state else { throw NativeAuthenticationError.invalidCallback }
        if Set(items.map(\.name)) == ["state", "error"], items.first(where: { $0.name == "error" })?.value == "access_denied" {
            throw NativeAuthenticationError.cancelled
        }
        guard Set(items.map(\.name)) == ["state", "code"], let code = items.first(where: { $0.name == "code" })?.value,
              code.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil else { throw NativeAuthenticationError.invalidCallback }
        return try JSONEncoder().encode(Exchange(code: code, verifier: verifier, state: state))
    }
    private struct Exchange: Encodable { let code: String; let verifier: String; let state: String }
    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

public protocol NativeSessionStorage: Sendable {
    func load(origin: String) async throws -> Data?
    func save(_ data: Data, origin: String) async throws
    func remove(origin: String) async throws
}

public actor KeychainNativeSessionStorage: NativeSessionStorage {
    public init() {}
    private func query(_ origin: String) -> [String: Any] {
        let context = LAContext(); context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "work.tqer39.tsumikitext.native-session",
         kSecAttrAccount as String: origin, kSecAttrSynchronizable as String: false, kSecUseDataProtectionKeychain as String: true,
         kSecUseAuthenticationContext as String: context]
    }
    public func load(origin: String) throws -> Data? {
        var q = query(origin); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw NativeAuthenticationError.storageUnavailable }
        return data
    }
    public func save(_ data: Data, origin: String) throws {
        let q = query(origin)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw NativeAuthenticationError.storageUnavailable }
        var insert = q; insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw NativeAuthenticationError.storageUnavailable }
    }
    public func remove(origin: String) throws {
        let status = SecItemDelete(query(origin) as CFDictionary)
        guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw NativeAuthenticationError.storageUnavailable }
    }
}

public struct NativeSessionMetadata: Equatable, Sendable {
    public let accountID: String
    public let sessionID: UUID
    public let expiresAt: Date
}

/// Explicit HTTPS configuration. Tokens never enter browser URLs, preferences,
/// lesson bodies or logs. Normal ReaderAppView does not yet install this client.
public actor NativeAuthenticationClient {
    public nonisolated let origin: URL
    private let transport: any TextbookHTTPTransport
    private let storage: any NativeSessionStorage
    private let now: @Sendable () -> Date
    private var revision: UInt64 = 0
    private var attemptID: UUID?
    private var pending: Set<UUID> = []
    private var session: Session?
    private var locallySignedOut = false
    public var metadata: NativeSessionMetadata? {
        guard let session, session.expiresAt > now().timeIntervalSince1970 * 1000 else { return nil }
        return NativeSessionMetadata(accountID: session.accountID, sessionID: session.id, expiresAt: Date(timeIntervalSince1970: session.expiresAt / 1000))
    }
    public init(origin: URL, transport: any TextbookHTTPTransport = URLSessionTextbookTransport(),
                storage: any NativeSessionStorage = KeychainNativeSessionStorage(), now: @escaping @Sendable () -> Date = Date.init) throws {
        guard let parts = URLComponents(url: origin, resolvingAgainstBaseURL: false), parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, parts.port == nil || parts.port == 443,
              ["", "/"].contains(parts.percentEncodedPath), let canonical = URL(string: "https://\(host)") else { throw NativeAuthenticationError.invalidOrigin }
        self.origin = canonical; self.transport = transport; self.storage = storage; self.now = now
    }
    public func restore() async throws {
        guard pending.isEmpty, attemptID == nil, !locallySignedOut else { throw NativeAuthenticationError.busy }
        let epoch = revision
        let raw: Data?
        do { raw = try await storage.load(origin: origin.absoluteString) } catch { throw NativeAuthenticationError.storageUnavailable }
        guard revision == epoch else { throw NativeAuthenticationError.superseded }
        guard let raw else { return }
        guard raw.count <= 4096 else { throw NativeAuthenticationError.invalidResponse }
        let stored = try JSONDecoder().decode(Stored.self, from: raw)
        guard stored.origin == origin.absoluteString else { throw NativeAuthenticationError.invalidResponse }
        try validate(stored.session); session = stored.session
    }
    public func beginSignIn() async throws -> NativeLoginAttempt {
        guard pending.isEmpty, attemptID == nil else { throw NativeAuthenticationError.busy }
        let operation = UUID(); pending.insert(operation)
        defer { pending.remove(operation) }
        revision &+= 1; let epoch = revision
        session = nil; locallySignedOut = true
        let attempt = NativeLoginAttempt(origin: origin); attemptID = attempt.id
        do { try await storage.remove(origin: origin.absoluteString) }
        catch {
            if revision != epoch { throw NativeAuthenticationError.superseded }
            attemptID = nil; throw NativeAuthenticationError.storageUnavailable
        }
        guard revision == epoch, !Task.isCancelled else { attemptID = nil; throw NativeAuthenticationError.superseded }
        return attempt
    }
    public func cancelSignIn() {
        guard attemptID != nil || !pending.isEmpty else { return }
        revision &+= 1; attemptID = nil
    }
    public func cancelSignIn(_ attempt: NativeLoginAttempt) {
        guard attemptID == attempt.id else { return }
        revision &+= 1; attemptID = nil
    }
    public func completeSignIn(_ attempt: NativeLoginAttempt, callback: URL) async throws {
        guard pending.isEmpty, attemptID == attempt.id else { throw NativeAuthenticationError.superseded }
        let epoch = revision, operation = UUID(); pending.insert(operation)
        defer { pending.remove(operation) }
        var issued: Session?
        do {
            let body = try attempt.exchangeBody(callback: callback)
            let (data, response) = try await send(path: "api/native/exchange", method: "POST", body: body)
            guard response.statusCode == 200 else { throw response.statusCode == 401 ? NativeAuthenticationError.expired : .unavailable }
            let value = try JSONDecoder().decode(Session.self, from: data); issued = value
            try validate(value)
            guard revision == epoch, attemptID == attempt.id, !Task.isCancelled else { throw NativeAuthenticationError.superseded }
            do { try await storage.save(JSONEncoder().encode(Stored(origin: origin.absoluteString, session: value)), origin: origin.absoluteString) }
            catch { throw NativeAuthenticationError.storageUnavailable }
            guard revision == epoch, !Task.isCancelled else { throw NativeAuthenticationError.superseded }
            session = value; attemptID = nil; locallySignedOut = false
        } catch {
            if let issued {
                try? await storage.remove(origin: origin.absoluteString)
                try? await revoke(issued)
            }
            let changed = revision != epoch || Task.isCancelled
            if revision == epoch { attemptID = nil }
            throw changed ? NativeAuthenticationError.superseded : error
        }
    }
    public func authorizedData(path: String, method: String, body: Data? = nil, csrf: String? = nil, expectedSessionID: UUID? = nil) async throws -> (Data, HTTPURLResponse) {
        let read = ["api/session", "api/budget"].contains(path) && method == "GET" && body == nil
        let write = ["api/textbooks/generate", "api/textbooks/review"].contains(path) && method == "POST" && body != nil &&
            csrf.flatMap({ Data(base64Encoded: $0) })?.count == 32
        guard read || write else { throw NativeAuthenticationError.invalidResponse }
        guard let value = session else { throw NativeAuthenticationError.expired }
        guard expectedSessionID == nil || value.id == expectedSessionID else { throw NativeAuthenticationError.superseded }
        try validate(value); let epoch = revision
        do {
            try Task.checkCancellation()
            let result = try await send(path: path, method: method, body: body, token: value.token, csrf: csrf)
            try Task.checkCancellation()
            guard revision == epoch, session?.id == value.id else { throw NativeAuthenticationError.superseded }
            if result.1.statusCode == 401 {
                let operation = UUID(); pending.insert(operation)
                defer { pending.remove(operation) }
                session = nil; locallySignedOut = true; revision &+= 1
                try? await storage.remove(origin: origin.absoluteString)
                throw NativeAuthenticationError.expired
            }
            return result
        } catch {
            if error as? NativeAuthenticationError == .expired { throw error }
            if revision != epoch { throw NativeAuthenticationError.superseded }
            throw error
        }
    }
    public func signOut() async throws {
        let operation = UUID(); pending.insert(operation)
        defer { pending.remove(operation) }
        let value = session; session = nil; attemptID = nil; locallySignedOut = true; revision &+= 1
        var localFailure = false
        do { try await storage.remove(origin: origin.absoluteString) } catch { localFailure = true }
        var remoteFailure = false
        if let value { do { try await revoke(value) } catch { remoteFailure = true } }
        if localFailure { throw NativeAuthenticationError.storageUnavailable }
        if remoteFailure { throw NativeAuthenticationError.logoutUnconfirmed }
    }
    private func revoke(_ value: Session) async throws {
        // A cancelled login may already have minted a token. Make one bounded
        // cleanup request without inheriting that cancelled task's state.
        let (_, response) = try await Task { try await self.send(path: "api/native/logout", method: "POST", body: Data("{}".utf8), token: value.token) }.value
        guard [200, 401].contains(response.statusCode) else { throw NativeAuthenticationError.logoutUnconfirmed }
    }
    private func validate(_ value: Session) throws {
        guard value.token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
              GenerationValidation.digest(value.accountID), value.expiresAt.isFinite else { throw NativeAuthenticationError.invalidResponse }
        let time = now().timeIntervalSince1970 * 1000
        guard value.expiresAt > time, value.expiresAt <= time + 3605000 else { throw NativeAuthenticationError.expired }
    }
    private func send(path: String, method: String, body: Data? = nil, token: String? = nil, csrf: String? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard body?.count ?? 0 <= 196000 else { throw NativeAuthenticationError.invalidResponse }
        let url = origin.appendingPathComponent(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method; request.httpBody = body
        request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let csrf { request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token") }
        do {
            let result = try await transport.data(for: request)
            guard result.0.count <= (path.hasPrefix("api/native/") ? 4096 : 192000), result.1.url == url,
                  result.1.value(forHTTPHeaderField: "Content-Type")?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json" else { throw NativeAuthenticationError.invalidResponse }
            return result
        } catch let error as NativeAuthenticationError { throw error }
        catch { throw NativeAuthenticationError.unavailable }
    }
    private struct Session: Codable, Sendable { let token: String; let id: UUID; let accountID: String; let expiresAt: Double }
    private struct Stored: Codable { let origin: String; let session: Session }
}
