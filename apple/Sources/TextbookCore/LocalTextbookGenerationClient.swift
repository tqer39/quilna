import Foundation
import CryptoKit

public enum LocalTextbookHTTPError: Error, Equatable, Sendable, LocalizedError {
    case invalidEndpoint, invalidResponse, responseTooLarge, unavailable, sessionExpired
    case pendingResult, busy, budgetUnavailable, inputLimit, rejected

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "接続先には、この端末の127.0.0.1とポート番号を指定してください。"
        case .invalidResponse: "教材サーバーの応答を今回の依頼と照合できません。教材は保存しません。"
        case .responseTooLarge: "教材サーバーの応答が容量上限を超えています。"
        case .unavailable: "教材サーバーに接続できません。同じ依頼で再確認できます。"
        case .sessionExpired: "教材サーバーの接続情報が変わりました。同じ依頼で再確認してください。"
        case .pendingResult: "サーバー側の結果を確認できません。処理と費用予約の状態を確認してください。自動で再生成しません。"
        case .busy: "サーバーで別の依頼を処理中です。処理結果を確認してから再試行してください。"
        case .budgetUnavailable: "費用設定または残り予算の条件を満たせないため、教材の生成・検証を停止しています。"
        case .inputLimit: "入力の容量上限を超えています。出典の範囲を減らして依頼を作り直してください。"
        case .rejected: "サーバーの検証で問題が見つかったため、教材は保存しません。"
        }
    }
}

public protocol TextbookHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTextbookTransport: TextbookHTTPTransport {
    public init() {}
    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let receiver = BoundedFeedReceiver(limit: LocalTextbookGenerationClient.maximumResponseBytes, rejectRedirects: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await receiver.perform(request, in: session)
    }
}

