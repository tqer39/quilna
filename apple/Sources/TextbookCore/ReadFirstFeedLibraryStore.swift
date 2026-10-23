import Foundation

public enum FeedLibraryValidationState: Equatable, Sendable {
    case pending, checking, ready, failed(String)
    public var allowsWrites: Bool { self == .ready }
}

public protocol FeedLibraryValidating: Sendable {
    func validationStatus() async -> FeedLibraryValidationState
    func validateLibrary() async throws
}

/// Cached reads use a read-only connection after schema preflight. A separate
/// full check must finish before this instance exposes writes or search.
public actor ReadFirstFeedLibraryStore: FeedLibraryStoring, FeedRefreshRecording, ArticleSearching, ArticleSearchPreparing, FeedLibraryValidating {
    private let directory: URL
    private var cached: FeedLibraryStore.CachedReader?
    private var ready: FeedLibraryStore?
    private var state: FeedLibraryValidationState = .pending
    private var operation: (id: UUID, task: Task<FeedLibraryStore, any Error>)?
    private let beforeValidation: @Sendable () async throws -> Void
    private let progress: (@Sendable () -> Void)?

    public init(directory: URL) throws {
        try self.init(directory: directory, beforeValidation: {}, progress: nil)
    }
    init(directory: URL, beforeValidation: @escaping @Sendable () async throws -> Void,
         progress: (@Sendable () -> Void)? = nil) throws {
        self.directory = directory; self.beforeValidation = beforeValidation; self.progress = progress
        let url = directory.appendingPathComponent("feed-library.sqlite")
        if FileManager.default.fileExists(atPath: url.path) {
            do { cached = try FeedLibraryStore.CachedReader(url: url) }
            catch FeedError.unavailable {
                // A hot rollback journal may require recovery before even a
                // read-only query can run. Let normal SQLite open/check recover
                // it in the background; never treat this as a valid empty DB.
                cached = nil
            }
        }
    }
    deinit { operation?.task.cancel() }
    public func validationStatus() -> FeedLibraryValidationState { state }
    public func validateLibrary() async throws {
        if ready != nil { return }
        let active: (id: UUID, task: Task<FeedLibraryStore, any Error>)
        if let operation { active = operation }
        else {
            let directory = directory, before = beforeValidation, progress = progress
            active = (UUID(), Task.detached(priority: .utility) {
                try Task.checkCancellation()
                try await before()
                try Task.checkCancellation()
                return try FeedLibraryStore.validatedForStartup(directory: directory, progress: progress)
            })
            operation = active; state = .checking
        }
        do {
            let store = try await withTaskCancellationHandler { try await active.task.value } onCancel: { active.task.cancel() }
            try Task.checkCancellation()
            guard operation?.id == active.id else {
                if ready != nil { return }
                throw CancellationError()
            }
            ready = store; cached = nil; state = .ready; operation = nil
        } catch {
            if operation?.id == active.id {
                state = error is CancellationError ? .pending : .failed(error.localizedDescription)
                operation = nil
            }
            throw error
        }
    }
    private func writable() throws -> FeedLibraryStore {
        guard let ready else { throw FeedError.validationPending }
        return ready
    }
    public func subscriptions() async throws -> [FeedSubscription] {
        if let ready { return try await ready.subscriptions() }
        return try cached?.subscriptions() ?? []
    }
    public func articles(feedID: String? = nil, limit: Int = 200) async throws -> [FeedArticle] {
        if let ready { return try await ready.articles(feedID: feedID, limit: limit) }
        return try cached?.articles(feedID: feedID, limit: limit) ?? []
    }
    public func bookmarkedArticles(limit: Int = 200) async throws -> [FeedArticle] {
        if let ready { return try await ready.bookmarkedArticles(limit: limit) }
        return try cached?.articles(feedID: nil, bookmarked: true, limit: limit) ?? []
    }
    public func isBookmarked(articleID: String) async throws -> Bool {
        if let ready { return try await ready.isBookmarked(articleID: articleID) }
        return try cached?.isBookmarked(articleID) ?? false
    }
    public func translation(articleID: String, targetLanguage: String) async throws -> ArticleTranslation? {
        if let ready { return try await ready.translation(articleID: articleID, targetLanguage: targetLanguage) }
        guard let cached else { throw FeedError.articleNotFound }
        return try cached.translation(articleID, language: targetLanguage)
    }
    public func lastSuccessfulRefreshes() async throws -> [String: Date] {
        if let ready { return try await ready.lastSuccessfulRefreshes() }
        return try cached?.history() ?? [:]
    }
    public func addSubscription(url: URL, title: String?) async throws -> FeedSubscription { try await writable().addSubscription(url: url, title: title) }
    public func removeSubscription(id: String) async throws -> SubscriptionRemovalResult { try await writable().removeSubscription(id: id) }
    public func saveFetchedFeedIfSubscribed(_ feed: ParsedFeed, eTag: String?, lastModified: String?) async throws -> Bool {
        try await writable().saveFetchedFeedIfSubscribed(feed, eTag: eTag, lastModified: lastModified)
    }
    public func setBookmarked(articleID: String, bookmarked: Bool) async throws -> BookmarkMutationResult { try await writable().setBookmarked(articleID: articleID, bookmarked: bookmarked) }
    public func saveTranslation(_ translation: ArticleTranslation) async throws { try await writable().saveTranslation(translation) }
    public func recordSuccessfulRefreshIfSubscribed(id: String, at: Date) async throws -> Bool { try await writable().recordSuccessfulRefreshIfSubscribed(id: id, at: at) }
    public func searchArticles(_ request: ArticleSearchRequest) async throws -> ArticleSearchPage { try await writable().searchArticles(request) }
    public func searchPreparationStatus() async throws -> ArticleSearchPreparation { try await writable().searchPreparationStatus() }
    public func prepareSearchBatch() async throws -> ArticleSearchPreparation { try await writable().prepareSearchBatch() }
}
