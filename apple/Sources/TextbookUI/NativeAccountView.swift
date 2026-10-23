import SwiftUI
import AuthenticationServices
import TextbookCore

@MainActor
public protocol NativeLoginBrowser: AnyObject {
    func authenticate(url: URL, callbackScheme: String, ephemeral: Bool) async throws -> URL
    func cancel()
}

@MainActor
protocol NativeWebAuthenticationSession: AnyObject {
    var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)? { get set }
    var prefersEphemeralWebBrowserSession: Bool { get set }
    func start() -> Bool
    func cancel()
}
extension ASWebAuthenticationSession: NativeWebAuthenticationSession {}

@MainActor
public final class SystemNativeLoginBrowser: NSObject, NativeLoginBrowser {
    typealias SessionFactory = (URL, String, @escaping @Sendable (URL?, (any Error)?) -> Void) -> any NativeWebAuthenticationSession
    weak var window: ASPresentationAnchor?
    private let makeSession: SessionFactory
    private var session: (any NativeWebAuthenticationSession)?
    private var presentation: Presentation?
    private var pending: (UUID, CheckedContinuation<URL, any Error>)?
    public override init() {
        makeSession = { url, scheme, completion in
            ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: completion)
        }
        super.init()
    }
    init(makeSession: @escaping SessionFactory) { self.makeSession = makeSession; super.init() }
    public func authenticate(url: URL, callbackScheme: String, ephemeral: Bool) async throws -> URL {
        guard pending == nil else { throw NativeAuthenticationError.busy }
        guard let window else { throw NativeAuthenticationError.unavailable }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = (id, continuation)
                // The system can call back on an XPC queue. Explicitly Sendable
                // prevents Swift 6 from inheriting MainActor isolation here.
                let session = makeSession(url, callbackScheme) { @Sendable [weak self] url, error in
                    Task { @MainActor in self?.finish(id, url: url, error: error) }
                }
                let presentation = Presentation(window)
                self.session = session; self.presentation = presentation
                session.presentationContextProvider = presentation
                session.prefersEphemeralWebBrowserSession = ephemeral
                if !session.start() { finish(id, url: nil, error: NativeAuthenticationError.unavailable) }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.cancel(id) } }
    }
    public func cancel() { if let id = pending?.0 { cancel(id) } }
    private func cancel(_ id: UUID) {
        guard pending?.0 == id else { return }
        session?.cancel()
        // Do not depend on a browser callback after programmatic cancellation.
        // Any later callback is ignored by the operation ID in finish().
        finish(id, url: nil, error: NativeAuthenticationError.cancelled)
    }
    private func finish(_ id: UUID, url: URL?, error: (any Error)?) {
        guard let pending, pending.0 == id else { return }
        self.pending = nil; session = nil; presentation = nil
        if let url, error == nil { pending.1.resume(returning: url) }
        else { pending.1.resume(throwing: (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin ? NativeAuthenticationError.cancelled : (error ?? NativeAuthenticationError.invalidCallback)) }
    }
    private final class Presentation: NSObject, ASWebAuthenticationPresentationContextProviding {
        let window: ASPresentationAnchor
        init(_ window: ASPresentationAnchor) { self.window = window }
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
    }
}

enum NativeAccountPhase: String {
    case unconfigured = "アカウント接続は準備中です"
    case signedOut = "ログインしていません"
    case restoring = "ログイン情報を確認中"
    case signingIn = "ブラウザーでログイン中"
    case cancelling = "ログインの中止を待っています"
    case signedIn = "ログイン済み"
    case signingOut = "ログアウト中"
}

