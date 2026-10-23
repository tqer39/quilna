import Foundation
import XCTest
import TextbookCore
@testable import TextbookUI

@MainActor
private final class BrowserFixture: NativeLoginBrowser {
    var blocked = true
    var calls = 0
    var cancellations = 0
    private var callback: URL?
    private var continuation: CheckedContinuation<URL, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    func authenticate(url: URL, callbackScheme: String, ephemeral: Bool) async throws -> URL {
        calls += 1
        XCTAssertTrue(ephemeral)
        XCTAssertEqual(callbackScheme, NativeLoginAttempt.callbackScheme)
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
        let result = URL(string: "\(callbackScheme):/auth/callback?state=\(state)&code=\(String(repeating: "c", count: 43))")!
        callback = result
        if !blocked { return result }
        return await withCheckedContinuation { continuation = $0; arrival?.resume(); arrival = nil }
    }
    func cancel() { cancellations += 1 } // Deliberately ignores cancellation.
    func started() async { if calls > 0 { return }; await withCheckedContinuation { arrival = $0 } }
    func release() { if let callback { continuation?.resume(returning: callback); continuation = nil } }
}
private actor AccountStorage: NativeSessionStorage {
    var data: Data?
    func load(origin: String) -> Data? { data }
    func save(_ data: Data, origin: String) { self.data = data }
    func remove(origin: String) { data = nil }
}
private actor AccountHTTP: TextbookHTTPTransport {
    var paths: [String] = []
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        paths.append(request.url!.path)
        let body: [String: Any] = request.url!.path.hasSuffix("exchange") ?
            ["token": String(repeating: "t", count: 43), "id": UUID().uuidString, "accountID": String(repeating: "a", count: 64), "expiresAt": Date().addingTimeInterval(3500).timeIntervalSince1970 * 1000] : [:]
        return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}
@MainActor
final class NativeAccountModelTests: XCTestCase {
    func testCancelCloseRetainsBusyUntilUncooperativeBrowserReturnsAndThenAllowsLoginLogout() async throws {
        let browser = BrowserFixture(), storage = AccountStorage(), http = AccountHTTP()
        let client = try NativeAuthenticationClient(origin: URL(string: "https://app.test")!, transport: http, storage: storage)
        let remote = RemoteTextbookGenerationClient(authentication: client)
        let model = NativeAccountModel(client: client, remote: remote, browser: browser)
        model.signIn(); await browser.started()
        XCTAssertEqual(model.phase, .signingIn)
        model.cancel()
        XCTAssertEqual(model.phase, .cancelling)
        XCTAssertTrue(model.isWorking)
        model.signIn(); XCTAssertEqual(browser.calls, 1)
        browser.release(); await model.waitForOperation()
        XCTAssertEqual(model.phase, .signedOut); XCTAssertNil(model.metadata)
        let paths = await http.paths
        XCTAssertTrue(paths.isEmpty)
        browser.blocked = false
        model.signIn(); await model.waitForOperation()
        XCTAssertEqual(model.phase, .signedIn); XCTAssertNotNil(model.metadata)
        model.signOut(); await model.waitForOperation()
        XCTAssertEqual(model.phase, .signedOut)
        let data = await storage.data
        XCTAssertNil(data)
    }
    func testUnconfiguredAndAlreadySavingCannotStartAuthentication() throws {
        let browser = BrowserFixture()
        let empty = NativeAccountModel(client: nil, remote: nil, browser: browser)
        empty.restore(); empty.signIn()
        XCTAssertEqual(empty.phase, .unconfigured); XCTAssertEqual(browser.calls, 0)
        let client = try NativeAuthenticationClient(origin: URL(string: "https://app.test")!, transport: AccountHTTP(), storage: AccountStorage())
        let saving = NativeAccountModel(client: client, remote: nil, browser: browser, willChange: { false })
        saving.signIn()
        XCTAssertFalse(saving.isWorking)
        XCTAssertEqual(browser.calls, 0)
        XCTAssertTrue(saving.message?.contains("保存") == true)
    }
}
