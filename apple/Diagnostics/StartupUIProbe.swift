import AppKit
import Darwin
import SwiftUI
import TextbookCore
@testable import TextbookUI

private struct OfflineFetcher: FeedFetching {
    func fetch(_ subscription: FeedSubscription) throws -> FeedFetchResult {
        throw FeedError.httpStatus(503)
    }
}

@MainActor
private struct ProbeContent: View {
    @StateObject private var model: FeedReaderModel

    init(directory: URL) throws {
        let store = try ReadFirstFeedLibraryStore(directory: directory)
        _model = StateObject(wrappedValue: FeedReaderModel(store: store, fetcher: OfflineFetcher()))
    }

    var body: some View {
        FeedReaderView(model: model)
            .onChange(of: model.articles.count, initial: true) { _, count in
                FileHandle.standardOutput.write(Data("startup-ui: cachedRows=\(count)\n".utf8))
            }
    }
}

@MainActor
private final class ProbeDelegate: NSObject, NSApplicationDelegate {
    let directory: URL
    var window: NSWindow?
    init(directory: URL) { self.directory = directory }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1080, height: 780),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.minSize = NSSize(width: 720, height: 600)
            window.contentView = NSHostingView(rootView: try ProbeContent(directory: directory))
            self.window = window
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            FileHandle.standardOutput.write(Data("startup-ui: window-created\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("startup-ui: \(error)\n".utf8))
            NSApp.terminate(nil)
        }
    }
}

/// Explicit window creation does not wait for SwiftUI App scene activation.
/// This hosts the real reader; markers are not first-frame/UI readiness times.
@main
struct StartupUIProbe {
    @MainActor
    static func main() {
        guard CommandLine.arguments.count == 2 else {
            FileHandle.standardError.write(Data("usage: StartupUIProbe synthetic-data-directory\n".utf8))
            exit(64)
        }
        let application = NSApplication.shared
        let delegate = ProbeDelegate(directory: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { application.run() }
    }
}
