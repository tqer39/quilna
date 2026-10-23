import AuthenticationServices
import XCTest
import TextbookCore
@testable import TextbookUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
private final class WebSessionFixture: NativeWebAuthenticationSession {
    var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)?
    var prefersEphemeralWebBrowserSession = false
    let completion: @Sendable (URL?, (any Error)?) -> Void
    var starts = 0
    var cancellations = 0
    var started: CheckedContinuation<Void, Never>?
    init(_ completion: @escaping @Sendable (URL?, (any Error)?) -> Void) { self.completion = completion }
    func start() -> Bool { starts += 1; started?.resume(); started = nil; return true }
    func cancel() { cancellations += 1 } // Does not invoke completion.
    func waitUntilStarted() async {
        if starts > 0 { return }
        await withCheckedContinuation { started = $0 }
    }
}

@MainActor
final class SystemNativeLoginBrowserTests: XCTestCase {
    func testBackgroundCallbackAndProgrammaticCancelWithoutSystemCallbackDoNotHangOrFinishNewSession() async throws {
        #if os(macOS)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        #else
        let window = UIWindow()
        #endif
        var sessions: [WebSessionFixture] = []
        let browser = SystemNativeLoginBrowser { _, _, completion in
            let session = WebSessionFixture(completion); sessions.append(session); return session
        }
        browser.window = window
        let url = URL(string: "https://app.test/api/native/authorize")!
        let callback = URL(string: "work.tqer39.tsumikitext:/auth/callback?code=synthetic")!
        let first = Task { try await browser.authenticate(url: url, callbackScheme: "work.tqer39.tsumikitext", ephemeral: true) }
        // The factory runs on MainActor before suspension; yield until it starts.
        while sessions.isEmpty { await Task.yield() }
        await sessions[0].waitUntilStarted()
        XCTAssertTrue(sessions[0].prefersEphemeralWebBrowserSession)
        XCTAssertNotNil(sessions[0].presentationContextProvider)
        let finishFirst = sessions[0].completion
        await Task.detached { finishFirst(callback, nil) }.value
        let firstResult = try await first.value
        XCTAssertEqual(firstResult, callback)

        let second = Task { try await browser.authenticate(url: url, callbackScheme: "work.tqer39.tsumikitext", ephemeral: false) }
        while sessions.count < 2 { await Task.yield() }
        await sessions[1].waitUntilStarted()
        browser.cancel()
        do { _ = try await second.value; XCTFail("Programmatic cancellation must finish without a system callback") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .cancelled) }
        XCTAssertEqual(sessions[1].cancellations, 1)

        let third = Task { try await browser.authenticate(url: url, callbackScheme: "work.tqer39.tsumikitext", ephemeral: false) }
        while sessions.count < 3 { await Task.yield() }
        await sessions[2].waitUntilStarted()
        let late = sessions[1].completion
        await Task.detached { late(callback, nil) }.value
        // A duplicate old response must not clear the currently running session.
        do { _ = try await browser.authenticate(url: url, callbackScheme: "work.tqer39.tsumikitext", ephemeral: true); XCTFail("New session remains busy") }
        catch { XCTAssertEqual(error as? NativeAuthenticationError, .busy) }
        let finishThird = sessions[2].completion
        await Task.detached { finishThird(callback, nil) }.value
        let thirdResult = try await third.value
        XCTAssertEqual(thirdResult, callback)
    }
}
