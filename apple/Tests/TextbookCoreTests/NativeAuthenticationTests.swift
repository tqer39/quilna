import Foundation
import CryptoKit
import XCTest
import TextbookCore

final class NativeAuthenticationTests: XCTestCase {
    private let origin = URL(string: "https://app.test")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func callback(_ attempt: NativeLoginAttempt, extra: String = "") -> URL {
        let state = URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
        return URL(string: "work.tqer39.tsumikitext:/auth/callback?state=\(state)&code=\(String(repeating: "c", count: 43))\(extra)")!
    }
    private func reply() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["token": String(repeating: "t", count: 43), "id": UUID().uuidString,
            "accountID": String(repeating: "a", count: 64), "expiresAt": now.addingTimeInterval(3600).timeIntervalSince1970 * 1000])
    }
    private func client(_ transport: AuthMock, _ store: AuthStore) throws -> NativeAuthenticationClient {
        let date = now
        return try NativeAuthenticationClient(origin: origin, transport: transport, storage: store, now: { date })
    }
    func testPKCECallbackSessionStorageRestoreAndScopedRequests() async throws {
        let raw = try reply(), store = AuthStore()
        let transport = AuthMock { request in (raw, 200) }
        let auth = try client(transport, store), attempt = try await auth.beginSignIn()
        XCTAssertEqual(attempt.authorizationURL.host, "app.test")
        XCTAssertEqual(attempt.authorizationURL.path, "/api/native/authorize")
        XCTAssertFalse(String(describing: attempt).contains("challenge="))
        try await auth.completeSignIn(attempt, callback: callback(attempt))
        let requests = await transport.requests
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[0].httpBody)) as? [String: String])
        XCTAssertEqual(Set(body.keys), ["code", "verifier", "state"])
        let challenge = Data(SHA256.hash(data: Data(try XCTUnwrap(body["verifier"]).utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "challenge" }?.value, challenge)
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Origin"), "https://app.test")
        let restored = try client(transport, store)
        try await restored.restore()
        let metadata = await restored.metadata
        XCTAssertEqual(metadata?.accountID, String(repeating: "a", count: 64))
        _ = try await restored.authorizedData(path: "api/session", method: "GET")
        let authorized = await transport.requests.last
        XCTAssertEqual(authorized?.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "t", count: 43))
        do { _ = try await restored.authorizedData(path: "api/credentials/openai", method: "GET"); XCTFail("must deny scope") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .invalidResponse) }
    }
    func testWrongOriginsCallbacksAndExpiredSessionsDoNotAdoptAuthentication() async throws {
        for value in ["http://app.test", "https://user:pass@app.test", "https://app.test/path", "https://app.test?x=1", "https://app.test:444"] {
            XCTAssertThrowsError(try NativeAuthenticationClient(origin: URL(string: value)!))
        }
        for suffix in ["&code=duplicate", "#fragment"] {
            let store = AuthStore(), transport = AuthMock { _ in throw NativeAuthenticationError.unavailable }
            let auth = try client(transport, store), attempt = try await auth.beginSignIn()
            do { try await auth.completeSignIn(attempt, callback: callback(attempt, extra: suffix)); XCTFail("must reject callback") }
            catch { XCTAssertEqual(error as? NativeAuthenticationError, .invalidCallback) }
            let count = await transport.requests.count
            XCTAssertEqual(count, 0)
        }
        let raw = try reply(), store = AuthStore(), transport = AuthMock { request in (request.url!.path == "/api/session" ? Data("{}".utf8) : raw, request.url!.path == "/api/session" ? 401 : 200) }
        let auth = try client(transport, store), attempt = try await auth.beginSignIn()
        try await auth.completeSignIn(attempt, callback: callback(attempt))
        do { _ = try await auth.authorizedData(path: "api/session", method: "GET"); XCTFail("must expire") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .expired) }
        let metadata = await auth.metadata, stored = await store.data
        XCTAssertNil(metadata); XCTAssertNil(stored)
    }
    func testCancelledExchangeDiscardsLateSuccessAndErrorAndBlocksOverlappingLogin() async throws {
        for fails in [false, true] {
            let raw = try reply(), gate = AuthGate(), store = AuthStore()
            let transport = AuthMock { request in
                if request.url!.path == "/api/native/exchange" {
                    await gate.enter()
                    if fails { throw NativeAuthenticationError.unavailable }
                }
                return (raw, 200)
            }
            let auth = try client(transport, store), attempt = try await auth.beginSignIn(), url = callback(attempt)
            let pending = Task { try await auth.completeSignIn(attempt, callback: url) }
            await gate.started()
            await auth.cancelSignIn()
            do { _ = try await auth.beginSignIn(); XCTFail("must await old exchange") }
            catch { XCTAssertEqual(error as? NativeAuthenticationError, .busy) }
            await gate.release()
            do { try await pending.value; XCTFail("must discard old result") }
            catch { XCTAssertEqual(error as? NativeAuthenticationError, .superseded) }
            let stored = await store.data, metadata = await auth.metadata, requests = await transport.requests
            XCTAssertNil(stored); XCTAssertNil(metadata)
            XCTAssertEqual(requests.count, fails ? 1 : 2)
            if !fails { XCTAssertEqual(requests.last?.url?.path, "/api/native/logout") }
            _ = try await auth.beginSignIn()
        }
    }
    func testSaveFailureRevokesIssuedSessionAndLogoutFailureDoesNotKeepLocalAccess() async throws {
        let raw = try reply(), store = AuthStore(), transport = AuthMock { _ in (raw, 200) }
        await store.failSave()
        let auth = try client(transport, store), attempt = try await auth.beginSignIn()
        do { try await auth.completeSignIn(attempt, callback: callback(attempt)); XCTFail("must stop if secure storage fails") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .storageUnavailable) }
        let requests = await transport.requests, stored = await store.data
        XCTAssertEqual(requests.last?.url?.path, "/api/native/logout"); XCTAssertNil(stored)

        let goodStore = AuthStore(), logoutFails = AuthMock { request in (raw, request.url!.path == "/api/native/logout" ? 503 : 200) }
        let next = try client(logoutFails, goodStore), nextAttempt = try await next.beginSignIn()
        try await next.completeSignIn(nextAttempt, callback: callback(nextAttempt))
        do { try await next.signOut(); XCTFail("must report unconfirmed revocation") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .logoutUnconfirmed) }
        let metadata = await next.metadata, data = await goodStore.data
        XCTAssertNil(metadata); XCTAssertNil(data)
    }
    func testLateSecureWriteAndConcurrentLogoutCannotRestoreADeletedSession() async throws {
        let raw = try reply(), saveGate = AuthGate(), removeGate = AuthGate(), store = AuthStore()
        let transport = AuthMock { _ in (raw, 200) }
        let auth = try client(transport, store), attempt = try await auth.beginSignIn(), url = callback(attempt)
        await store.setSaveGate(saveGate)
        let exchange = Task { try await auth.completeSignIn(attempt, callback: url) }
        await saveGate.started()
        await auth.cancelSignIn()
        await store.setRemoveGate(removeGate)
        let logout = Task { try await auth.signOut() }
        await removeGate.started()
        await saveGate.release()
        do { try await exchange.value; XCTFail("cancelled secure write must not adopt") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .superseded) }
        do { _ = try await auth.beginSignIn(); XCTFail("old logout removal still in flight") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .busy) }
        await removeGate.release()
        try await logout.value
        let data = await store.data, metadata = await auth.metadata
        XCTAssertNil(data); XCTAssertNil(metadata)
        _ = try await auth.beginSignIn()
    }
    func testRedirectOversizedAuthResponseAndStorageForAnotherOriginAreRejected() async throws {
        let raw = try reply()
        for transport in [AuthMock(redirectTo: URL(string: "https://other.test/")) { _ in (raw, 200) },
                          AuthMock { _ in (Data(repeating: 32, count: 4097), 200) }] {
            let store = AuthStore(), auth = try client(transport, store), attempt = try await auth.beginSignIn()
            do { try await auth.completeSignIn(attempt, callback: callback(attempt)); XCTFail("untrusted response must fail") }
            catch { XCTAssertEqual(error as? NativeAuthenticationError, .invalidResponse) }
            let data = await store.data
            XCTAssertNil(data)
        }
        let store = AuthStore(), transport = AuthMock { _ in (raw, 200) }
        let auth = try client(transport, store), attempt = try await auth.beginSignIn()
        try await auth.completeSignIn(attempt, callback: callback(attempt))
        let date = now
        let other = try NativeAuthenticationClient(origin: URL(string: "https://other.test")!, transport: transport, storage: store, now: { date })
        do { try await other.restore(); XCTFail("origin binding must hold") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .invalidResponse) }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }
    func testDismissingCompletedLoginDoesNotInvalidateAnAuthorizedRead() async throws {
        let raw = try reply(), gate = AuthGate(), store = AuthStore()
        let transport = AuthMock { request in
            if request.url?.path == "/api/budget" { await gate.enter() }
            return (raw, 200)
        }
        let auth = try client(transport, store), attempt = try await auth.beginSignIn()
        try await auth.completeSignIn(attempt, callback: callback(attempt))
        let read = Task { try await auth.authorizedData(path: "api/budget", method: "GET") }
        await gate.started()
        await auth.cancelSignIn()
        await gate.release()
        let result = try await read.value
        XCTAssertEqual(result.1.statusCode, 200)
        let metadata = await auth.metadata
        XCTAssertNotNil(metadata)
    }
}

