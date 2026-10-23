import Foundation
import XCTest
@testable import TextbookCore

@MainActor
final class SharedTextbookTests: XCTestCase {
    private var directory: URL!
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("shared-books-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try FileManager.default.removeItem(at: directory) }

    func testRoundTripPreservesExactRecordSourcesReviewQuestionsAndVersion() throws {
        let original = try record(version: 7)
        let exported = try SharedTextbookArchive(record: original)
        let imported = try SharedTextbookArchive(data: exported.data)
        XCTAssertEqual(imported.record.data, original.data)
        XCTAssertEqual(imported.record.bookID, original.bookID)
        XCTAssertEqual(imported.textbook.version, 7)
        XCTAssertEqual(imported.textbook.sections, original.textbook.sections)
        XCTAssertEqual(imported.record.reviewed.request.data, original.reviewed.request.data)
        XCTAssertEqual(imported.record.reviewed.candidate.draft.data, original.reviewed.candidate.draft.data)
        XCTAssertEqual(imported.record.reviewed.reviewResponse.data, original.reviewed.reviewResponse.data)
        XCTAssertEqual(imported.data, exported.data)
        XCTAssertNotEqual(imported.textbook.id, original.textbook.id)
    }

    func testUnknownFieldsCannotHideHistoryOrCredentialsInOpaqueRecord() throws {
        let original = try record()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: original.data) as? [String: Any])
        for key in ["answers", "sessionToken", "personalNotes"] {
            payload[key] = "PRIVATE_VALUE_NOT_FOR_EXPORT"
            let tolerated = try GeneratedTextbookRecord(data: JSONSerialization.data(withJSONObject: payload))
            XCTAssertThrowsError(try SharedTextbookArchive(record: tolerated))
            payload.removeValue(forKey: key)
        }
        for place in ["request", "draft", "review"] {
            let nested = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(payload[place] as? String)))
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: nested) as? [String: Any])
            object["sessionToken"] = "PRIVATE_NESTED_VALUE"
            payload[place] = try JSONSerialization.data(withJSONObject: object).base64EncodedString()
            // The generated-record reader may already reject changed digest
            // bindings; the sharing boundary must never accept or emit it.
            let envelope: [String: Any] = ["format": "TsumikiText", "schemaVersion": 1,
                                           "record": try JSONSerialization.data(withJSONObject: payload).base64EncodedString()]
            XCTAssertThrowsError(try SharedTextbookArchive(data: JSONSerialization.data(withJSONObject: envelope)))
            payload[place] = nested.base64EncodedString()
        }
    }

    func testNestedUnknownFieldsRejectedEvenWithValidReviewBindings() throws {
        for place in ["request", "draft", "review"] {
            let original = try record(extraIn: place)
            XCTAssertThrowsError(try SharedTextbookArchive(record: original)) {
                XCTAssertEqual($0 as? SharedTextbookError, .unsupportedContents)
            }
        }
    }

    func testDuplicateEscapedKeysAndUnknownEnvelopeFieldsAreRejected() throws {
        let archive = try SharedTextbookArchive(record: record())
        let raw = try XCTUnwrap(String(data: archive.data, encoding: .utf8))
        let duplicate = "{\"\\u0073chemaVersion\":1," + raw.dropFirst()
        XCTAssertThrowsError(try SharedTextbookArchive(data: Data(duplicate.utf8)))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: archive.data) as? [String: Any])
        object["answers"] = ["private"]
        XCTAssertThrowsError(try SharedTextbookArchive(data: JSONSerialization.data(withJSONObject: object)))
        let recordRaw = try XCTUnwrap(String(data: archive.record.data, encoding: .utf8))
        let recordDuplicate = Data(("{\"\\u0073chemaVersion\":1," + recordRaw.dropFirst()).utf8)
        let tolerated = try GeneratedTextbookRecord(data: recordDuplicate)
        XCTAssertThrowsError(try SharedTextbookArchive(record: tolerated))
    }

    func testUnsupportedOversizedMalformedAndDeepInputsAreRefused() throws {
        let archive = try SharedTextbookArchive(record: record())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: archive.data) as? [String: Any])
        object["schemaVersion"] = 2
        XCTAssertThrowsError(try SharedTextbookArchive(data: JSONSerialization.data(withJSONObject: object))) {
            XCTAssertEqual($0 as? SharedTextbookError, .unsupportedFormat)
        }
        XCTAssertThrowsError(try SharedTextbookArchive(data: Data(repeating: 32, count: SharedTextbookArchive.maximumBytes + 1))) {
            XCTAssertEqual($0 as? SharedTextbookError, .tooLarge)
        }
        for raw in ["not JSON", "{}", "{\"format\":true}", String(repeating: "[", count: 1_000) + String(repeating: "]", count: 1_000)] {
            XCTAssertThrowsError(try SharedTextbookArchive(data: Data(raw.utf8)))
        }
    }

    func testImportVersionSevenWithoutInventingEarlierVersionsAndRejectConflicts() async throws {
        let original = try record(version: 7)
        let shared = try SharedTextbookArchive(record: original)
        let store = try SharedTextbookStore(directory: directory)
        try await store.importArchive(shared)
        try await store.importArchive(shared)
        let reopened = try SharedTextbookStore(directory: directory)
        let saved = try await reopened.archives()
        XCTAssertEqual(saved.map(\.record.data), [original.data])
        let conflict = try SharedTextbookArchive(record: record(bookID: original.bookID, version: 7, correct: "second"))
        do { try await reopened.importArchive(conflict); XCTFail("Shared version overwritten") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion) }
        let retained = try await store.archives()
        XCTAssertEqual(retained.map(\.record.data), [original.data])
        let local = try GeneratedTextbookStore(url: directory.appendingPathComponent("local.sqlite"))
        do { try await local.save(original, expectedPreviousVersion: 6); XCTFail("Generation skipped earlier versions") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion) }
    }

    func testRecipientHistoryIsSeparateAndImportReadsNoPersonalFiles() async throws {
        let original = try record()
        let sourceHistory = try HistoryStore(url: directory.appendingPathComponent("source-answers.sqlite"))
        let recipientHistory = try HistoryStore(url: directory.appendingPathComponent("recipient-answers.sqlite"))
        let old = try original.textbook.answer(questionID: "question", optionID: "first")
        try await sourceHistory.save(old, for: original.textbook)
        try await recipientHistory.save(old, for: original.textbook)
        try Data("PRIVATE_AUTH_TOKEN".utf8).write(to: directory.appendingPathComponent("credentials"))
        let archive = try SharedTextbookArchive(record: original)
        let localStore = try GeneratedTextbookStore(url: directory.appendingPathComponent("textbooks.sqlite"))
        try await localStore.save(original, expectedPreviousVersion: 0)
        let sharedStore = try SharedTextbookStore(directory: directory)
        try await sharedStore.importArchive(archive)
        let unchanged = try await localStore.record(bookID: original.bookID, version: 1)
        XCTAssertEqual(unchanged?.data, original.data)
        let imported = try SharedTextbookArchive(data: archive.data)
        let before = try await recipientHistory.attempts(for: imported.textbook)
        XCTAssertTrue(before.isEmpty)
        let answer = try imported.textbook.answer(questionID: "question", optionID: "second")
        try await recipientHistory.save(answer, for: imported.textbook)
        let sender = try await sourceHistory.attempts(for: original.textbook)
        let local = try await recipientHistory.attempts(for: original.textbook)
        let learner = try await recipientHistory.attempts(for: imported.textbook)
        XCTAssertEqual(sender, [old]); XCTAssertEqual(local, [old]); XCTAssertEqual(learner, [answer])
        XCTAssertEqual(imported.record.data, original.data)
    }

    func testBoundedFileReaderAcceptsRegularFilesAndRefusesDirectorySymlinkAndOversize() throws {
        let archive = try SharedTextbookArchive(record: record())
        let file = directory.appendingPathComponent("book.json")
        try archive.data.write(to: file)
        XCTAssertEqual(try SharedTextbookArchive.read(from: file).record.data, archive.record.data)
        XCTAssertThrowsError(try SharedTextbookArchive.read(from: directory))
        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try SharedTextbookArchive.read(from: link))
        try Data(repeating: 32, count: SharedTextbookArchive.maximumBytes + 1).write(to: file)
        XCTAssertThrowsError(try SharedTextbookArchive.read(from: file))
    }

    func testConcurrentImportsCannotReplaceSameOriginVersion() async throws {
        let a = try SharedTextbookArchive(record: record(version: 7))
        let b = try SharedTextbookArchive(record: record(bookID: a.record.bookID, version: 7, correct: "second"))
        let one = try SharedTextbookStore(directory: directory), two = try SharedTextbookStore(directory: directory)
        let first = Task { () -> Bool in
            do { try await one.importArchive(a); return true }
            catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion); return false }
        }
        let second = Task { () -> Bool in
            do { try await two.importArchive(b); return true }
            catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .conflictingVersion); return false }
        }
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let saved = try await one.archives()
        XCTAssertEqual(saved.map(\.record.data), [results[0] ? a.record.data : b.record.data])
    }

    private func record(bookID: UUID = UUID(), version: Int = 1, correct: String = "first", extraIn: String? = nil) throws -> GeneratedTextbookRecord {
        let text = "A model produces text. 日本語と{\"key\":\"value\"}を保存します。"
        let article = FeedArticle(id: "article", feedID: "feed", title: "出典", url: URL(string: "https://source.invalid/paper"), content: text,
                                  publishedAt: Date(timeIntervalSinceReferenceDate: 123.125))
        let source = try GenerationSource(article: article, excerpt: text)
        func data<T: Encodable>(_ value: T, at place: String) throws -> Data {
            let encoded = try GenerationEncoding.encode(value)
            guard extraIn == place else { return encoded }
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            object["sessionToken"] = "PRIVATE_NESTED_VALUE"
            return try JSONSerialization.data(withJSONObject: object)
        }
        let request = try PreparedGenerationRequest(data: data(GenerationRequest(learningGoal: "共有と学習履歴の分離", sources: [source]), at: "request"))
        let citations = [GenerationCitation(sourceID: source.id, quote: source.excerpt)]
        let lesson = GeneratedLesson(content: LearningSection(id: "section", title: "共有教材", objective: "出典を保って共有する",
            paragraphs: [text], question: LearningQuestion(id: "question", prompt: "Fixture choice?", options: [
                LearningOption(id: "first", text: "First", explanation: "First explanation."),
                LearningOption(id: "second", text: "Second", explanation: "Second explanation."),
            ], correctOptionID: correct)), prerequisiteSectionIDs: [], assumedKnowledge: [], workedExample: "共有の例",
            explanationEvidence: citations, exampleEvidence: citations, questionEvidence: citations,
            optionEvidence: ["first": citations, "second": citations])
        let draft = try PreparedTextbookDraft(data: data(GeneratedTextbookDraft(title: "共有教材", lessons: [lesson]), at: "draft"), for: request)
        let candidate = try GenerationCandidate(draft: draft, invocation: GenerationInvocation(provider: "test-only", model: "fixture"))
        let review = GenerationReview(requestDigest: request.digest, draftDigest: draft.digest, sections: [GenerationSectionReview(sectionID: "section", checks:
            GenerationReviewCriterion.allCases.map { GenerationReviewCheck(criterion: $0, passed: true, reason: "Synthetic sharing fixture, not quality proof") })])
        let response = try GenerationReviewResponse(data: data(review, at: "review"), invocation: GenerationInvocation(provider: "test-only", model: "fixture"))
        return try GeneratedTextbookRecord(reviewed: ReviewedTextbookDraft(request: request, candidate: candidate, response: response),
            bookID: bookID, version: version, createdAt: Date(timeIntervalSinceReferenceDate: 814000000.0000001))
    }
}
