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
