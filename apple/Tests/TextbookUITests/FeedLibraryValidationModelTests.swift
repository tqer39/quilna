import Combine
import Foundation
import XCTest
import CSQLite
@testable import TextbookCore
@testable import TextbookUI

private actor LibraryGate {
    let failFirst: Bool
    var calls = 0
    var entered = false
    var released = false
    var waiter: CheckedContinuation<Void, Never>?
    var arrival: CheckedContinuation<Void, Never>?
    init(failFirst: Bool = false) { self.failFirst = failFirst }
    func pause() async throws {
        calls += 1; entered = true; arrival?.resume(); arrival = nil
        if !released { await withCheckedContinuation { waiter = $0 } }
        if failFirst && calls == 1 { throw FeedError.corrupted }
    }
    func started() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor StartupNoNetwork: FeedFetching {
    var calls = 0
    func fetch(_ subscription: FeedSubscription) throws -> FeedFetchResult { calls += 1; throw FeedError.httpStatus(503) }
}
private actor StartupSearchProbe: ArticleSearching {
    private(set) var calls = 0
    func searchArticles(_ request: ArticleSearchRequest) -> ArticleSearchPage {
        calls += 1
        return ArticleSearchPage(results: [ArticleSearchResult(
            article: FeedArticle(id: "injected-result", feedID: "injected", title: request.text, url: nil),
            translation: nil, cursor: 1, isBookmarked: false
        )], nextCursor: nil)
    }
}
private func damageSubscription(in database: URL) throws {
    var connection: OpaquePointer?
    guard sqlite3_open(database.path, &connection) == SQLITE_OK, let connection else {
        sqlite3_close(connection)
        throw FeedError.unavailable
    }
    defer { sqlite3_close(connection) }
    guard sqlite3_exec(connection, "UPDATE subscriptions SET url='https://damaged.invalid/feed'", nil, nil, nil) == SQLITE_OK else {
        throw FeedError.unavailable
    }
}
private actor CacheDamagingFetcher: FeedFetching {
    var database: URL?
    var gate: LibraryGate?
    func arm(_ database: URL) { self.database = database }
    func armGate(_ gate: LibraryGate) { self.gate = gate }
    func fetch(_ subscription: FeedSubscription) async throws -> FeedFetchResult {
        if let gate {
            self.gate = nil
            try await gate.pause() // Deliberately ignores cancellation.
            let late = FeedArticle(id: "late", feedID: subscription.id, title: "Obsolete response", url: nil)
            return .updated(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "Late", articles: [late]),
                            eTag: nil, lastModified: nil)
        }
        if let database {
            self.database = nil
            try damageSubscription(in: database)
        }
        return .notModified
    }
}
@MainActor
final class FeedLibraryValidationModelTests: XCTestCase {
    func testFreshLibraryDoesNotClaimCachedReadingBeforeValidationAndCanResumeAfterCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = LibraryGate()
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
        let model = FeedReaderModel(store: store, fetcher: StartupNoNetwork())
        await model.initialize(); await gate.started()
        XCTAssertTrue(model.visibleArticles.isEmpty)
        XCTAssertFalse(model.libraryWritesAvailable)
        XCTAssertFalse(model.validationMessage?.contains("読めます") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        model.cancelLibraryValidation(); await gate.release(); await model.waitForLibraryValidation()
        XCTAssertEqual(model.validationState, .pending)
        model.startLibraryValidation(); await model.waitForLibraryValidation()
        XCTAssertTrue(model.libraryWritesAvailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("feed-library.sqlite").path))
    }
    func testSchemaPreflightFailureDoesNotOfferUnavailableValidationRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: directory.appendingPathComponent("feed-library.sqlite"))
        let model = FeedReaderModel(dataDirectory: directory, fetcher: StartupNoNetwork())
        await model.initialize()
        XCTAssertNotNil(model.libraryFailure)
        XCTAssertNil(model.validationMessage)
        XCTAssertFalse(model.libraryWritesAvailable)
        XCTAssertFalse(model.isCheckingLibrary)
        // The fatal-storage retry must re-open the directory after the file is repaired.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("feed-library.sqlite"))
        await model.initialize()
        await model.waitForLibraryValidation()
        XCTAssertNil(model.libraryFailure)
        XCTAssertTrue(model.libraryWritesAvailable)
    }
    private func fixture() async throws -> (URL, FeedArticle) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try FeedLibraryStore(directory: directory)
        let sub = try await core.addSubscription(url: URL(string: "https://fixture.invalid/feed")!)
        let article = FeedArticle(id: "saved", feedID: sub.id, title: "Original", url: nil, content: "A model outputs text.")
        try await core.saveFetchedFeed(ParsedFeed(id: sub.id, sourceURL: sub.url, title: "Fixture", articles: [article]))
        try await core.setBookmarked(articleID: article.id, bookmarked: true)
        try await core.saveTranslation(ArticleTranslation(articleID: article.id, sourceFingerprint: article.sourceFingerprint, targetLanguage: "ja", title: "日本語", body: "保存した日本語訳"))
        return (directory, article)
    }
    func testCacheReadFailureRetryReopensAtomicallyRestoredLibrary() async throws {
        try await checkCacheReadFailureRetry()
    }
    func testInjectedSearcherSurvivesCacheFailureRetry() async throws {
        let searcher = StartupSearchProbe()
        try await checkCacheReadFailureRetry(searcher: searcher)
        let calls = await searcher.calls
        XCTAssertGreaterThan(calls, 0)
    }
    func testPostValidationReadFailureReopensRestoredLibrary() async throws {
        try await checkLaterReadFailureRecovery(phase: "validation")
    }
    func testRefreshStartReadFailureReopensRestoredLibrary() async throws {
        try await checkLaterReadFailureRecovery(phase: "refresh-start")
    }
    func testRefreshCompletionReadFailureReopensRestoredLibraryAndRetainsInjectedSearcher() async throws {
        try await checkLaterReadFailureRecovery(phase: "refresh-completion", searcher: StartupSearchProbe())
    }
    func testRecoveryDrainsCancellationIgnoringRefreshBeforeReopening() async throws {
        let (source, article) = try await fixture()
        defer { try? FileManager.default.removeItem(at: source) }
        let directory = source.appendingPathComponent("working"), backup = source.appendingPathComponent("backup")
        for destination in [directory, backup] {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try copyDatabase(from: source.appendingPathComponent("feed-library.sqlite"),
                             to: destination.appendingPathComponent("feed-library.sqlite"))
        }
        let fetcher = CacheDamagingFetcher(), gate = LibraryGate()
        let model = FeedReaderModel(dataDirectory: directory, fetcher: fetcher)
        await model.initialize(); await model.waitForLibraryValidation()
        await fetcher.armGate(gate)
        let refreshing = Task { await model.refresh() }
        await gate.started()
        try damageSubscription(in: directory.appendingPathComponent("feed-library.sqlite"))
        await model.setBookmark(false, article: article)
        XCTAssertNotNil(model.libraryFailure)
        XCTAssertTrue(model.isStoppingRefresh)
        let damaged = source.appendingPathComponent("damaged")
        try FileManager.default.moveItem(at: directory, to: damaged)
        try FileManager.default.moveItem(at: backup, to: directory)
        let enteredRetry = expectation(description: "explicit retry awaits the old worker")
        let observation = model.$isLoading.sink { if $0 { enteredRetry.fulfill() } }
        let retrying = Task { await model.initialize() }
        await fulfillment(of: [enteredRetry], timeout: 2)
        XCTAssertNotNil(model.libraryFailure)
        XCTAssertTrue(model.isRefreshing)
        await gate.release()
        await refreshing.value; await retrying.value; await model.waitForLibraryValidation()
        XCTAssertNil(model.libraryFailure)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertEqual(model.articles, [article])
        XCTAssertEqual(model.bookmarkedIDs, [article.id])
        let oldStore = try FeedLibraryStore(directory: damaged)
        let oldArticles = try await oldStore.articles()
        XCTAssertFalse(oldArticles.contains { $0.id == "late" })
        withExtendedLifetime(observation) {}
    }
    private func checkLaterReadFailureRecovery(phase: String, searcher: StartupSearchProbe? = nil) async throws {
        let (source, article) = try await fixture()
        defer { try? FileManager.default.removeItem(at: source) }
        let directory = source.appendingPathComponent("working")
        let recovered = source.appendingPathComponent("recovered")
        for destination in [directory, recovered] {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try copyDatabase(from: source.appendingPathComponent("feed-library.sqlite"),
                             to: destination.appendingPathComponent("feed-library.sqlite"))
        }
        let backupStore = try FeedLibraryStore(directory: recovered)
        _ = try await backupStore.addSubscription(url: URL(string: "https://backup-only.invalid/feed")!)
        let database = directory.appendingPathComponent("feed-library.sqlite")
        let fetcher = CacheDamagingFetcher()
        let model = FeedReaderModel(dataDirectory: directory, fetcher: fetcher, searcher: searcher, searchDebounce: .zero)
        var sawChecking = false
        var damaged = false
        var mutationError: Error?
        let observation = model.$validationState.sink { state in
            if state == .checking { sawChecking = true }
            if phase == "validation", state == .ready, sawChecking, !damaged {
                damaged = true
                do { try damageSubscription(in: database) } catch { mutationError = error }
            }
        }
        await model.initialize()
        await model.waitForLibraryValidation()
        if phase == "validation" {
            XCTAssertTrue(damaged)
            XCTAssertNil(mutationError)
        } else {
            XCTAssertNil(model.libraryFailure)
            XCTAssertEqual(model.articles, [article])
            if phase == "refresh-start" { try damageSubscription(in: database) }
            else { await fetcher.arm(database) }
            await model.refresh()
        }
        XCTAssertNotNil(model.libraryFailure, "Every cache row-read failure must expose the storage retry")
        XCTAssertFalse(model.libraryWritesAvailable)
        try FileManager.default.moveItem(at: directory, to: source.appendingPathComponent("damaged"))
        try FileManager.default.moveItem(at: recovered, to: directory)
        model.searchText = "日本語"
        await model.initialize()
        await model.waitForLibraryValidation()
        await model.waitForSearchCompletion()
        XCTAssertNil(model.libraryFailure)
        XCTAssertTrue(model.libraryWritesAvailable)
        XCTAssertEqual(model.subscriptions.count, 2, "Retry must read the replacement DB, not just retain the old snapshot")
        XCTAssertEqual(model.articles, [article])
        XCTAssertEqual(model.bookmarkedIDs, [article.id])
        XCTAssertEqual(model.searchResults.map(\.article.id), [searcher == nil ? article.id : "injected-result"])
        let japanese = try await model.cachedTranslation(for: TranslationSnapshot(article: article))
        XCTAssertEqual(japanese?.body, "保存した日本語訳")
        withExtendedLifetime(observation) {}
    }
    private func checkCacheReadFailureRetry(searcher: StartupSearchProbe? = nil) async throws {
        let (source, article) = try await fixture()
        defer { try? FileManager.default.removeItem(at: source) }
        let directory = source.appendingPathComponent("working")
        let recovered = source.appendingPathComponent("recovered")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("feed-library.sqlite")
        let sourceDatabase = source.appendingPathComponent("feed-library.sqlite")
        try copyDatabase(from: sourceDatabase, to: database)
        try copyDatabase(from: sourceDatabase, to: recovered.appendingPathComponent("feed-library.sqlite"))
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        // Valid schema, invalid subscription ID/URL pair: opening succeeds,
        // but the first cache read refuses the row.
        XCTAssertEqual(sqlite3_exec(db, "UPDATE subscriptions SET url='https://damaged.invalid/feed'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let model = FeedReaderModel(dataDirectory: directory, fetcher: StartupNoNetwork(), searcher: searcher, searchDebounce: .zero)
        await model.initialize()
        XCTAssertNotNil(model.libraryFailure)
        XCTAssertFalse(model.isCheckingLibrary)
        XCTAssertTrue(model.visibleArticles.isEmpty)

        // Restore the complete SQLite backup, including the directory boundary
        // for journals. The failed reader still holds the damaged file open.
        try FileManager.default.moveItem(at: directory, to: source.appendingPathComponent("damaged"))
        try FileManager.default.moveItem(at: recovered, to: directory)
        model.searchText = "日本語"
        await model.initialize()
        await model.waitForLibraryValidation()
        await model.waitForSearchCompletion()
        XCTAssertNil(model.libraryFailure)
        XCTAssertTrue(model.libraryWritesAvailable)
        XCTAssertEqual(model.articles, [article])
        XCTAssertEqual(model.bookmarkedIDs, [article.id])
        XCTAssertEqual(model.searchResults.map(\.article.id), [searcher == nil ? article.id : "injected-result"])
        let japanese = try await model.cachedTranslation(for: TranslationSnapshot(article: article))
        XCTAssertEqual(japanese?.body, "保存した日本語訳")
    }
    private func copyDatabase(from source: URL, to destination: URL) throws {
        var input: OpaquePointer?, output: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(source.path, &input, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(input) }
        XCTAssertEqual(sqlite3_open(destination.path, &output), SQLITE_OK)
        defer { sqlite3_close(output) }
        let backup = try XCTUnwrap(sqlite3_backup_init(output, "main", input, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, -1), SQLITE_DONE)
        XCTAssertEqual(sqlite3_backup_finish(backup), SQLITE_OK)
    }
    func testCachedOriginalAndJapaneseVisibleBeforeValidationAndPendingQueryRunsAfterward() async throws {
        let (directory, article) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = LibraryGate(), fetcher = StartupNoNetwork()
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
        let model = FeedReaderModel(store: store, fetcher: fetcher, searchDebounce: .zero)
        // A scene can become active before SwiftUI starts its initialization task.
        await model.refresh()
        let beforeInitialization = await fetcher.calls; XCTAssertEqual(beforeInitialization, 0)
        await model.initialize(); await gate.started()
        XCTAssertFalse(model.isLoading); XCTAssertEqual(model.visibleArticles, [article])
        XCTAssertFalse(model.libraryWritesAvailable); XCTAssertTrue(model.isCheckingLibrary)
        let japanese = try await model.cachedTranslation(for: TranslationSnapshot(article: article))
        XCTAssertEqual(japanese?.body, "保存した日本語訳")
        await model.setBookmark(false, article: article)
        let stillSaved = try await store.isBookmarked(articleID: article.id); XCTAssertTrue(stillSaved)
        await model.refresh()
        let noFetch = await fetcher.calls; XCTAssertEqual(noFetch, 0)
        model.searchText = "日本語"
        XCTAssertFalse(model.showsSearchResults)
        XCTAssertEqual(model.visibleArticles, [article])
        await gate.release(); await model.waitForLibraryValidation(); await model.waitForSearchCompletion()
        XCTAssertTrue(model.libraryWritesAvailable); XCTAssertFalse(model.isCheckingLibrary)
        XCTAssertEqual(model.searchResults.map(\.article.id), [article.id])
        await model.setBookmark(false, article: article)
        let removed = try await store.isBookmarked(articleID: article.id); XCTAssertFalse(removed)
    }
    func testFailureOrCancellationKeepsReadingAndBlocksRetryUntilOldCheckEnds() async throws {
        for fails in [false, true] {
            let (directory, article) = try await fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let gate = LibraryGate(failFirst: fails)
            let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
            let model = FeedReaderModel(store: store, fetcher: StartupNoNetwork())
            await model.initialize(); await gate.started()
            if !fails {
                model.cancelLibraryValidation(); model.startLibraryValidation()
                XCTAssertTrue(model.isStoppingValidation); XCTAssertTrue(model.isCheckingLibrary)
                let calls = await gate.calls; XCTAssertEqual(calls, 1)
            }
            await gate.release(); await model.waitForLibraryValidation()
            XCTAssertFalse(model.libraryWritesAvailable); XCTAssertFalse(model.isCheckingLibrary)
            XCTAssertEqual(model.visibleArticles, [article]); XCTAssertNil(model.libraryFailure)
            XCTAssertNotNil(model.validationMessage)
            model.startLibraryValidation(); await model.waitForLibraryValidation()
            XCTAssertTrue(model.libraryWritesAvailable)
            let cached = try await model.cachedTranslation(for: TranslationSnapshot(article: article)); XCTAssertNotNil(cached)
        }
    }
}
