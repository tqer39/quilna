import Foundation
import XCTest
import CSQLite
import TextbookCore
@testable import TextbookUI

@MainActor
final class TextbookWorkspaceModelTests: XCTestCase {
    func testCatalogRetryReopensRestoredGeneratedLibraryAfterRowFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let working = root.appendingPathComponent("working"), recovered = root.appendingPathComponent("recovered")
        let request = try PreparedGenerationRequest(GenerationFixture.request())
        let candidate = try GenerationFixture.candidate(request)
        let review = GenerationReview(requestDigest: request.digest, draftDigest: candidate.draft.digest,
            sections: candidate.draft.value.lessons.map { lesson in
                GenerationSectionReview(sectionID: lesson.content.id, checks: GenerationReviewCriterion.allCases.map {
                    GenerationReviewCheck(criterion: $0, passed: true, reason: "Synthetic catalog recovery fixture")
                })
            })
        let response = try GenerationReviewResponse(data: JSONEncoder().encode(review),
            invocation: GenerationInvocation(provider: "synthetic", model: "reviewer"))
        let record = try GeneratedTextbookRecord(reviewed: ReviewedTextbookDraft(request: request, candidate: candidate, response: response))
        let store = try GeneratedTextbookStore(url: working.appendingPathComponent("textbooks.sqlite"))
        try await store.save(record, expectedPreviousVersion: 0)
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        var input: OpaquePointer?, output: OpaquePointer?
        XCTAssertEqual(sqlite3_open(working.appendingPathComponent("textbooks.sqlite").path, &input), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(recovered.appendingPathComponent("textbooks.sqlite").path, &output), SQLITE_OK)
        let backup = try XCTUnwrap(sqlite3_backup_init(output, "main", input, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, -1), SQLITE_DONE)
        XCTAssertEqual(sqlite3_backup_finish(backup), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(input, "UPDATE textbooks SET digest='damaged'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(output); sqlite3_close(input)
        let model = TextbookWorkspaceModel(dataDirectory: working)
        await model.load(reset: true)
        XCTAssertNotNil(model.message); XCTAssertTrue(model.records.isEmpty)
        try FileManager.default.moveItem(at: working, to: root.appendingPathComponent("damaged"))
        try FileManager.default.moveItem(at: recovered, to: working)
        await model.load(reset: true)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.records.map(\.data), [record.data])
    }
}