@MainActor
final class NativeAccountModel: ObservableObject {
    @Published private(set) var phase: NativeAccountPhase
    @Published private(set) var metadata: NativeSessionMetadata?
    @Published private(set) var message: String?
    @Published var ephemeral = true
    let client: NativeAuthenticationClient?
    let browser: any NativeLoginBrowser
    private let remote: RemoteTextbookGenerationClient?
    private let willChange: () -> Bool
    private let didChange: (Bool) -> Void
    private var operation: Task<Void, Never>?
    private var restored = false
    var isWorking: Bool { operation != nil }
    var canCancel: Bool { phase == .signingIn }
    init(client: NativeAuthenticationClient?, remote: RemoteTextbookGenerationClient?, browser: any NativeLoginBrowser,
         willChange: @escaping () -> Bool = { true }, didChange: @escaping (Bool) -> Void = { _ in }) {
        self.client = client; self.remote = remote; self.browser = browser
        self.willChange = willChange; self.didChange = didChange; phase = client == nil ? .unconfigured : .signedOut
    }
    func restore() {
        guard !restored, operation == nil, let client else { return }; restored = true; phase = .restoring
        operation = Task { [self] in
            defer { operation = nil }
            do { try await client.restore(); await apply(await client.metadata) }
            catch { message = error.localizedDescription; phase = .signedOut }
        }
    }
    func signIn() {
        guard operation == nil, let client, allowChange() else { return }
        phase = .signingIn; metadata = nil; didChange(false); message = nil
        let ephemeral = ephemeral
        operation = Task { [self] in
            defer { operation = nil }
            var attempt: NativeLoginAttempt?
            do {
                let value = try await client.beginSignIn(); attempt = value
                let callback = try await browser.authenticate(url: value.authorizationURL, callbackScheme: NativeLoginAttempt.callbackScheme, ephemeral: ephemeral)
                try Task.checkCancellation()
                try await client.completeSignIn(value, callback: callback)
                await apply(await client.metadata)
            } catch {
                if let attempt { await client.cancelSignIn(attempt) }
                metadata = nil; didChange(false); phase = .signedOut
                message = Task.isCancelled || error as? NativeAuthenticationError == .cancelled ? "ログインを中止しました。" : error.localizedDescription
            }
        }
    }
    func cancel() {
        guard canCancel else { return }
        phase = .cancelling; browser.cancel(); operation?.cancel()
    }
    func signOut() {
        guard operation == nil, let client, allowChange() else { return }
        phase = .signingOut; metadata = nil; didChange(false); message = nil
        operation = Task { [self] in
            defer { operation = nil; phase = .signedOut }
            await remote?.setSession(nil)
            do { try await client.signOut() } catch { message = error.localizedDescription }
        }
    }
    func refresh() async {
        guard operation == nil, let client else { return }
        await apply(await client.metadata)
    }
    func prepareForGeneration() async -> Bool {
        guard operation == nil else { return false }
        let before = metadata
        await refresh()
        return metadata != nil && metadata == before
    }
    private func allowChange() -> Bool {
        guard willChange() else { message = "教材の保存が終わってから、ログイン情報を変更してください。"; return false }
        return true
    }
    private func apply(_ value: NativeSessionMetadata?) async {
        if metadata != value, !allowChange() { return }
        await remote?.setSession(value)
        metadata = value; didChange(value != nil); phase = value == nil ? .signedOut : .signedIn
    }
    func waitForOperation() async { await operation?.value }
}

struct NativeAccountView: View {
    @ObservedObject var model: NativeAccountModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(model.phase.rawValue).font(.headline).accessibilityIdentifier("account-phase")
                    if let origin = model.client?.origin { Text(origin.absoluteString).font(.caption).textSelection(.enabled) }
                    if let metadata = model.metadata { Text("有効期限: " + metadata.expiresAt.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                    if let message = model.message { Text(message).foregroundStyle(.red).accessibilityIdentifier("account-message") }
                }
                Section {
                    if model.metadata == nil {
                        Toggle("ブラウザーのログイン情報を共有しない", isOn: $model.ephemeral).disabled(model.isWorking)
                        Button("Googleでログイン") { model.signIn() }.disabled(model.client == nil || model.isWorking)
                            .accessibilityIdentifier("native-sign-in")
                    } else {
                        Button("ログアウト") { model.signOut() }.disabled(model.isWorking).accessibilityIdentifier("native-sign-out")
                    }
                    if model.isWorking { ProgressView(model.phase.rawValue) }
                    if model.canCancel { Button("ログインを中止") { model.cancel() }.accessibilityIdentifier("cancel-native-sign-in") }
                    if model.phase == .cancelling { Text("画面を閉じて読書に戻れます。前の操作が終わるまで再試行できません。") }
                } footer: {
                    Text("GoogleのIDとメールで本人確認します。記事・教材・回答履歴をログインのために送信しません。ログイン後も、教材生成の利用設定と出典の確認が必要です。")
                }
                Section { Text("保存済みの記事と教材はログインせずに読めます。読書履歴のクラウド同期は行っていません。") }
            }
            .formStyle(.grouped)
            .navigationTitle("アカウント")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(model.canCancel ? "中止して閉じる" : "閉じる") { model.cancel(); dismiss() }.accessibilityIdentifier("close-native-account") } }
            .background { if let browser = model.browser as? SystemNativeLoginBrowser { NativeLoginAnchor(browser: browser).frame(width: 0, height: 0) } }
        }
        .task { await model.refresh() }
        .onDisappear { model.cancel() }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 430)
        #endif
    }
}

#if os(macOS)
private struct NativeLoginAnchor: NSViewRepresentable {
    let browser: SystemNativeLoginBrowser
    func makeNSView(context: Context) -> Anchor { Anchor(browser) }
    func updateNSView(_ view: Anchor, context: Context) { view.browser = browser; browser.window = view.window }
    final class Anchor: NSView {
        var browser: SystemNativeLoginBrowser
        init(_ browser: SystemNativeLoginBrowser) { self.browser = browser; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); browser.window = window }
    }
}
#else
private struct NativeLoginAnchor: UIViewRepresentable {
    let browser: SystemNativeLoginBrowser
    func makeUIView(context: Context) -> Anchor { Anchor(browser) }
    func updateUIView(_ view: Anchor, context: Context) { view.browser = browser; browser.window = view.window }
    final class Anchor: UIView {
        var browser: SystemNativeLoginBrowser
        init(_ browser: SystemNativeLoginBrowser) { self.browser = browser; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func didMoveToWindow() { super.didMoveToWindow(); browser.window = window }
    }
}
#endif
