import SwiftUI
import TextbookCore

enum TextbookGenerationPhase: String {
    case editing = "出典を選択"
    case preview = "依頼内容を確認"
    case generating = "教材を生成中"
    case reviewing = "内容と問題を独立検証中"
    case saving = "検証済み教材を保存中"
    case cancelling = "中止を待っています"
    case cancelled = "中止しました"
    case failed = "完了できませんでした"
    case completed = "教材を保存しました"
}

@MainActor
final class TextbookGenerationModel: ObservableObject {
    @Published private(set) var phase: TextbookGenerationPhase = .editing
    @Published private(set) var message: String?
    @Published private(set) var request: PreparedGenerationRequest?
    @Published private(set) var result: GeneratedTextbookRecord?
    @Published private(set) var isRunning = false
    @Published private(set) var isLoadingSources = false
    @Published private(set) var sourceFailure: String?
    @Published private(set) var addingSource = false
    @Published private(set) var articles: [FeedArticle] = []
    @Published private(set) var sources: [GenerationSource] = []
    @Published var learningGoal = ""
    @Published private(set) var isConnected: Bool
    let destination: URL?
    private let dataDirectory: URL?
    private let generator: any TextbookDraftGenerating
    private let reviewer: any TextbookDraftReviewing
    private var store: (any GeneratedTextbookStoring)?
    private var sourceStore: (any FeedLibraryStoring)?
    private var operation: Task<Void, Never>?
    private var pendingRecord: GeneratedTextbookRecord?
    private var bookID = UUID()
    private var discardAfterCancellation = false

    init(dataDirectory: URL? = nil, store: (any GeneratedTextbookStoring)? = nil,
         sourceStore: (any FeedLibraryStoring)? = nil,
         generator: any TextbookDraftGenerating = DisconnectedTextbookGeneration(),
         reviewer: any TextbookDraftReviewing = DisconnectedTextbookGeneration(), isConnected: Bool = false, destination: URL? = nil) {
        self.dataDirectory = dataDirectory; self.store = store; self.sourceStore = sourceStore
        self.generator = generator; self.reviewer = reviewer; self.isConnected = isConnected; self.destination = destination
    }

    var canCancel: Bool { phase == .generating || phase == .reviewing }
    var canClose: Bool { !addingSource && (!isRunning || canCancel || phase == .cancelling) }
    var canRetry: Bool { !isRunning && request != nil && (phase == .failed || phase == .cancelled) }
    var retryIsSaveOnly: Bool { pendingRecord != nil }

    func loadSources() async {
        guard !isLoadingSources else { return }
        isLoadingSources = true
        defer { isLoadingSources = false }
        do {
            if sourceStore == nil {
                let directory = try Self.directory(dataDirectory)
                sourceStore = try await Task.detached(priority: .utility) {
                    try FeedLibraryStore(directory: directory, deferSearchPreparation: true)
                }.value
            }
            guard let sourceStore else { throw FeedError.unavailable }
            let recent = try await sourceStore.articles(feedID: nil, limit: 2_000)
            let bookmarked = try await sourceStore.bookmarkedArticles(limit: 2_000)
            var seen = Set<String>()
            articles = (bookmarked + recent).filter { seen.insert($0.id).inserted }
            sourceFailure = nil
        } catch { sourceFailure = error.localizedDescription }
    }

    func addSource(_ article: FeedArticle, excerpt: String) async {
        guard !isRunning, !addingSource, request == nil, sources.count < 3,
              !sources.contains(where: { $0.articleID == article.id }), let sourceStore else { return }
        addingSource = true
        defer { addingSource = false }
        do {
            let translation = try await sourceStore.translation(articleID: article.id, targetLanguage: "ja")
            let snapshot = try GenerationSource(article: article, excerpt: excerpt, translation: translation)
            sources.append(snapshot)
            message = nil
        } catch { message = error.localizedDescription }
    }

    func removeSource(_ id: UUID) {
        guard !isRunning, !addingSource, request == nil else { return }
        sources.removeAll { $0.id == id }
    }

    func prepare() {
        guard !isRunning, !addingSource else { return }
        do { try prepare(GenerationRequest(learningGoal: learningGoal, sources: sources)) }
        catch { message = error.localizedDescription }
    }

    func prepare(_ value: GenerationRequest) throws {
        guard !isRunning, !addingSource else { return }
        request = try PreparedGenerationRequest(value)
        pendingRecord = nil; result = nil; message = nil; phase = .preview
        bookID = UUID()
    }

    func edit() {
        guard !isRunning else { return }
        request = nil; pendingRecord = nil; result = nil; message = nil; phase = .editing
    }

    func start() {
        guard !isRunning, [.preview, .failed, .cancelled].contains(phase), let request else { return }
        guard isConnected || pendingRecord != nil else {
            phase = .failed; message = GenerationError.notConfigured.localizedDescription; return
        }
        isRunning = true
        message = nil
        let recordToRetry = pendingRecord
        phase = recordToRetry == nil ? .generating : .saving
        // Keep the running handle until even a cancellation-ignoring provider
        // returns. Neither retry nor a different preview can overlap this call.
        operation = Task { [self] in
            defer {
                isRunning = false; operation = nil
                if discardAfterCancellation { discardAfterCancellation = false; edit() }
            }
            do {
                if store == nil {
                    let url = try Self.directory(dataDirectory).appendingPathComponent("textbooks.sqlite")
                    store = try await Task.detached(priority: .utility) { try GeneratedTextbookStore(url: url) }.value
                }
                guard let store else { throw GeneratedTextbookStoreError.unavailable }
                let record: GeneratedTextbookRecord
                if let recordToRetry { record = recordToRetry }
                else {
                    try Task.checkCancellation()
                    let candidate = try await generator.generate(request)
                    try Task.checkCancellation()
                    guard candidate.draft.requestDigest == request.digest else { throw GenerationError.reviewMismatch }
                    phase = .reviewing
                    let response = try await reviewer.review(candidate, for: request)
                    try Task.checkCancellation()
                    let reviewed = try ReviewedTextbookDraft(request: request, candidate: candidate, response: response)
                    record = try GeneratedTextbookRecord(reviewed: reviewed, bookID: bookID)
                }
                try Task.checkCancellation()
                pendingRecord = record
                phase = .saving
                // Once submitted, a commit may succeed. Report the actual result;
                // cancellation is offered only before this persistence boundary.
                try await store.save(record, expectedPreviousVersion: 0)
                result = record; pendingRecord = nil; phase = .completed
            } catch {
                if Task.isCancelled { phase = .cancelled; message = "中止後に届いた生成・検証結果は保存していません。" + (destination == nil ? "" : "サーバー側の処理と費用予約は別に確認してください。") }
                else { phase = .failed; message = error.localizedDescription }
            }
        }
    }

    func cancel() {
        guard canCancel else { return }
        phase = .cancelling
        operation?.cancel()
    }
    func setConnectionAvailable(_ available: Bool) { isConnected = available }
    func authenticationWillChange() -> Bool {
        guard phase != .saving else { return false }
        isConnected = false
        if isRunning { discardAfterCancellation = true; cancel() }
        else if pendingRecord == nil && phase != .completed { edit() }
        return true
    }

    // Closing the presentation must not depend on a transport honoring cancellation.
    // Keep the operation handle so reopening cannot start an overlapping request.
    func requestClose() -> Bool {
        guard canClose else { return false }
        cancel()
        return true
    }

    func waitForOperation() async { await operation?.value }

    nonisolated static func directory(_ provided: URL?) throws -> URL {
        if let provided { return provided }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("TsumikiText", isDirectory: true)
    }
}