/// Explicitly injected development client. Normal application startup uses the
/// disconnected implementation. This is not native production authentication.
actor TextbookGenerationHTTPClient: TextbookDraftGenerating, TextbookDraftReviewing {
    public nonisolated let baseURL: URL
    public static let maximumResponseBytes = 192_000
    private let transport: any TextbookHTTPTransport
    private var csrfToken: String?
    private var csrfSessionID: UUID?
    private let authentication: NativeAuthenticationClient?
    private var sessionContext: NativeSessionMetadata?
    private var candidates: [UUID: UUID] = [:]
    private static let origin = "http://127.0.0.1:5173"

    public init(baseURL: URL, transport: any TextbookHTTPTransport = URLSessionTextbookTransport()) throws {
        guard let parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1", let port = parts.port,
              (1...65_535).contains(port), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.percentEncodedPath),
              let canonical = URL(string: "http://127.0.0.1:\(port)") else { throw LocalTextbookHTTPError.invalidEndpoint }
        self.baseURL = canonical; self.transport = transport; authentication = nil
    }

    init(authentication: NativeAuthenticationClient) {
        self.authentication = authentication; baseURL = authentication.origin
        transport = URLSessionTextbookTransport()
    }
    func setSession(_ metadata: NativeSessionMetadata?) {
        if sessionContext != metadata { csrfToken = nil; csrfSessionID = nil; candidates.removeAll() }
        sessionContext = metadata
    }
    private func lease() async throws -> NativeSessionMetadata? {
        guard let authentication else { return nil }
        guard let context = sessionContext, await authentication.metadata == context else { throw NativeAuthenticationError.expired }
        return context
    }
    public func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate {
        let context = try await lease()
        let envelope = try await post(WireRequest(requestId: request.value.id, purpose: "book-addition",
            requestData: request.data, requestDigest: request.digest), path: "textbooks/generate", context: context)
        guard envelope.kind == "textbook-draft", envelope.requestDigest == request.digest,
              envelope.generatorInvocation == nil else { throw LocalTextbookHTTPError.invalidResponse }
        let draft = try PreparedTextbookDraft(data: envelope.data, for: request)
        guard draft.digest == envelope.draftDigest else { throw LocalTextbookHTTPError.invalidResponse }
        guard try await lease() == context else { throw NativeAuthenticationError.superseded }
        let candidate = GenerationCandidate(draft: draft, invocation: try envelope.invocation.validated())
        if let context {
            if candidates.count >= 32 { candidates.removeAll() }
            candidates[candidate.invocation.id] = context.sessionID
        }
        return candidate
    }

    public func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse {
        guard candidate.draft.requestDigest == request.digest else { throw GenerationError.reviewMismatch }
        let context = try await lease()
        if let context, candidates[candidate.invocation.id] != context.sessionID { throw NativeAuthenticationError.expired }
        let envelope = try await post(WireRequest(requestId: Self.reviewID(request, candidate), purpose: "evidence-check",
            requestData: request.data, requestDigest: request.digest, generationRequestId: request.value.id,
            candidateData: candidate.draft.data, draftDigest: candidate.draft.digest), path: "textbooks/review", context: context)
        guard envelope.kind == "textbook-review", envelope.requestDigest == request.digest,
              envelope.draftDigest == candidate.draft.digest,
              try envelope.generatorInvocation?.validated() == candidate.invocation else {
            throw LocalTextbookHTTPError.invalidResponse
        }
        let result = GenerationReviewResponse(data: envelope.data, invocation: try envelope.invocation.validated())
        _ = try ReviewedTextbookDraft(request: request, candidate: candidate, response: result)
        guard try await lease() == context else { throw NativeAuthenticationError.superseded }
        return result
    }

    private func token(context: NativeSessionMetadata?) async throws -> String {
        guard try await lease() == context else { throw NativeAuthenticationError.superseded }
        if let csrfToken, csrfSessionID == context?.sessionID { return csrfToken }
        let (data, response) = try await send(path: "session", method: "GET", context: context)
        guard response.statusCode == 200, let session = try? JSONDecoder().decode(Session.self, from: data),
              (authentication == nil ? GenerationValidation.digest(session.csrfToken) : Data(base64Encoded: session.csrfToken)?.count == 32) else { throw LocalTextbookHTTPError.invalidResponse }
        guard try await lease() == context else { throw NativeAuthenticationError.superseded }
        csrfSessionID = context?.sessionID
        csrfToken = session.csrfToken
        return session.csrfToken
    }

    private func post(_ value: WireRequest, path: String, context: NativeSessionMetadata?) async throws -> Envelope {
        let token = try await token(context: context)
        let body = try JSONEncoder().encode(value)
        guard body.count <= 196_000 else { throw GenerationError.invalidRequest }
        let (data, response) = try await send(path: path, method: "POST", body: body, token: token, context: context)
        if response.statusCode == 403 {
            csrfToken = nil
            throw LocalTextbookHTTPError.sessionExpired
        }
        guard let decoded = try? JSONDecoder().decode(Reply.self, from: data) else { throw LocalTextbookHTTPError.invalidResponse }
        switch decoded.status {
        case "complete":
            guard response.statusCode == 200, let draft = decoded.draft else { throw LocalTextbookHTTPError.invalidResponse }
            return draft
        case "unconnected", "model-unapproved", "credentials-unconfigured", "auth-unconfigured": throw GenerationError.notConfigured
        case "reserved", "unknown", "held": throw LocalTextbookHTTPError.pendingResult
        case "busy": throw LocalTextbookHTTPError.busy
        case "rejected": throw LocalTextbookHTTPError.rejected
        case "cost-unconfigured", "count-unconfigured", "budget-exhausted", "provider-budget-exhausted", "cost-policy-changed":
            throw LocalTextbookHTTPError.budgetUnavailable
        case "input-limit": throw LocalTextbookHTTPError.inputLimit
        default: throw LocalTextbookHTTPError.invalidResponse
        }
    }

    private func send(path: String, method: String, body: Data? = nil, token: String? = nil, context: NativeSessionMetadata? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        if let authentication {
            guard let context, try await lease() == context else { throw NativeAuthenticationError.superseded }
            return try await authentication.authorizedData(path: "api/" + path, method: method, body: body, csrf: token, expectedSessionID: context.sessionID)
        }
        let url = baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method; request.httpBody = body
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue(token, forHTTPHeaderField: "X-CSRF-Token") }
        do {
            let (data, response) = try await transport.data(for: request)
            try Task.checkCancellation()
            guard data.count <= Self.maximumResponseBytes else { throw LocalTextbookHTTPError.responseTooLarge }
            guard response.url == url,
                  response.value(forHTTPHeaderField: "Content-Type")?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json" else {
                throw LocalTextbookHTTPError.invalidResponse
            }
            return (data, response)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if error as? FeedError == .responseTooLarge { throw LocalTextbookHTTPError.responseTooLarge }
            if let typed = error as? LocalTextbookHTTPError { throw typed }
            throw LocalTextbookHTTPError.unavailable
        }
    }

    // A retry or new client instance uses the same review operation identity.
    private nonisolated static func reviewID(_ request: PreparedGenerationRequest, _ candidate: GenerationCandidate) -> UUID {
        let key = request.value.id.uuidString + "\0" + request.digest + "\0" + candidate.draft.digest + "\0" + candidate.invocation.id.uuidString
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                          bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private struct WireRequest: Encodable {
        let requestId: UUID
        let purpose: String
        let requestData: Data
        let requestDigest: String
        var generationRequestId: UUID? = nil
        var candidateData: Data? = nil
        var draftDigest: String? = nil
    }
    private struct Session: Decodable { let csrfToken: String }
    private struct Reply: Decodable { let status: String; let draft: Envelope? }
    private struct Envelope: Decodable {
        let kind: String
        let requestDigest: String
        let draftDigest: String
        let data: Data
        let invocation: Invocation
        let generatorInvocation: Invocation?
    }
    private struct Invocation: Decodable {
        let id: UUID
        let provider: String
        let model: String
        func validated() throws -> GenerationInvocation { try GenerationInvocation(id: id, provider: provider, model: model) }
    }
}

/// Explicit local development connection; normal startup stays disconnected.
public actor LocalTextbookGenerationClient: TextbookDraftGenerating, TextbookDraftReviewing {
    public nonisolated let baseURL: URL
    public static let maximumResponseBytes = 192_000
    private let engine: TextbookGenerationHTTPClient
    public init(baseURL: URL, transport: any TextbookHTTPTransport = URLSessionTextbookTransport()) throws {
        let engine = try TextbookGenerationHTTPClient(baseURL: baseURL, transport: transport)
        self.engine = engine; self.baseURL = engine.baseURL
    }
    public func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate { try await engine.generate(request) }
    public func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse { try await engine.review(candidate, for: request) }
}

/// A UI-reviewed session must be pinned before sending. Changing accounts drops
/// cached CSRF/candidate identities; a stale window cannot send using a new user.
public actor RemoteTextbookGenerationClient: TextbookDraftGenerating, TextbookDraftReviewing {
    public nonisolated let baseURL: URL
    private let engine: TextbookGenerationHTTPClient
    public init(authentication: NativeAuthenticationClient) { baseURL = authentication.origin; engine = TextbookGenerationHTTPClient(authentication: authentication) }
    public func setSession(_ metadata: NativeSessionMetadata?) async { await engine.setSession(metadata) }
    public func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate { try await engine.generate(request) }
    public func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse { try await engine.review(candidate, for: request) }
}
