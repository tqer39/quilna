import Foundation
import XCTest
@testable import TextbookCore

private actor RecordingTextbookTransport: TextbookHTTPTransport {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    private let handler: Handler
    private(set) var requests: [URLRequest] = []
    init(_ handler: @escaping Handler) { self.handler = handler }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = requests.count; requests.append(request)
        return try await handler(request, index)
    }
}
private actor HTTPGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    private var entered = false
    func pause() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation; entered = true; arrival?.resume(); arrival = nil
        }
    }
    func waitForArrival() async {
        if entered { return }
        await withCheckedContinuation { arrival = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}
private struct HTTPFixture: Decodable, Sendable {
    let requestData: Data
    let draftData: Data
    let reviewData: Data
    let requestDigest: String
    let draftDigest: String
    static func load() throws -> Self {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../tests/fixtures/native-textbook-v1.json").standardizedFileURL
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }
    var request: PreparedGenerationRequest { get throws { try PreparedGenerationRequest(data: requestData) } }
    var candidate: GenerationCandidate { get throws {
        try GenerationCandidate(draft: PreparedTextbookDraft(data: draftData, for: request), invocation: generator)
    } }
    var generator: GenerationInvocation { get throws {
        try GenerationInvocation(id: UUID(uuidString: "00000001-0000-4000-8000-000000000001")!, provider: "synthetic", model: "no-live-generator")
    } }
    var reviewer: GenerationInvocation { get throws {
        try GenerationInvocation(id: UUID(uuidString: "00000002-0000-4000-8000-000000000002")!, provider: "synthetic", model: "no-live-reviewer")
    } }
    func envelope(review: Bool) throws -> [String: Any] {
        let invocation = try review ? reviewer : generator
        var value: [String: Any] = ["kind": review ? "textbook-review" : "textbook-draft", "requestDigest": requestDigest,
            "draftDigest": draftDigest, "data": (review ? reviewData : draftData).base64EncodedString(),
            "invocation": ["id": invocation.id.uuidString, "provider": invocation.provider, "model": invocation.model]]
        if review { value["generatorInvocation"] = ["id": try generator.id.uuidString, "provider": try generator.provider, "model": try generator.model] }
        return value
    }
}
private func jsonReply(_ request: URLRequest, _ value: [String: Any], status: Int = 200, url: URL? = nil,
                       contentType: String = "application/json; charset=utf-8") throws -> (Data, HTTPURLResponse) {
    (try JSONSerialization.data(withJSONObject: value), HTTPURLResponse(url: url ?? request.url!, statusCode: status,
        httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType])!)
}
private func sessionReply(_ request: URLRequest, token: String = String(repeating: "a", count: 64)) throws -> (Data, HTTPURLResponse) {
    try jsonReply(request, ["status": "unconnected", "csrfToken": token])
}

