import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Dict 查词" in the share sheet: looks up the text the reader selected in another app, on the same card as the
/// app, and records it in the shared 历史.
@MainActor
final class ActionViewController: UIViewController {
    private var model: LookupModel?
    private var recorder: PhoneHistoryRecorder?
    private var loading: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    private let input = SharedInputState()
    /// The request is completed once: by 完成, or when the sheet is swiped away.
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        let status = PhoneSetup.run()
        let settings = PhoneSetup.refreshSharedSettings()
        let historyURL = settings.trusted ? status.historyURL : nil
        let writer = historyURL.map { HistoryLookupWriter(url: $0) }
        let recorder = PhoneHistoryRecorder(writer: writer)
        let retentionDays = settings.retentionDays
        let model = LookupModel()
        model.services = PhoneLookupServices.make(
            options: settings.options(for: .shareExtension), engines: settings.engines, settings: settings
        )
        model.onHistoryRecord = { [weak recorder] requestID, record in
            recorder?.accept(requestID: requestID, record: record)
        }
        self.model = model
        self.recorder = recorder
        let host = UIHostingController(rootView: ExtensionCard(model: model, recorder: recorder, input: input, warning: settings.warning) { [weak self] in self?.finish() })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        loading = Task { @MainActor [weak self] in
            let result = await Self.sharedText(from: self?.extensionContext)
            guard let self, !Task.isCancelled, !self.finished else { return }
            self.input.result = result
            self.input.loading = false
            if case let .text(text) = result { self.model?.lookup(text) }
            // One finite maintenance pass, separate from record's transaction and never on MainActor.
            // Cleanup failure must not discard the lookup or present it as an unsuccessful history write.
            if let writer, !Task.isCancelled, !self.finished {
                _ = try? await writer.purgeExpired(retentionDays: retentionDays, at: Date())
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || isMovingFromParent else { return }
        // Swiped down rather than closed with 完成 (nothing is shown over the card): stop the lookup all the same.
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        loading?.cancel()
        loading = nil
        // Capture the interrupted explanation while translating is still true, before cancel resets that state.
        model?.saveWhatIsShown()
        model?.onHistoryRecord = nil
        model?.cancel() // Stops network work and both word/sentence audio.
        recorder?.closeInput()
        let context = extensionContext
        let recorder = recorder
        finishing = Task {
            // SQLite's own 3 s busy limit plus a small handoff allowance; no task group that waits past timeout.
            if let recorder { _ = await recorder.flush(timeout: .seconds(4)) }
            context?.completeRequest(returningItems: nil)
        }
    }

    nonisolated private static func bounded(_ item: Any?) -> SelectedTerm.SharedTextResult {
        SelectedTerm.boundedSharedText(item, maxBytes: PhoneLookupPolicy.absoluteByteLimit,
                                       maxCharacters: PhoneLookupPolicy.absoluteCharacterLimit)
    }

    /// Prefer a temporary file representation and read it within its callback lifetime. Neither URL-only items
    /// nor web pages are fetched. Providers are tried in order, but oversize input is never silently truncated.
    static func sharedText(from context: NSExtensionContext?) async -> SelectedTerm.SharedTextResult {
        var fallback: SelectedTerm.SharedTextResult = .empty
        for item in context?.inputItems.compactMap({ $0 as? NSExtensionItem }) ?? [] {
            if let text = item.attributedContentText {
                let result = bounded(text)
                if case .text = result { return result }
                if result == .tooLarge { return result }
            }
            for provider in item.attachments ?? [] where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                if Task.isCancelled { return .empty }
                let fileResult: SelectedTerm.SharedTextResult = await withCheckedContinuation { continuation in
                    provider.loadFileRepresentation(forTypeIdentifier: UTType.plainText.identifier) { url, _ in
                        continuation.resume(returning: bounded(url))
                    }
                }
                if case .text = fileResult { return fileResult }
                if fileResult == .tooLarge { return fileResult }
                let result = bounded(try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier))
                if case .text = result { return result }
                if result == .tooLarge { return result }
                if result == .unsupported { fallback = .unsupported }
            }
        }
        return fallback
    }
}

@MainActor
private final class SharedInputState: ObservableObject {
    @Published var loading = true
    @Published var result: SelectedTerm.SharedTextResult = .empty
}

private struct ExtensionCard: View {
    @ObservedObject var model: LookupModel
    @ObservedObject var recorder: PhoneHistoryRecorder
    @ObservedObject var input: SharedInputState
    let warning: String?
    let done: () -> Void
    /// What was shared, once it is read: a sentence's words can be tapped.
    @State private var shared: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let warning { Text(warning).font(.callout).foregroundStyle(.orange) }
                    if let failure = recorder.failure {
                        Text(failure).font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if recorder.isSaving {
                        Label("正在保存历史", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                    }
                    if input.loading {
                        ProgressView("正在读取共享文字…")
                    } else if model.query.isEmpty {
                        switch input.result {
                        case .tooLarge:
                            Text("文字超过查询上限（4000 字符或 64 KiB），未进行查询。 ").foregroundStyle(.orange)
                        case .unsupported:
                            Text("不支持此共享内容。请选中文字后共享；Dict 不下载网页链接。 ").foregroundStyle(.secondary)
                        case .empty, .text:
                            Text("没有收到文字：在其他 App 里先选中要查的词，再点「共享」→ Dict 查词。 ").foregroundStyle(.secondary)
                        }
                    } else {
                        if let shared, SentenceWords.offersWords(shared) { SentencePicker(text: shared, model: model) }
                        CardView(model: model, historyRecorder: recorder)
                    }
                }
                .padding()
            }
            .disabled(recorder.isClosing)
            .onChange(of: model.historyRequestID, initial: true) {
                recorder.activate(requestID: model.historyRequestID)
            }
            // The first lookup is of the shared text itself; later ones are of words tapped in it.
            .onChange(of: model.query) { if shared == nil, !model.query.isEmpty { shared = model.query } }
            .navigationTitle("Xdict 查词")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: done) } }
        }
    }
}
