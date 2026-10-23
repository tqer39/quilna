import Foundation
import XCTest
import CSQLite
@testable import TextbookCore

@MainActor
final class GeneratedTextbookStoreTests: XCTestCase {
    private var directory: URL!
    private var database: URL { directory.appendingPathComponent("textbooks.sqlite") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("generated-books-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: directory) }

    func testReopenRetainsExactSourceDraftReviewAndFractionalDate() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let record = try record()
        try await store.save(record, expectedPreviousVersion: 0)
        let reopened = try GeneratedTextbookStore(url: database)
        let restored = try await reopened.record(bookID: record.bookID, version: 1)
        XCTAssertEqual(restored?.data, record.data)
        XCTAssertEqual(restored?.createdAt, record.createdAt)
        XCTAssertEqual(restored?.reviewed.request.data, record.reviewed.request.data)
        XCTAssertEqual(restored?.reviewed.candidate.draft.data, record.reviewed.candidate.draft.data)
        XCTAssertEqual(restored?.reviewed.reviewResponse.data, record.reviewed.reviewResponse.data)
        XCTAssertEqual(restored?.textbook, record.textbook)
    }

    func testCatalogPagesKeepEveryImmutableVersionWithoutDuplicates() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let first = try record(bookID: firstID), second = try record(bookID: secondID)
        let next = try record(bookID: firstID, version: 2)
        try await store.save(first, expectedPreviousVersion: 0)
        try await store.save(next, expectedPreviousVersion: 1)
        try await store.save(second, expectedPreviousVersion: 0)
        let pageOne = try await store.records(limit: 2)
        XCTAssertEqual(pageOne.map(\.data), [next.data, first.data])
        let cursor = GeneratedTextbookCursor(bookID: firstID, version: 1)
        let pageTwo = try await store.records(after: cursor, limit: 2)
        XCTAssertEqual(pageTwo.map(\.data), [second.data])
        let end = try await store.records(after: GeneratedTextbookCursor(bookID: secondID, version: 1), limit: 2)
        XCTAssertTrue(end.isEmpty)
    }