@MainActor
final class LocalTextbookGenerationClientTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:5274")!

    func testOnlyExplicitLoopbackEndpointCanBeConstructed() {
        for value in ["https://127.0.0.1:5274", "http://localhost:5274", "http://127.0.0.1:0", "http://example.com:5274",
                      "http://127.0.0.1:5274/path", "http://127.0.0.1:5274?q=1", "http://user:secret@127.0.0.1:5274", "http://127.0.0.1:5274/#fragment"] {
            XCTAssertThrowsError(try LocalTextbookGenerationClient(baseURL: URL(string: value)!))
        }
        XCTAssertNoThrow(try LocalTextbookGenerationClient(baseURL: baseURL))
    }

    func testExactBytesSessionHeadersAndBothStageIdentities() async throws {
        let f = try HTTPFixture.load()
        let transport = RecordingTextbookTransport { request, index in
            if index == 0 { return try sessionReply(request) }
            return try jsonReply(request, ["status": "complete", "draft": f.envelope(review: index == 2)])
        }
        let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
        let generated = try await client.generate(f.request)
        let response = try await client.review(generated, for: f.request)
        let reviewed = try ReviewedTextbookDraft(request: f.request, candidate: generated, response: response)
        XCTAssertEqual(reviewed.request.data, f.requestData)
        XCTAssertEqual(reviewed.candidate.draft.data, f.draftData)
        XCTAssertEqual(reviewed.reviewResponse.data, f.reviewData)
        XCTAssertEqual(generated.invocation, try f.generator)
        XCTAssertEqual(response.invocation, try f.reviewer)
        let sent = await transport.requests
        XCTAssertEqual(sent.map { $0.url!.path }, ["/session", "/textbooks/generate", "/textbooks/review"])
        XCTAssertEqual(sent.map { $0.value(forHTTPHeaderField: "Origin") }, Array(repeating: "http://127.0.0.1:5173", count: 3))
        XCTAssertEqual(sent[1].value(forHTTPHeaderField: "X-CSRF-Token"), String(repeating: "a", count: 64))
        let generateBody = try XCTUnwrap(JSONSerialization.jsonObject(with: sent[1].httpBody!) as? [String: String])
        let reviewBody = try XCTUnwrap(JSONSerialization.jsonObject(with: sent[2].httpBody!) as? [String: String])
        XCTAssertEqual(generateBody["requestData"], f.requestData.base64EncodedString())
        XCTAssertEqual(reviewBody["candidateData"], f.draftData.base64EncodedString())
        XCTAssertEqual(reviewBody["generationRequestId"], try f.request.value.id.uuidString)
        XCTAssertNotEqual(reviewBody["requestId"], generateBody["requestId"])
        XCTAssertNil(generateBody["modelId"])
        XCTAssertEqual(sent[1].value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testReviewReplayIDSurvivesNewClientInstance() async throws {
        let f = try HTTPFixture.load()
        let transport = RecordingTextbookTransport { request, _ in
            if request.httpMethod == "GET" { return try sessionReply(request) }
            return try jsonReply(request, ["status": "complete", "draft": f.envelope(review: true)])
        }
        for _ in 0..<2 {
            let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
            _ = try await client.review(f.candidate, for: f.request)
        }
        let sent = await transport.requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(sent.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: sent[0].httpBody!) as? [String: String])
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: sent[1].httpBody!) as? [String: String])
        XCTAssertEqual(first, second)
    }

    func testBadDigestHostIdentityOrReviewDoesNotBecomeAValidatedResult() async throws {
        let f = try HTTPFixture.load()
        for fault in 0..<6 {
            let transport = RecordingTextbookTransport { request, index in
                if index == 0 { return try sessionReply(request) }
                var value = try f.envelope(review: fault >= 2)
                if fault == 0 { value["requestDigest"] = String(repeating: "0", count: 64) }
                if fault == 1 { value["draftDigest"] = String(repeating: "0", count: 64) }
                if fault == 2 { value.removeValue(forKey: "generatorInvocation") }
                if fault == 3 { value["generatorInvocation"] = ["id": UUID().uuidString, "provider": "different", "model": "different"] }
                if fault == 4 { value["invocation"] = ["id": try f.generator.id.uuidString, "provider": try f.generator.provider, "model": try f.generator.model] }
                if fault == 5 { value["invocation"] = ["id": UUID().uuidString, "provider": " ", "model": "model"] }
                return try jsonReply(request, ["status": "complete", "draft": value])
            }
            let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
            do {
                if fault < 2 { _ = try await client.generate(f.request) }
                else { _ = try await client.review(f.candidate, for: f.request) }
                XCTFail("Unbound response accepted: \(fault)")
            } catch { /* Expected: no candidate/review result exposed. */ }
        }
    }

    func testBudgetUnknownAndRejectedStatusesDoNotAutomaticallyRetry() async throws {
        let f = try HTTPFixture.load()
        for (status, expected) in [("unknown", LocalTextbookHTTPError.pendingResult), ("reserved", .pendingResult),
                                   ("held", .pendingResult), ("busy", .busy), ("budget-exhausted", .budgetUnavailable),
                                   ("rejected", .rejected), ("input-limit", .inputLimit)] {
            let transport = RecordingTextbookTransport { request, index in
                if index == 0 { return try sessionReply(request) }
                return try jsonReply(request, ["status": status, "draft": NSNull()])
            }
            let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
            do { _ = try await client.generate(f.request); XCTFail("Unexpected result") }
            catch { XCTAssertEqual(error as? LocalTextbookHTTPError, expected) }
            let count = await transport.requests.count
            XCTAssertEqual(count, 2)
        }
    }

    func testSessionExpiryRequiresUserRetryAndRefreshesOnlyThen() async throws {
        let f = try HTTPFixture.load()
        let transport = RecordingTextbookTransport { request, index in
            if request.httpMethod == "GET" { return try sessionReply(request, token: String(repeating: index == 0 ? "a" : "b", count: 64)) }
            if index == 1 { return try jsonReply(request, ["status": "forbidden"], status: 403) }
            return try jsonReply(request, ["status": "unconnected"], status: 503)
        }
        let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
        do { _ = try await client.generate(f.request); XCTFail("Unexpected success") }
        catch { XCTAssertEqual(error as? LocalTextbookHTTPError, .sessionExpired) }
        let beforeRetry = await transport.requests.count
        XCTAssertEqual(beforeRetry, 2)
        do { _ = try await client.generate(f.request); XCTFail("Unexpected success") }
        catch { XCTAssertEqual(error as? GenerationError, .notConfigured) }
        let afterRetry = await transport.requests
        XCTAssertEqual(afterRetry.map { $0.httpMethod! }, ["GET", "POST", "GET", "POST"])
        XCTAssertEqual(afterRetry[3].value(forHTTPHeaderField: "X-CSRF-Token"), String(repeating: "b", count: 64))
    }

    func testResponseSizeFinalURLAndContentTypeAreChecked() async throws {
        let f = try HTTPFixture.load()
        for fault in 0..<3 {
            let transport = RecordingTextbookTransport { request, index in
                if index == 0 { return try sessionReply(request) }
                let response = try jsonReply(request, ["status": "unconnected"], url: fault == 1 ? URL(string: "https://evil.example/") : nil,
                                             contentType: fault == 2 ? "text/html" : "application/json")
                return fault == 0 ? (Data(repeating: 32, count: LocalTextbookGenerationClient.maximumResponseBytes + 1), response.1) : response
            }
            let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
            do { _ = try await client.generate(f.request); XCTFail("Unexpected response accepted") }
            catch { XCTAssertEqual(error as? LocalTextbookHTTPError, fault == 0 ? .responseTooLarge : .invalidResponse) }
        }
    }

    func testLateSuccessAndFailureAfterCancellationNeverReturnCandidate() async throws {
        let f = try HTTPFixture.load()
        for fails in [false, true] {
            let gate = HTTPGate()
            let transport = RecordingTextbookTransport { request, index in
                if index == 0 { return try sessionReply(request) }
                await gate.pause() // Intentionally ignores cancellation.
                if fails { throw URLError(.badServerResponse) }
                return try jsonReply(request, ["status": "complete", "draft": f.envelope(review: false)])
            }
            let client = try LocalTextbookGenerationClient(baseURL: baseURL, transport: transport)
            let operation = Task { try await client.generate(f.request) }
            await gate.waitForArrival(); operation.cancel(); await gate.release()
            do { _ = try await operation.value; XCTFail("Cancelled response exposed") }
            catch { XCTAssertTrue(error is CancellationError) }
            let count = await transport.requests.count
            XCTAssertEqual(count, 2)
        }
    }
}

