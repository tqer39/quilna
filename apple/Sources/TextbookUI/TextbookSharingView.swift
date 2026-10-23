import SwiftUI
import UniformTypeIdentifiers
import TextbookCore

@MainActor
final class TextbookSharingModel: ObservableObject {
    @Published private(set) var archives: [SharedTextbookArchive] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isReading = false
    @Published private(set) var isSaving = false
    @Published private(set) var hasMore = false
    @Published private(set) var catalogFailure: String?
    @Published var message: String?
    private let dataDirectory: URL?
    private var store: (any SharedTextbookStoring)?
    private let ownsStore: Bool
    private var needsReload = false

    init(dataDirectory: URL?, store: (any SharedTextbookStoring)? = nil) {
        self.dataDirectory = dataDirectory; self.store = store; ownsStore = store == nil
    }

    private func storage() async throws -> any SharedTextbookStoring {
        if let store { return store }
        let directory = try TextbookGenerationModel.directory(dataDirectory)
        let opened = try await Task.detached(priority: .utility) { try SharedTextbookStore(directory: directory) }.value
        store = opened
        return opened
    }

    func load(reset: Bool) async {
        guard !isLoading else { needsReload = needsReload || reset; return }
        isLoading = true
        defer { isLoading = false }
        var resetting = reset
        repeat {
            needsReload = false
            do {
                let store = try await storage()
                let last = resetting ? nil : archives.last
                let page = try await store.archives(after: last.map { GeneratedTextbookCursor(bookID: $0.record.bookID, version: $0.record.version) }, limit: 20)
                archives = resetting ? page : archives + page
                hasMore = page.count == 20
                catalogFailure = nil
            } catch {
                if ownsStore { store = nil }
                catalogFailure = error.localizedDescription
            }
            resetting = true
        } while needsReload
    }

    func read(_ url: URL) async throws -> SharedTextbookArchive {
        guard !isReading, !isSaving else { throw SharedTextbookError.busy }
        message = nil
        isReading = true
        defer { isReading = false }
        let task = Task.detached(priority: .utility) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try SharedTextbookArchive.read(from: url)
        }
        let archive = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return archive
    }

    func prepareExport(_ record: GeneratedTextbookRecord) async throws -> SharedTextbookArchive {
        guard !isReading, !isSaving else { throw SharedTextbookError.busy }
        message = nil
        isReading = true
        defer { isReading = false }
        let archive = try await Task.detached(priority: .utility) { try SharedTextbookArchive(record: record) }.value
        try Task.checkCancellation()
        return archive
    }

    func importArchive(_ archive: SharedTextbookArchive) async throws {
        guard !isSaving else { throw SharedTextbookError.busy }
        isSaving = true
        defer { isSaving = false }
        do { try await storage().importArchive(archive) }
        catch { if ownsStore { store = nil }; throw error }
        await load(reset: true)
    }
}

struct TextbookTransferPresentation: Identifiable {
    let archive: SharedTextbookArchive
    let importing: Bool
    var id: String { (importing ? "import-" : "export-") + archive.record.digest }
}

private struct TextbookArchiveDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let archive: SharedTextbookArchive
    init(archive: SharedTextbookArchive) { self.archive = archive }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw SharedTextbookError.unreadableFile }
        archive = try SharedTextbookArchive(data: data)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: archive.data)
    }
}

struct TextbookTransferView: View {
    let presentation: TextbookTransferPresentation
    let onImport: (SharedTextbookArchive) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var saving = false
    @State private var message: String?