    func testSameVersionCannotBeOverwrittenAndExactRetriesRemainIdempotent() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let first = try record()
        try await store.save(first, expectedPreviousVersion: 0)
        try await store.save(first, expectedPreviousVersion: 0)
        let conflict = try record(bookID: first.bookID)
        do { try await store.save(conflict, expectedPreviousVersion: 0); XCTFail("Immutable version overwritten") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion) }
        let next = try record(bookID: first.bookID, version: 2, correctOption: "second")
        try await store.save(next, expectedPreviousVersion: 1)
        try await store.save(first, expectedPreviousVersion: 0)
        let original = try await store.record(bookID: first.bookID, version: 1)
        let latest = try await store.record(bookID: first.bookID, version: 2)
        XCTAssertEqual(original?.data, first.data)
        XCTAssertEqual(latest?.data, next.data)
    }

    func testConcurrentConnectionsCanAppendOnlyOneCandidateToSameVersion() async throws {
        let one = try GeneratedTextbookStore(url: database)
        let two = try GeneratedTextbookStore(url: database)
        let base = try record()
        try await one.save(base, expectedPreviousVersion: 0)
        let a = try record(bookID: base.bookID, version: 2)
        let b = try record(bookID: base.bookID, version: 2)
        let first = Task { () -> Bool in
            do { try await one.save(a, expectedPreviousVersion: 1); return true }
            catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion); return false }
        }
        let second = Task { () -> Bool in
            do { try await two.save(b, expectedPreviousVersion: 1); return true }
            catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion); return false }
        }
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let persisted = try await one.record(bookID: base.bookID, version: 2)
        XCTAssertEqual(persisted?.data, results[0] ? a.data : b.data)
        let retained = try await two.record(bookID: base.bookID, version: 1)
        XCTAssertEqual(retained?.data, base.data)
    }

    func testNewAnswerKeyNeverReinterpretsPreviousVersionHistory() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let history = try HistoryStore(url: directory.appendingPathComponent("answers.sqlite"))
        let first = try record()
        let next = try record(bookID: first.bookID, version: 2, correctOption: "second")
        try await store.save(first, expectedPreviousVersion: 0)
        try await store.save(next, expectedPreviousVersion: 1)
        let oldAnswer = try first.textbook.answer(questionID: "question", optionID: "first")
        let newAnswer = try next.textbook.answer(questionID: "question", optionID: "first")
        XCTAssertTrue(oldAnswer.isCorrect)
        XCTAssertFalse(newAnswer.isCorrect)
        try await history.save(oldAnswer, for: first.textbook)
        try await history.save(newAnswer, for: next.textbook)
        let restoredOld = try await store.record(bookID: first.bookID, version: 1)
        let restoredNew = try await store.record(bookID: first.bookID, version: 2)
        let oldHistory = try await history.attempts(for: XCTUnwrap(restoredOld).textbook)
        let newHistory = try await history.attempts(for: XCTUnwrap(restoredNew).textbook)
        XCTAssertEqual(oldHistory, [oldAnswer])
        XCTAssertEqual(newHistory, [newAnswer])
    }

    func testFailedWriteRollsBackAndSameRecordCanBeRetried() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let first = try record()
        try await store.save(first, expectedPreviousVersion: 0)
        let next = try record(bookID: first.bookID, version: 2)
        try execute("CREATE TRIGGER fail_insert BEFORE INSERT ON textbooks BEGIN SELECT RAISE(ABORT, 'fixture'); END")
        do { try await store.save(next, expectedPreviousVersion: 1); XCTFail("Expected injected write failure") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .unavailable) }
        let absent = try await store.record(bookID: first.bookID, version: 2)
        let retained = try await store.record(bookID: first.bookID, version: 1)
        XCTAssertNil(absent)
        XCTAssertEqual(retained?.data, first.data)
        try execute("DROP TRIGGER fail_insert")
        try await store.save(next, expectedPreviousVersion: 1)
        let retried = try await store.record(bookID: first.bookID, version: 2)
        XCTAssertEqual(retried?.data, next.data)
    }

    func testSkippedVersionAndInvalidExpectedVersionAreRejected() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let skipped = try record(version: 2)
        do { try await store.save(skipped, expectedPreviousVersion: 1); XCTFail("Cannot skip version one") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion) }
        do { try await store.save(skipped, expectedPreviousVersion: Int.max); XCTFail("Invalid version") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .invalidVersion) }
    }

    func testCorruptAndUnknownFilesAreNotReinitialized() throws {
        let corrupt = Data("Preserve this unrelated file".utf8)
        try corrupt.write(to: database)
        XCTAssertThrowsError(try GeneratedTextbookStore(url: database))
        XCTAssertEqual(try Data(contentsOf: database), corrupt)
        // This test owns its temporary file; only remove it to create another fixture.
        try FileManager.default.removeItem(at: database)
        try execute("PRAGMA user_version=99; CREATE TABLE future(value TEXT); INSERT INTO future VALUES('keep');")
        let before = try Data(contentsOf: database)
        XCTAssertThrowsError(try GeneratedTextbookStore(url: database)) {
            XCTAssertEqual($0 as? GeneratedTextbookStoreError, .unsupportedSchema(99))
        }
        XCTAssertEqual(try Data(contentsOf: database), before)
    }

    func testCorruptedPayloadIsRejectedWithoutRepairOrOverwrite() async throws {
        let store = try GeneratedTextbookStore(url: database)
        let original = try record()
        try await store.save(original, expectedPreviousVersion: 0)
        try execute("UPDATE textbooks SET payload = X'7B7D'")
        let before = try Data(contentsOf: database)
        do { _ = try await store.record(bookID: original.bookID, version: 1); XCTFail("Corruption must be reported") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .corrupted) }
        do { try await store.save(original, expectedPreviousVersion: 0); XCTFail("Retry cannot repair by overwrite") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .corrupted) }
        XCTAssertEqual(try Data(contentsOf: database), before)
    }

    func testLookalikeSchemaWithoutVersionUniquenessIsRefused() throws {
        try execute("CREATE TABLE textbooks(book_id TEXT, version INTEGER, payload BLOB, digest TEXT); PRAGMA user_version=1;")
        let before = try Data(contentsOf: database)
        XCTAssertThrowsError(try GeneratedTextbookStore(url: database)) {
            XCTAssertEqual($0 as? GeneratedTextbookStoreError, .corrupted)
        }
        XCTAssertEqual(try Data(contentsOf: database), before)
    }

    func testUnversionedForeignDatabaseIsNotAdopted() throws {
        try execute("CREATE TABLE unrelated(value TEXT); INSERT INTO unrelated VALUES('preserve');")
        let before = try Data(contentsOf: database)
        XCTAssertThrowsError(try GeneratedTextbookStore(url: database)) {
            XCTAssertEqual($0 as? GeneratedTextbookStoreError, .corrupted)
        }
        XCTAssertEqual(try Data(contentsOf: database), before)
    }

    private func record(bookID: UUID = UUID(), version: Int = 1, correctOption: String = "first") throws -> GeneratedTextbookRecord {
        let source = try GenerationSource(article: FeedArticle(id: "article", feedID: "feed", title: "Fixture",
            url: nil, content: "First and second choices are fixture data."), excerpt: "First and second choices are fixture data.")
        let request = try PreparedGenerationRequest(GenerationRequest(learningGoal: "Test persistence", sources: [source]))
        let citations = [GenerationCitation(sourceID: source.id, quote: source.excerpt)]
        let lesson = GeneratedLesson(content: LearningSection(id: "section", title: "Fixture", objective: "Exercise exact version identity",
            paragraphs: ["Synthetic fixture only."], question: LearningQuestion(id: "question", prompt: "Fixture choice?", options: [
                LearningOption(id: "first", text: "First", explanation: "Fixture explanation for first."),
                LearningOption(id: "second", text: "Second", explanation: "Fixture explanation for second."),
            ], correctOptionID: correctOption)), prerequisiteSectionIDs: [], assumedKnowledge: [], workedExample: "Fixture example",
            explanationEvidence: citations, exampleEvidence: citations, questionEvidence: citations,
            optionEvidence: ["first": citations, "second": citations])
        let candidate = try GenerationCandidate(draft: PreparedTextbookDraft(GeneratedTextbookDraft(title: "Fixture", lessons: [lesson]), for: request),
            invocation: GenerationInvocation(provider: "test-only", model: "fixture"))
        let review = GenerationReview(requestDigest: request.digest, draftDigest: candidate.draft.digest,
            sections: [GenerationSectionReview(sectionID: "section", checks: GenerationReviewCriterion.allCases.map {
                GenerationReviewCheck(criterion: $0, passed: true, reason: "Synthetic persistence fixture, not a quality evaluation")
            })])
        let response = try GenerationReviewResponse(data: GenerationEncoding.encode(review), invocation: GenerationInvocation(provider: "test-only", model: "fixture"))
        return try GeneratedTextbookRecord(reviewed: ReviewedTextbookDraft(request: request, candidate: candidate, response: response),
            bookID: bookID, version: version, createdAt: Date(timeIntervalSinceReferenceDate: 814000000.0000001))
    }

    private func execute(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK, let db else { throw GeneratedTextbookStoreError.unavailable }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw GeneratedTextbookStoreError.unavailable }
    }
}