private actor RemoteAuthStorage: NativeSessionStorage {
    var value: Data?
    func load(origin: String) -> Data? { value }
    func save(_ data: Data, origin: String) { value = data }
    func remove(origin: String) { value = nil }
}
@MainActor
final class RemoteTextbookGenerationClientTests: XCTestCase {
    private func login(_ auth: NativeAuthenticationClient) async throws {
        let attempt = try await auth.beginSignIn()
        let state = URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
        try await auth.completeSignIn(attempt, callback: URL(string: "work.tqer39.tsumikitext:/auth/callback?state=\(state)&code=\(String(repeating: "c", count: 43))")!)
    }
    private nonisolated static func exchange(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        try jsonReply(request, ["token": String(repeating: "t", count: 43), "id": UUID().uuidString,
            "accountID": String(repeating: "a", count: 64), "expiresAt": Date().addingTimeInterval(3500).timeIntervalSince1970 * 1000])
    }
    func testAuthenticatedBothStagesPreserveBytesAndDoNotReuseSessionAcrossRelogin() async throws {
        let f = try HTTPFixture.load()
        let transport = RecordingTextbookTransport { request, _ in
            let path = request.url!.path
            if path == "/api/native/exchange" { return try Self.exchange(request) }
            if path == "/api/native/logout" { return try jsonReply(request, [:]) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "t", count: 43))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            if path == "/api/session" { return try sessionReply(request, token: Data(repeating: 1, count: 32).base64EncodedString()) }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body["requestData"], f.requestData.base64EncodedString())
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://app.test")
            return try jsonReply(request, ["status": "complete", "draft": f.envelope(review: path.hasSuffix("review"))])
        }
        let auth = try NativeAuthenticationClient(origin: URL(string: "https://app.test")!, transport: transport, storage: RemoteAuthStorage())
        let remote = RemoteTextbookGenerationClient(authentication: auth)
        try await login(auth); await remote.setSession(await auth.metadata)
        let candidate = try await remote.generate(f.request)
        let reviewed = try await remote.review(candidate, for: f.request)
        XCTAssertEqual(reviewed.data, f.reviewData)
        try await auth.signOut(); try await login(auth)
        let before = await transport.requests.count
        do { _ = try await remote.generate(f.request); XCTFail("stale window must not dispatch") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .expired) }
        let after = await transport.requests.count
        XCTAssertEqual(after, before)
        await remote.setSession(await auth.metadata)
        do { _ = try await remote.review(candidate, for: f.request); XCTFail("old candidate must be explicitly replayed first") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .expired) }
    }
    func testChangingSessionWhileCSRFIsPendingCannotSendTheOldSourceUnderTheNewLogin() async throws {
        let gate = HTTPGate()
        let transport = RecordingTextbookTransport { request, _ in
            if request.url!.path == "/api/native/exchange" { return try Self.exchange(request) }
            if request.url!.path == "/api/session" { await gate.pause(); return try sessionReply(request, token: Data(repeating: 1, count: 32).base64EncodedString()) }
            return try jsonReply(request, [:])
        }
        let auth = try NativeAuthenticationClient(origin: URL(string: "https://app.test")!, transport: transport, storage: RemoteAuthStorage())
        let remote = RemoteTextbookGenerationClient(authentication: auth)
        try await login(auth); await remote.setSession(await auth.metadata)
        let f = try HTTPFixture.load(), pending = Task { try await remote.generate(f.request) }
        await gate.waitForArrival()
        try await auth.signOut(); try await login(auth); await remote.setSession(await auth.metadata)
        await gate.release()
        do { _ = try await pending.value; XCTFail("must discard old lease") } catch {}
        let paths = await transport.requests.map { $0.url!.path }
        XCTAssertFalse(paths.contains("/api/textbooks/generate"))
    }
}
