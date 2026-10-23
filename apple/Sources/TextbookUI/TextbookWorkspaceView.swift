import SwiftUI
import TextbookCore
import UniformTypeIdentifiers

@MainActor
final class TextbookWorkspaceModel: ObservableObject {
    @Published var selected: GeneratedTextbookRecord?
    @Published private(set) var records: [GeneratedTextbookRecord] = []
    @Published private(set) var message: String?
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false
    private var store: GeneratedTextbookStore?
    private let dataDirectory: URL?

    init(dataDirectory: URL?) { self.dataDirectory = dataDirectory }

    func load(reset: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            if store == nil {
                let url = try TextbookGenerationModel.directory(dataDirectory).appendingPathComponent("textbooks.sqlite")
                store = try await Task.detached(priority: .utility) { try GeneratedTextbookStore(url: url) }.value
            }
            let cursor = reset ? nil : records.last.map { GeneratedTextbookCursor(bookID: $0.bookID, version: $0.version) }
            guard let store else { throw GeneratedTextbookStoreError.unavailable }
            let page = try await store.records(after: cursor)
            records = reset ? page : records + page
            hasMore = page.count == 20
            message = nil
        } catch { store = nil; message = error.localizedDescription }
    }

    var selectionIdentity: String { selected.map { $0.bookID.uuidString + ":" + String($0.version) } ?? "introductory" }
}

struct TextbookWorkspaceView: View {
    private let dataDirectory: URL?
    @StateObject private var model: TextbookWorkspaceModel
    @StateObject private var generation: TextbookGenerationModel
    @State private var showsComposer = false
    @State private var showsAccount = false
    @State private var showsImporter = false
    @State private var transfer: TextbookTransferPresentation?
    @State private var selectedShared: SharedTextbookArchive?
    @StateObject private var sharing: TextbookSharingModel
    @StateObject private var account: NativeAccountModel
    private let usesAuthentication: Bool
    @Environment(\.scenePhase) private var scenePhase

    init(dataDirectory: URL?, localGeneration: LocalTextbookGenerationClient? = nil,
         authentication: NativeAuthenticationClient? = nil, loginBrowser: (any NativeLoginBrowser)? = nil) {
        self.dataDirectory = dataDirectory
        _model = StateObject(wrappedValue: TextbookWorkspaceModel(dataDirectory: dataDirectory))
        _sharing = StateObject(wrappedValue: TextbookSharingModel(dataDirectory: dataDirectory))
        let remote = authentication.map { RemoteTextbookGenerationClient(authentication: $0) }
        let generation: TextbookGenerationModel
        if let remote {
            generation = TextbookGenerationModel(dataDirectory: dataDirectory, generator: remote, reviewer: remote, destination: remote.baseURL)
        } else if let localGeneration {
            generation = TextbookGenerationModel(dataDirectory: dataDirectory, generator: localGeneration, reviewer: localGeneration, isConnected: true, destination: localGeneration.baseURL)
        } else { generation = TextbookGenerationModel(dataDirectory: dataDirectory) }
        _generation = StateObject(wrappedValue: generation)
        _account = StateObject(wrappedValue: NativeAccountModel(client: authentication, remote: remote, browser: loginBrowser ?? SystemNativeLoginBrowser(),
            willChange: { generation.authenticationWillChange() }, didChange: { generation.setConnectionAvailable($0) }))
        usesAuthentication = authentication != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu {
                    Button("固定教材: モデルとエージェント") { model.selected = nil; selectedShared = nil }
                    ForEach(model.records, id: \.digest) { record in
                        Button(record.textbook.title + " v\(record.version)") { model.selected = record; selectedShared = nil }
                    }
                    Divider()
                    if model.hasMore { Button("さらに20版を読み込む") { Task { await model.load(reset: false) } } }
                    Button("教材一覧を再読み込み") { Task { await model.load(reset: true) } }
                    if !sharing.archives.isEmpty {
                        Divider()
                        ForEach(sharing.archives, id: \.record.digest) { archive in
                            Button("取り込み: " + archive.record.textbook.title + " v\(archive.record.version)") {
                                selectedShared = archive; model.selected = nil
                            }
                        }
                        if sharing.hasMore { Button("取り込み教材をさらに20版読み込む") { Task { await sharing.load(reset: false) } }.disabled(sharing.isLoading) }
                    }
                } label: { Label("教材を選ぶ", systemImage: "books.vertical") }
                .accessibilityIdentifier("choose-textbook")
                .disabled(model.isLoading)
                Spacer()
                Menu {
                    Button("選択した教材を書き出す") {
                        sharing.message = nil
                        if let selectedShared {
                            transfer = TextbookTransferPresentation(archive: selectedShared, importing: false)
                        } else if let record = model.selected {
                            Task {
                                do { transfer = TextbookTransferPresentation(archive: try await sharing.prepareExport(record), importing: false) }
                                catch { sharing.message = error.localizedDescription }
                            }
                        }
                    }.disabled(model.selected == nil && selectedShared == nil)
                    Button("教材ファイルを取り込む") { showsImporter = true }
                } label: { Image(systemName: "square.and.arrow.up").accessibilityLabel("教材ファイル") }
                    .accessibilityIdentifier("textbook-file-menu")
                    .help("教材ファイルの書き出し・取り込み")
                    .disabled(sharing.isReading || sharing.isSaving)
                Button { showsAccount = true } label: { Label("アカウント", systemImage: "person.crop.circle") }
                    .accessibilityIdentifier("native-account")
                    .disabled(sharing.isReading || sharing.isSaving)
                Button("教材を作る") { showsComposer = true }
                    .accessibilityIdentifier("create-textbook")
                    .disabled(sharing.isReading || sharing.isSaving)
            }.padding(10)
            if let message = model.message {
                HStack {
                    Text(message).font(.caption)
                    Button("一覧を再試行") { Task { await model.load(reset: true) } }
                }.padding(.horizontal)
            }
            if sharing.isReading { ProgressView("教材ファイルを準備中") }
            if let message = sharing.catalogFailure {
                HStack {
                    Text(message).font(.caption)
                    Button("取り込み一覧を再読み込み") { Task { await sharing.load(reset: true) } }
                }.padding(.horizontal)
            }
            if let message = sharing.message {
                HStack {
                    Text(message).font(.caption)
                    Button("閉じる") { sharing.message = nil }
                }.padding(.horizontal)
            }
            TextbookReaderView(dataDirectory: dataDirectory, generated: model.selected, shared: selectedShared)
                .id(selectedShared.map { "shared-" + $0.record.digest } ?? model.selectionIdentity)
        }
        .task { account.restore(); await model.load(reset: true); await sharing.load(reset: true) }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await account.refresh() } } }
        .onChange(of: generation.phase) { _, phase in if phase == .failed || phase == .completed { Task { await account.refresh() } } }
        .sheet(isPresented: $showsComposer) {
            TextbookGenerationView(model: generation, beforeStart: {
                if !usesAuthentication { return true }
                return await account.prepareForGeneration()
            }) { record in
                model.selected = record
                selectedShared = nil
                showsComposer = false
                Task { await model.load(reset: true) }
            }
        }
        .sheet(isPresented: $showsAccount) { NativeAccountView(model: account) }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                Task {
                    do { transfer = TextbookTransferPresentation(archive: try await sharing.read(url), importing: true) }
                    catch { sharing.message = error.localizedDescription }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { sharing.message = error.localizedDescription }
            }
        }
        .sheet(item: $transfer) { presentation in
            TextbookTransferView(presentation: presentation) { archive in
                try await sharing.importArchive(archive)
                selectedShared = archive; model.selected = nil
            }
        }
    }
}

