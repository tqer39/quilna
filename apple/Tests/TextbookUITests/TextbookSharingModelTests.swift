import Foundation
import XCTest
import CSQLite
import TextbookCore
@testable import TextbookUI

private actor SharingCatalog: SharedTextbookStoring {
    let gatesFirstLoad: Bool
    let failsSave: Bool
    private var entered = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    private var values: [SharedTextbookArchive] = []
    private(set) var attempts = 0
    init(gatesFirstLoad: Bool = false, failsSave: Bool = false) {
        self.gatesFirstLoad = gatesFirstLoad; self.failsSave = failsSave
    }
    func importArchive(_ archive: SharedTextbookArchive) throws {
        attempts += 1
        if failsSave { throw GeneratedTextbookStoreError.unavailable }
        values = [archive]
    }
    func archives(after cursor: GeneratedTextbookCursor?, limit: Int) async -> [SharedTextbookArchive] {
        let snapshot = values
        if !entered {
            entered = true; arrival?.resume(); arrival = nil
            if gatesFirstLoad { await withCheckedContinuation { continuation = $0 } }
        }
        return snapshot
    }
    func started() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
final class TextbookSharingModelTests: XCTestCase {
    func testCatalogRetryReopensARestoredSharedLibraryAfterRowReadFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let working = root.appendingPathComponent("working"), recovered = root.appendingPathComponent("recovered")
        let original = try fixture(), seed = try SharedTextbookStore(directory: working)
        try await seed.importArchive(original)
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        var input: OpaquePointer?, output: OpaquePointer?
        XCTAssertEqual(sqlite3_open(working.appendingPathComponent("shared-textbooks.sqlite").path, &input), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(recovered.appendingPathComponent("shared-textbooks.sqlite").path, &output), SQLITE_OK)
        let backup = try XCTUnwrap(sqlite3_backup_init(output, "main", input, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, -1), SQLITE_DONE)
        XCTAssertEqual(sqlite3_backup_finish(backup), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(input, "UPDATE textbooks SET digest='damaged'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(output); sqlite3_close(input)
        let model = TextbookSharingModel(dataDirectory: working)
        await model.load(reset: true)
        XCTAssertNotNil(model.catalogFailure)
        try FileManager.default.moveItem(at: working, to: root.appendingPathComponent("damaged"))
        try FileManager.default.moveItem(at: recovered, to: working)
        await model.load(reset: true)
        XCTAssertNil(model.catalogFailure)
        XCTAssertEqual(model.archives.map(\.record.data), [original.record.data])
    }

    func testImportRequestsFreshCatalogAfterAnOlderSnapshotIsAlreadyLoading() async throws {
        let store = SharingCatalog(gatesFirstLoad: true)
        let model = TextbookSharingModel(dataDirectory: nil, store: store)
        let loading = Task { await model.load(reset: true) }
        await store.started()
        let archive = try fixture()
        try await model.importArchive(archive)
        await store.release(); await loading.value
        XCTAssertEqual(model.archives.map(\.record.data), [archive.record.data])
        XCTAssertFalse(model.isSaving); XCTAssertFalse(model.isLoading)
    }

    func testReadingAPreviewDoesNotSaveUntilConfirmed() async throws {
        let archive = try fixture()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        try archive.data.write(to: file)
        let store = SharingCatalog(), model = TextbookSharingModel(dataDirectory: nil, store: store)
        model.message = "教材ファイルの内容や出典の対応を確認できません。取り込みませんでした。"
        let preview = try await model.read(file)
        let before = await store.attempts
        XCTAssertNil(model.message, "A new valid preview must not retain a previous import failure")
        XCTAssertEqual(before, 0); XCTAssertFalse(model.isReading)
        XCTAssertEqual(preview.data, archive.data)
        try await model.importArchive(preview)
        let after = await store.attempts
        XCTAssertEqual(after, 1)
        XCTAssertEqual(model.archives.map(\.record.data), [archive.record.data])
    }

    func testSaveFailureRemainsRetryableWithoutClaimingAnImport() async throws {
        let store = SharingCatalog(failsSave: true), model = TextbookSharingModel(dataDirectory: nil, store: store)
        do { try await model.importArchive(fixture()); XCTFail("Import failure hidden") }
        catch { XCTAssertEqual(error as? GeneratedTextbookStoreError, .unavailable) }
        XCTAssertFalse(model.isSaving); XCTAssertTrue(model.archives.isEmpty)
        let attempts = await store.attempts
        XCTAssertEqual(attempts, 1)
    }

    private func fixture() throws -> SharedTextbookArchive {
        let request = try PreparedGenerationRequest(GenerationFixture.request())
        let candidate = try GenerationFixture.candidate(request)
        let review = GenerationReview(requestDigest: request.digest, draftDigest: candidate.draft.digest,
            sections: candidate.draft.value.lessons.map { lesson in
                GenerationSectionReview(sectionID: lesson.content.id, checks: GenerationReviewCriterion.allCases.map {
                    GenerationReviewCheck(criterion: $0, passed: true, reason: "Synthetic sharing workflow, not quality proof")
                })
            })
        let response = try GenerationReviewResponse(data: JSONEncoder().encode(review),
            invocation: GenerationInvocation(provider: "synthetic", model: "reviewer"))
        return try SharedTextbookArchive(record: GeneratedTextbookRecord(
            reviewed: ReviewedTextbookDraft(request: request, candidate: candidate, response: response), version: 7))
    }
}