    private var archive: SharedTextbookArchive { presentation.archive }
    private var record: GeneratedTextbookRecord { archive.record }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(presentation.importing ? "教材を取り込む" : "教材を書き出す").font(.title2.bold())
            Text(record.textbook.title).font(.headline)
            Text("教材 v\(record.version) ・\(record.textbook.sections.count)節 ・出典\(record.reviewed.request.value.sources.count)件")
                .font(.subheadline)
            Text("本文・問題・解説・出典の引用とURLを含みます。共有してよい内容か確認してください。回答履歴・成績・アカウントの認証情報は含めません。")
                .font(.callout)
            if presentation.importing {
                Text("共有元の検証記録を含む教材です。この端末で内容の正しさを再検証したものではありません。学習履歴はあなたの端末に別に保存します。")
                    .font(.callout)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text("学習目標").font(.headline)
                    Text(record.reviewed.request.value.learningGoal)
                    ForEach(record.reviewed.candidate.draft.value.lessons, id: \.content.id) { lesson in
                        DisclosureGroup(lesson.content.title) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(lesson.content.objective)
                                if !lesson.assumedKnowledge.isEmpty { Text("前提知識: " + lesson.assumedKnowledge.joined(separator: "、")) }
                                ForEach(Array(lesson.content.paragraphs.enumerated()), id: \.offset) { _, text in Text(text) }
                                Text(lesson.workedExample)
                                Text(lesson.content.question.prompt).bold()
                                ForEach(lesson.content.question.options) { option in
                                    Text(option.text + (option.id == lesson.content.question.correctOptionID ? "（正解）" : ""))
                                    Text(option.explanation).font(.callout)
                                }
                            }.padding(.top, 8)
                        }
                    }
                    Text("含まれる出典・引用").font(.headline)
                    ForEach(record.reviewed.request.value.sources) { source in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(source.title).font(.headline)
                            if let url = source.url { Text(url.absoluteString).font(.caption).textSelection(.enabled) }
                            if let date = source.publishedAt { Text("公開日: " + date.formatted()).font(.caption) }
                            Text(source.excerpt).textSelection(.enabled)
                            DisclosureGroup("出典の詳細") {
                                Text("記事: " + source.articleID).textSelection(.enabled)
                                Text("フィード: " + source.feedID).textSelection(.enabled)
                                if let remoteID = source.remoteID { Text("元の識別子: " + remoteID).textSelection(.enabled) }
                                Text("取得日時: " + source.capturedAt.formatted())
                            }.font(.caption)
                        }
                    }
                    DisclosureGroup("共有元の作成・検証の記録") {
                        Text("作成: " + record.reviewed.candidate.invocation.provider + " / " + record.reviewed.candidate.invocation.model)
                        Text("検証: " + record.reviewed.reviewResponse.invocation.provider + " / " + record.reviewed.reviewResponse.invocation.model)
                        Text("作成日時: " + record.createdAt.formatted())
                        Text("検証記録は内容の正しさを保証するものではありません。出典も照合してください。")
                        ForEach(archive.review.sections, id: \.sectionID) { section in
                            ForEach(section.checks, id: \.criterion) { check in Text(check.reason) }
                        }
                    }.font(.caption)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
            }
            if let message { Text(message).font(.callout).accessibilityIdentifier("textbook-transfer-message") }
            HStack {
                Button("閉じる") { dismiss() }.disabled(saving || exporting)
                Spacer()
                if presentation.importing {
                    Button(saving ? "保存中" : "取り込む") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await onImport(archive); dismiss() }
                            catch { message = error.localizedDescription }
                        }
                    }.disabled(saving).accessibilityIdentifier("confirm-textbook-import")
                } else {
                    Button("保存先を選ぶ") { exporting = true }
                        .accessibilityIdentifier("confirm-textbook-export")
                }
            }
        }
        .padding(20)
        .frame(idealWidth: 640, idealHeight: 720)
        .interactiveDismissDisabled(saving || exporting)
        .fileExporter(isPresented: $exporting, document: TextbookArchiveDocument(archive: archive), contentType: .json,
                      defaultFilename: "TsumikiText-v\(record.version)") { result in
            switch result {
            case .success: message = "教材ファイルを書き出しました。"
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
    }
}