struct TextbookGenerationView: View {
    @ObservedObject var model: TextbookGenerationModel
    var openBook: (GeneratedTextbookRecord) -> Void
    private let beforeStart: (() async -> Bool)?
    @Environment(\.dismiss) private var dismiss
    @State private var articleFilter = ""
    @State private var selectedArticle: FeedArticle?
    @State private var excerpt = ""
    init(model: TextbookGenerationModel, beforeStart: (() async -> Bool)? = nil, openBook: @escaping (GeneratedTextbookRecord) -> Void) {
        self.model = model; self.beforeStart = beforeStart; self.openBook = openBook
    }
    private func start() {
        Task {
            if model.retryIsSaveOnly { model.start(); return }
            if await beforeStart?() ?? true { model.start() }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(model.phase.rawValue).font(.title2.bold())
                        .accessibilityIdentifier("generation-phase")
                    if let message = model.message { Text(message).foregroundStyle(.red).textSelection(.enabled) }
                    if let request = model.request { preview(request) }
                    else { editor }
                    if model.isRunning {
                        ProgressView(model.phase.rawValue)
                        if model.canCancel { Button("生成を中止") { model.cancel() }.accessibilityIdentifier("cancel-generation") }
                        if model.destination != nil && model.canCancel { Text("中止は端末での待機を止めます。サーバーの処理や費用予約が取り消されるとは限りません。").font(.footnote) }
                        if model.phase == .cancelling { Text("画面を閉じて読書に戻れます。応答が戻っても教材は保存しません。処理が終了するまで再試行はできません。") }
                        if model.phase == .saving { Text("保存結果を確認しています。保存済みの教材は取り消されません。") }
                    } else if let result = model.result {
                        Button("保存した教材を読む") { openBook(result) }.buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("read-generated-textbook")
                        Button("別の依頼を作る") { model.edit() }
                    } else if model.request != nil {
                        if !model.isConnected && !model.retryIsSaveOnly {
                            Text("生成サービスは未接続です。送信先・モデル・費用・データ保持条件の設定後に利用できます。現在は外部送信していません。")
                                .accessibilityIdentifier("generation-disconnected")
                        }
                        Button(model.canRetry ? (model.retryIsSaveOnly ? "保存だけ再試行" : "この依頼を再試行") : "この内容で教材を生成") { start() }
                            .buttonStyle(.borderedProminent).disabled(!model.isConnected && !model.retryIsSaveOnly)
                            .accessibilityIdentifier("start-generation")
                        Button("依頼を編集（生成候補は破棄）") { model.edit() }
                    }
                }.padding().frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            }
            .navigationTitle("保存記事から教材を作る")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.canCancel ? "中止して閉じる" : "閉じる") {
                        if model.requestClose() { dismiss() }
                    }.disabled(!model.canClose)
                        .accessibilityIdentifier("close-generation")
                }
            }
        }
        .interactiveDismissDisabled(!model.canClose)
        .onDisappear { model.cancel() }
        .task { if model.articles.isEmpty { await model.loadSources() } }
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 680, minHeight: 560, idealHeight: 780)
        #endif
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("学びたい内容", text: $model.learningGoal, axis: .vertical)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("generation-goal")
            Text("出典は最大3記事。最近の記事とブックマークから選び、送る原文の範囲を確認します。翻訳本文と回答履歴は送りません。")
                .font(.footnote)
            ForEach(model.sources) { source in
                HStack {
                    Text(source.title)
                    Spacer()
                    Button("外す") { model.removeSource(source.id) }.disabled(model.addingSource)
                }
            }
            if model.sources.count < 3 {
                TextField("保存記事のタイトルを絞り込む", text: $articleFilter).textFieldStyle(.roundedBorder)
                if model.isLoadingSources { ProgressView("保存記事を読み込み中") }
                if let failure = model.sourceFailure { Text(failure).foregroundStyle(.red) }
                Button("保存記事を再読み込み") { Task { await model.loadSources() } }.disabled(model.isLoadingSources)
                let matches = model.articles.filter { articleFilter.isEmpty || $0.title.localizedCaseInsensitiveContains(articleFilter) }
                if matches.isEmpty && !model.isLoadingSources { Text("記事がありません。情報収集タブで記事を保存してください。") }
                if matches.count > 50 { Text("一致した\(matches.count)件の先頭50件を表示しています。タイトルで絞り込めます。").font(.caption) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(matches.prefix(50)) { article in
                            Button(article.title.isEmpty ? "無題の記事" : article.title) {
                                selectedArticle = article
                                excerpt = Self.initialExcerpt(article.translationSourceBody)
                            }
                            .disabled(model.addingSource || model.sources.contains { $0.articleID == article.id })
                        }
                    }
                }.frame(height: 160)
                if let article = selectedArticle {
                    Divider()
                    Text(article.title).font(.headline)
                    Text("原文の先頭を仮入力しています。教材に必要な連続した範囲に編集してください。")
                        .font(.footnote)
                    DisclosureGroup("保存した原文を確認") { Text(article.translationSourceBody).textSelection(.enabled) }
                    TextEditor(text: $excerpt).frame(minHeight: 140)
                        .accessibilityLabel("教材に使う原文の抜粋").accessibilityIdentifier("generation-excerpt")
                    Text("\(excerpt.utf8.count) / 6,000バイト").font(.caption)
                    Button("この抜粋を出典に追加") { Task { await model.addSource(article, excerpt: excerpt) } }
                        .disabled(model.addingSource || model.sources.contains { $0.articleID == article.id })
                        .accessibilityIdentifier("add-generation-source")
                }
            }
            Button("依頼内容を確認") { model.prepare() }
                .disabled(model.sources.isEmpty || model.addingSource).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("preview-generation")
        }
    }

    private func preview(_ request: PreparedGenerationRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let destination = model.destination { Text("送信先: " + destination.absoluteString).font(.footnote) }
            Text("学習目標: " + request.value.learningGoal).font(.headline)
            ForEach(request.value.sources) { source in
                VStack(alignment: .leading, spacing: 6) {
                    Text(source.title).font(.headline)
                    Text(source.excerpt).textSelection(.enabled)
                    if let url = source.url { Text(url.absoluteString).font(.caption).textSelection(.enabled) }
                    else { Text("元記事URLの提供なし").font(.caption) }
                    if let date = source.publishedAt { Text("フィードの公開日: " + date.formatted()).font(.caption) }
                    else { Text("フィードの公開日: 不明").font(.caption) }
                    if let date = source.updatedAt { Text("フィードの更新日: " + date.formatted()).font(.caption) }
                    Text("出典の固定日時: " + source.capturedAt.formatted()).font(.caption)
                    Text(source.translation == nil ? "翻訳への参照なし" : "保存済み日本語訳への参照あり（訳文は送信しません）").font(.caption)
                }
                Divider()
            }
            Text("この依頼では、原文の抜粋と出典情報を固定します。記事が更新されても、ここに表示した内容は変わりません。")
                .font(.footnote)
        }.accessibilityIdentifier("generation-preview")
    }

    private static func initialExcerpt(_ text: String) -> String {
        var result = ""
        var size = 0
        for character in text {
            let count = String(character).utf8.count
            if size + count > GenerationSource.maximumExcerptBytes { break }
            result.append(character); size += count
        }
        return result
    }
}