private actor AuthStore: NativeSessionStorage {
    var data: Data?
    var saveFails = false
    var saveGate: AuthGate?
    var removeGate: AuthGate?
    func setSaveGate(_ gate: AuthGate) { saveGate = gate }
    func setRemoveGate(_ gate: AuthGate) { removeGate = gate }
    func failSave() { saveFails = true }
    func load(origin: String) -> Data? { data }
    func save(_ data: Data, origin: String) async throws {
        if let gate = saveGate { saveGate = nil; await gate.enter() }
        if saveFails { throw NativeAuthenticationError.storageUnavailable }; self.data = data
    }
    func remove(origin: String) async {
        if let gate = removeGate { removeGate = nil; await gate.enter() }
        data = nil
    }
}
private actor AuthMock: TextbookHTTPTransport {
    var requests: [URLRequest] = []
    let handler: @Sendable (URLRequest) async throws -> (Data, Int)
    let redirectTo: URL?
    init(redirectTo: URL? = nil, _ handler: @escaping @Sendable (URLRequest) async throws -> (Data, Int)) { self.redirectTo = redirectTo; self.handler = handler }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (data, status) = try await handler(request)
        return (data, HTTPURLResponse(url: redirectTo ?? request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}
private actor AuthGate {
    var didStart = false
    var startedWaiter: CheckedContinuation<Void, Never>?
    var blocked: CheckedContinuation<Void, Never>?
    func enter() async { didStart = true; startedWaiter?.resume(); startedWaiter = nil; await withCheckedContinuation { blocked = $0 } }
    func started() async { if didStart { return }; await withCheckedContinuation { startedWaiter = $0 } }
    func release() { blocked?.resume(); blocked = nil }
}
