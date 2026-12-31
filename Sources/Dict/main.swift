import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = LookupModel()
    private lazy var panel = LookupPanel(model: model)
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey?
    private var selectionTask: Task<Void, Never>?
    /// How the last ⌥D read the selection, for 设置 › 通用 › 复制取词诊断信息.
    private var lastCaptureDiagnostics = "还没有取过词"
    private let hover = HoverWatcher()
    /// Whether this run already said that hovering here needs Screen Recording.
    private var toldAboutScreenRecording = false

    static let hoverDefaultsKey = "hoverLookup"
    private var hoverEnabled: Bool { UserDefaults.standard.bool(forKey: Self.hoverDefaultsKey) }

    func applicationWillTerminate(_ notification: Notification) {
        // The speaker's helpers would end anyway once Dict's pipes close; this closes them now.
        CodexAppServer.shared.shutdownSynchronously()
        EdgeSpeech.shared.shutdown()
        KokoroSpeech.shared.shutdown()
        // A Kokoro download would go on without Dict to show it; the next 下载 starts it again.
        KokoroInstaller.shared.terminateOnExit()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "character.book.closed", accessibilityDescription: "Xdict")

        let menu = Self.statusMenu(target: self)
        statusItem.menu = menu

        hotKey = HotKey(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey)) { [weak self] in
            Task { @MainActor in self?.lookupSelection() }
        }
        if hotKey == nil {
            menu.items.first?.title = "查询选中文字（⌥D 注册失败）"
            let alert = NSAlert()
            alert.messageText = "无法注册快捷键 ⌥D"
            alert.informativeText = "可能已被其他应用占用。仍可通过菜单栏图标查词。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }

        // Apple's dictionaries, when chosen: found and, the first time, indexed in the background; ECDICT serves meanwhile.
        AppleReferenceManager.shared.refresh()
        model.history = .shared
        HistoryWindow.shared.lookUp = { [weak self] entry in self?.lookUp(entry) }

        UserDefaults.standard.register(defaults: [Self.hoverDefaultsKey: true])
        hover.onRead = { [weak self] result in self?.showHover(result) }
        hover.onMoved = { [weak self] result in
            guard let self, self.panel.isVisible, let frame = result.context?.frame else { return }
            self.panel.showNearMouse(takingFocus: false, avoiding: frame)
        }
        hover.onNeedsScreenRecording = { [weak self] in self?.hoverNeedsScreenRecording() }
        hover.onOptionTap = { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.panel.dismiss()
        }
        if hoverEnabled {
            hover.start()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                ScreenText.warmUpVision()
            }
        }
        SettingsWindow.shared.hoverChanged = { [weak self] on in
            if on {
                self?.hover.start()
                ScreenText.warmUpVision()
            } else {
                self?.hover.stop()
            }
        }
        SettingsWindow.shared.diagnostics = { [weak self] in
            [self?.lastCaptureDiagnostics ?? "", self?.hover.diagnostics ?? "", LookupTiming.diagnostics]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        }

        KeyStore.migrate()
        if !Selection.isTrusted { Selection.promptForAccessibility() }
    }

    /// The menu bar icon's menu: the actions, then 设置… and 退出, as Mac menu bar apps have them. Every switch
    /// (hovering, autoplay, the local model, permissions) is in the settings window.
    static func statusMenu(target: AnyObject?) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
        }
        add("查询选中文字", #selector(lookupSelection), "d", .option)
        add("手动输入…", #selector(lookupManual))
        add("历史与收藏…", #selector(openHistory), "y")
        menu.addItem(.separator())
        add("设置…", #selector(openSettings), ",")
        menu.addItem(.separator())
        add("退出 Xdict", #selector(NSApplication.terminate(_:)), "q")
        menu.items.last?.target = nil  // NSApp, through the responder chain
        return menu
    }

    /// Menu-bar apps have no visible menu bar, but ⌘C/⌘V/⌘A in text fields (and ⌘W) only work
    /// when a main menu provides those key equivalents.
    private static func makeEditMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        // ⌘W closes the history window.
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        return main
    }

    @objc func lookupSelection() {
        // ⌥D is pressed with ⌥ held: a selection lookup, not a hover.
        hover.interrupt()
        let previous = selectionTask
        previous?.cancel()
        selectionTask = Task {
            // Captures run one at a time: an overlapping ⌘C would snapshot the other capture's copy as "the user's clipboard".
            await previous?.value
            // A newer ⌥D (or manual input) superseded this one while it waited: don't send another ⌘C.
            guard !Task.isCancelled else { return }
            // Run the capture in its own task so cancellation can't cut it short before the clipboard is restored.
            let capture = await Task { await Selection.capture() }.value
            guard !Task.isCancelled else { return }
            lastCaptureDiagnostics = capture?.diagnostics ?? "no selection captured"
            model.needsAccessibility = !Selection.isTrusted
            model.lookup(capture?.text ?? "", context: capture?.context, captureFailure: capture?.failure)
            panel.showNearMouse(avoiding: capture?.context?.frame)
        }
    }

    @objc func lookupManual() {
        selectionTask?.cancel()
        model.needsAccessibility = false
        model.lookup("")
        panel.showNearMouse()
    }

    @objc func openHistory() { HistoryWindow.shared.show() }

    /// Opening Dict.app again while it runs shows the history window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        HistoryWindow.shared.show()
        return false
    }

    /// Looks a history entry up again in the popup, in the sentence it was read in.
    private func lookUp(_ entry: HistoryEntry) {
        selectionTask?.cancel()
        model.needsAccessibility = false
        model.lookup(entry.query, context: entry.context?.sentenceContext)
        panel.showNearMouse()
    }

    /// The word under the pointer, shown without taking focus from the app being read.
    private func showHover(_ result: HoverResult) {
        lastCaptureDiagnostics = (["hover: \(result.bundleID ?? "?")"]
            + (result.diagnostics.isEmpty ? ["read through Accessibility"] : result.diagnostics)
            + [result.context == nil ? "result: word, no sentence" : "result: word + \(ContextCapture.shown(result.context!.sentence))"
               + (result.context?.complete == false ? " (may be cut)" : "")]).joined(separator: "\n")
        selectionTask?.cancel()
        model.needsAccessibility = false
        model.lookup(result.word, context: result.context)
        panel.showNearMouse(takingFocus: false, avoiding: result.context?.frame)
    }

    /// Hovering over text that is only pixels (Kindle) needs Screen Recording: said once per run.
    private func hoverNeedsScreenRecording() {
        guard !toldAboutScreenRecording else { return }
        toldAboutScreenRecording = true
        ScreenText.requestPermission()
        model.needsAccessibility = false
        model.lookup("", captureFailure: .screenRecording)
        panel.showNearMouse(takingFocus: false)
    }

    @objc func openSettings() { SettingsWindow.shared.show() }
}

/// For the command-line probes: puts the named reference source in force for this run only, waiting for Apple's index to be
/// built or loaded; says what is in force, and exits if the name is not one.
@MainActor func useSource(_ name: String?) async {
    guard let name else { return }
    guard let source = ReferenceSource(rawValue: name) else {
        print("unknown --source \(name); use one of:", ReferenceSource.allCases.map(\.rawValue).joined(separator: ", "))
        exit(2)
    }
    let manager = AppleReferenceManager.shared
    manager.useForThisRun(source)
    while case .building = manager.state { try? await Task.sleep(nanoseconds: 200_000_000) }
    print("source: asked for \(source.rawValue), in force \(manager.effective.rawValue), \(manager.state)")
}

/// `Dict --selftest <word>`: run the full lookup pipeline and print every stage; exits non-zero
/// if MW or the explanation fails. A word MW found without audio is reported ("MW: no audio"), not a failure.
/// Options: `--model <name>` overrides the local model, `--engine claudeCode|codex|claudeAPI|local` overrides the setting,
/// `--sentence "<text>"` treats <word> as selected inside that sentence and picks its sense in context,
/// `--source apple|ecdict` takes the word knowledge from Apple's dictionaries or ECDICT for this run (the setting is left alone),
/// `--ecdict off` leaves the Chinese reference out of the prompt, `--mw off` leaves Merriam-Webster out, `--defs on` also translates every MW definition (中文参考), `--dump <dir>` saves the raw MW responses there (never the request, which carries the keys).
@MainActor func selfTest(_ word: String, options: [String: String]) {
    Task {
        await useSource(options["source"])
        var ok = true
        let keys = KeyStore.Key.allCases.map { "\($0.rawValue)=\(KeyStore.get($0) == nil ? "no" : "yes")" }
        print("keys:", keys.joined(separator: " "), "| ECDICT:", ECDict.shared.isAvailable ? "yes" : "no",
              "| engines:", Explainer.engines.map(\.rawValue).joined(separator: ">"), "| Claude Code:", ClaudeCode.executablePath ?? "no", "| ant:", Claude.isConfigured ? "logged in" : "no")
        if let dir = options["dump"] { await dumpResponses(word, to: dir) }
        if let name = options["engine"], Explainer.Engine(rawValue: name).map(Explainer.Engine.offered.contains) != true {
            print("unknown --engine \(name); use one of:", Explainer.Engine.offered.map(\.rawValue).joined(separator: ", "))
            exit(2)
        }

        if let sentence = options["sentence"] {
            // The sense is chosen among the dictionaries' senses: there is no in-context run without them.
            if options["mw"] == "off" || options["ecdict"] == "off" {
                print("--mw off and --ecdict off don't apply with --sentence")
                exit(2)
            }
            await contextTest(word, sentence: sentence, options: options)
            return
        }
        let (reference, lemma) = Reference.current.resolve(word)
        if let reference {
            print("\(Reference.current.source.displayName) (\(reference.word)):", reference.translations.joined(separator: " / "), "| tags:", reference.tags, "| stars:", reference.collinsStars, "| lemma of query:", lemma ?? "-")
        }
        let kind = Prompts.classify(word)
        var sources: [DefinitionSource] = []
        // `--mw off`: as when Merriam-Webster has no entry, to try the explanation without its definitions.
        if kind != .sentence, options["mw"] != "off" {
            do {
                switch try await MerriamWebster.lookup(word) {
                case let .found(entry):
                    print("MW headword:", entry.headword)
                    for p in entry.prons {
                        print("  \(p.partOfSpeech)  \\\(p.transcription)\\  /\(p.ipa ?? "-")/  \(p.audioURL?.absoluteString ?? "-")")
                    }
                    // Idiom entries ("break the ice") have no recording; only a single word must have one.
                    // Some real words have no recording; that is reported, not a failure.
                    if kind == .word && !entry.prons.contains(where: { $0.audioURL != nil }) { print("MW: no audio") }
                    if Prompts.entryDescribes(entry, query: word, lemma: kind == .word ? lemma : nil), !entry.definitions.isEmpty {
                        sources.append(DefinitionSource(name: entry.definitionSource ?? "Merriam-Webster", groups: entry.definitions,
                                                        derivedFrom: entry.derivedWord == nil ? nil : entry.headword))
                    }
                case let .notFound(s):
                    print("MW not found; suggestions:", s)
                }
            } catch {
                print("MW error:", error.localizedDescription)
                ok = false
            }
        }
        for source in sources {
            print("definitions (\(source.name)):")
            for g in source.groups { print("  \(g.partOfSpeech) \(g.definitions.joined(separator: " | "))") }
        }

        let prompt = Prompts.make(for: word, kind: kind, sources: sources, reference: options["ecdict"] == "off" ? nil : reference)
        let engines = options["engine"].flatMap(Explainer.Engine.init(rawValue:)).map(Explainer.chain) ?? Explainer.engines
        let timing = options["timing"] == "on" ? LookupTiming(kind == .sentence ? "translation" : "explanation") : nil
        timing?.mark("lookupStarted")
        do {
            var reply = ""
            let started = Date()
            try await LookupTiming.$current.withValue(timing) {
                try await Explainer.run(
                    system: prompt.system, user: prompt.user, localModel: options["model"] ?? LookupModel().model, engines: engines,
                    onEngine: { print("--- \($0), grounded: \(!sources.isEmpty) ---") },
                    onNote: { print("note:", $0); reply = "" },
                    onChunk: { chunk in
                        if !chunk.isEmpty { timing?.mark("firstOutput") }
                        reply += chunk
                    })
            }
            print(reply)
            print(String(format: "(%.1fs)", Date().timeIntervalSince(started)))
            timing?.finish("applied")
        } catch {
            timing?.finish(error is CancellationError ? "cancelled" : "failed")
            print("explanation error:", error.localizedDescription)
            ok = false
        }
        if let timing { print("timing:", timing.summary) }
        if options["defs"] == "on", !sources.isEmpty {
            let translation = Prompts.definitionTranslation(sources)
            var text = ""
            do {
                try await Explainer.run(system: translation.system, user: translation.user,
                                        localModel: options["model"] ?? LookupModel().model, engines: engines,
                                        onEngine: { print("--- 中文参考 via \($0) ---") }, onNote: { print("note:", $0); text = "" },
                                        onChunk: { text += $0 })
                let byIndex = Prompts.parseNumberedTranslations(text)
                for (i, definition) in translation.numbered.enumerated() {
                    print("  \(definition)\n    → \(byIndex[i] ?? "（缺失）")")
                }
                if byIndex.count != translation.numbered.count { print("missing translations"); ok = false }
            } catch {
                print("definition translation error:", error.localizedDescription)
                ok = false
            }
        }
        exit(ok ? 0 : 1)
    }
}

/// The in-context path: candidate senses for the selected occurrence, then the model's pick.
@MainActor private func contextTest(_ word: String, sentence: String, options: [String: String]) async {
    guard let context = SentenceContext.locating(word, in: sentence) else {
        print("'\(word)' is not a whole word in the sentence")
        exit(2)
    }
    let started = Date()
    let engines = options["engine"].flatMap(Explainer.Engine.init(rawValue:)).map(Explainer.chain) ?? Explainer.engines
    // Instrument the actual cold operation once; never pre-gather and silently warm its caches.
    let timing = options["timing"] == "on" ? LookupTiming("context") : nil
    timing?.mark("lookupStarted")
    let modelStart = Date()
    do {
        // The same two-pass choice the popup runs.
        let (result, candidates) = try await ContextSenses.choose(word, in: context, model: options["model"] ?? LookupModel().model,
                                                                  engines: engines, timing: timing, onEngine: { print("--- \($0) ---") },
                                                                  onNote: { print("note:", $0) },
                                                                  onPartial: { text in
                                                                      if timing != nil, !StructuredPreview.fields(in: text).meaning.isEmpty { timing?.mark("firstMeaning") }
                                                                  }, onDecision: { object, candidates in
                                                                      guard options["decision"] == "on" else { return }
                                                                      print("decision: status=\(object["status"] ?? "?") chosen=\(object["chosen"] ?? "?")")
                                                                      for (index, sense) in candidates.enumerated() {
                                                                          print("  n=\(index + 1) \(sense.headword) \(sense.partOfSpeech) — \(sense.text.prefix(90))")
                                                                      }
                                                                  })
        print(String(format: "candidates (%d, %.1fs total, choice %.1fs):", candidates.count, Date().timeIntervalSince(started),
                     Date().timeIntervalSince(modelStart)))
        for (i, sense) in candidates.enumerated() where sense.isPhrase || i < 6 || sense.id == result.chosen?.id {
            print("  \(i + 1). [\(sense.isPhrase ? "phrase" : "word")] \(sense.headword) \(sense.partOfSpeech) — \(sense.text.prefix(90))  (\(sense.source))")
        }
        print("status:", result.status.rawValue)
        if let chosen = result.chosen {
            print("chosen: [\(chosen.isPhrase ? "phrase" : "word")] \(chosen.headword) — \(chosen.text)")
        }
        print("meaning_zh:", result.meaningZh)
        print("sentence_zh:", result.sentenceZh)
        if !result.meaningZh.isEmpty { timing?.mark("firstMeaning") }
        timing?.finish("applied")
        if let timing { print("timing:", timing.summary) }
        exit(0)
    } catch {
        timing?.finish(error is CancellationError ? "cancelled" : "failed")
        if let timing { print("timing:", timing.summary) }
        print("selection error:", error.localizedDescription)
        exit(1)
    }
}

@MainActor private func dumpResponses(_ word: String, to dir: String) async {
    func save(_ data: Data, _ name: String) {
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(word).json"))
    }
    for (ref, key) in [(MWAPI.Reference.collegiate, KeyStore.get(.mwCollegiate)), (.learners, KeyStore.get(.mwLearners))] {
        guard let key, let slug = MerriamWebster.pathSegment(word.lowercased()),
              let url = URL(string: "https://www.dictionaryapi.com/api/v3/references/\(ref.rawValue)/json/\(slug)?key=\(key)"),
              let (data, _) = try? await URLSession.shared.data(from: url) else { continue }
        save(data, ref.rawValue)
    }
}

// Writing to a child whose stdin has closed raises SIGPIPE, which would terminate Dict; let write() throw instead.
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let args = CommandLine.arguments
    #if DEBUG || DICT_PROBES
    ContextCapture.showTextInReports = args.contains("--show-text")
    #endif
    // `Dict --apple-audit`: whether this build can still read the NOAD and Oxford Chinese dictionaries on this Mac.
    // `Dict --apple-build <file.sqlite>`: builds the lexical index and reports how long it took and what is in it.
    if let i = args.firstIndex(of: "--apple-build"), i + 1 < args.count {
        print(AppleAudit.build(to: URL(fileURLWithPath: args[i + 1])), terminator: "")
        exit(0)
    }
    // `Dict --apple-word <index.sqlite> <word>…`: what the index says about each word.
    if let i = args.firstIndex(of: "--apple-word"), i + 2 < args.count {
        print(AppleAudit.words(index: URL(fileURLWithPath: args[i + 1]), Array(args[(i + 2)...])), terminator: "")
        exit(0)
    }
    if args.contains("--apple-audit") {
        print(AppleAudit.run(), terminator: "")
        exit(0)
    }
    // `open -g Dict.app --args --settings <prefix> [--engine <engine> | --engines <a,b>] [--without-helpers]`: each tab
    // of the settings window as it shows (with those engines on, without saving them; as on a Mac with neither Edge
    // nor Kokoro), title bar and toolbar included, saved as <prefix>-<tab>.png.
    if let i = args.firstIndex(of: "--settings"), i + 1 < args.count {
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let engine = args.firstIndex(of: "--engine").flatMap { $0 + 1 < args.count ? Explainer.Engine(rawValue: args[$0 + 1]) : nil }
            if args.contains("--without-helpers") {
                VoiceAvailability.assumeNoHelpers = true
                AppDefaults.store = UserDefaults(suiteName: "io.github.enjoytimes.dict.settings-probe")!
            }
            // `--engines a,b`: that list, in that order; `--engine a`: it, then the local model.
            let listed = args.firstIndex(of: "--engines").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                .map { $0.split(separator: ",").compactMap { Explainer.Engine(rawValue: String($0)) } }
            let window = SettingsWindow.makeWindow(engines: listed ?? engine.map(Explainer.chain) ?? Explainer.engines)
            window.orderFrontRegardless()
            let tabs = window.contentViewController as! NSTabViewController
            for (n, tab) in SettingsTab.allCases.enumerated() {
                tabs.selectedTabViewItemIndex = n
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let frame = window.contentView?.superview,
                      let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(args[i + 1])-\(tab).png"))
                print(tab, window.title, window.frame.size)
            }
            exit(0)
        }
        app.run()
    }
    // `open -g Dict.app --args --history <prefix>`: the history window over a few sample lookups (a history of its
    // own in the temporary folder, never the reader's), saved as <prefix>-hidden.png, -one.png (👁 on the first
    // word) and -all.png (显示全部中文).
    if let i = args.firstIndex(of: "--history"), i + 1 < args.count {
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dict-history-probe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = HistoryStore(url: folder.appendingPathComponent("history.sqlite"))
            let samples: [(String, String?, String, String, String)] = [
                ("ledger", "She wrote every payment in the ledger before closing the shop.", "账簿", "她关店前把每笔付款都记进了账簿。", ""),
                ("bank", "We sat on the bank of the river and watched the boats.", "河岸", "我们坐在河岸上看船。", ""),
                ("glance", nil, "", "", "**n.** 一瞥；扫视\n**v.** 匆匆一看"),
            ]
            for (n, (word, sentence, meaning, translation, explanation)) in samples.enumerated().reversed() {
                guard let id = store.begin(query: word, sentence: sentence.flatMap { SentenceContext.locating(word, in: $0) },
                                           at: Date().addingTimeInterval(Double(-n) * 600)) else { continue }
                var snapshot = LookupSnapshot()
                snapshot.headword = word
                snapshot.explanation = explanation
                if let sentence, let located = SentenceContext.locating(word, in: sentence) {
                    var context = HistoryEntry.Context(sentence: sentence, location: located.target.location, length: located.target.length)
                    context.meaningZh = meaning
                    context.sentenceZh = translation
                    snapshot.context = context
                }
                store.update(id, with: snapshot)
            }
            var one = MeaningVisibility()
            if let first = store.entries.first { one.toggle(first.id) }
            var all = MeaningVisibility()
            all.toggleAll()
            for (name, visibility) in [("hidden", MeaningVisibility()), ("one", one), ("all", all)] {
                let view = HistoryView(store: store, visibility: visibility, play: { _ in }, lookUp: { _ in })
                let window = NSWindow(contentViewController: NSHostingController(rootView: view))
                window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
                window.setContentSize(NSSize(width: 860, height: 560))
                window.orderFrontRegardless()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if let frame = window.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                    frame.cacheDisplay(in: frame.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(args[i + 1])-\(name).png"))
                }
                window.close()
            }
            exit(0)
        }
        app.run()
    }
    #if DEBUG || DICT_PROBES
    // `open -g Dict.app --args --probe <word> --out <file>`: selects <word> in the frontmost app's focused text
    // through Accessibility, runs the ⌥D capture, and writes what it found. Must be launched with `open` so
    // the Accessibility grant applies; -g keeps the target app in front.
    if let i = args.firstIndex(of: "--probe"), i + 1 < args.count, let o = args.firstIndex(of: "--out"), o + 1 < args.count {
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let (report, capture) = await ContextCapture.probe(selecting: args[i + 1])
            try? report.write(toFile: args[o + 1], atomically: true, encoding: .utf8)
            // `--panel <png>`: also run the lookup in a real popup and save what it shows once it settles.
            if let p = args.firstIndex(of: "--panel"), p + 1 < args.count, let capture {
                let model = LookupModel()
                let panel = LookupPanel(model: model)
                model.lookup(capture.text, context: capture.context)
                // `--key-hint`: render the no-key reminder without touching the stored keys.
                if args.contains("--key-hint") { model.missingMWKey = true }
                panel.showNearMouse()
                for _ in 0..<60 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if case .loading = model.contextState { continue }
                    if model.mwState == .loading || model.translating { continue }
                    break
                }
                // `--pick N`: overrule the model with candidate N, as a click in the candidate list would.
                if let k = args.firstIndex(of: "--pick"), k + 1 < args.count, let n = Int(args[k + 1]),
                   model.senseCandidates.indices.contains(n - 1) {
                    model.choose(model.senseCandidates[n - 1])
                    for _ in 0..<60 where model.overrideState == .loading { try? await Task.sleep(nanoseconds: 500_000_000) }
                }
                try? await Task.sleep(nanoseconds: 800_000_000)
                func snapshot(_ path: String) {
                    guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                snapshot(args[p + 1])
                // `--speak`: press the sentence's speaker, as a click would; the panel is saved again while it
                // reads (…-speaking.png), and how long it read goes in the report.
                // Its Edge runs on a profile of its own in the temporary folder (`--edge-profile <dir>` names another
                // there, never anywhere else), apart from the installed Dict's; a path that can't be a folder (an
                // existing file) fails Edge, to hear the next voice.
                if args.contains("--speak"), let sentence = model.sentenceContext?.sentence ?? model.sentenceLookedUp {
                    let chosen = args.firstIndex(of: "--edge-profile").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                    guard let profile = EdgeSpeech.probeProfile(chosen) else {
                        try? (report + "\n--edge-profile must be in \(FileManager.default.temporaryDirectory.path)\n")
                            .write(toFile: args[o + 1], atomically: true, encoding: .utf8)
                        exit(2)
                    }
                    EdgeSpeech.shared.profile = profile
                    defer {
                        EdgeSpeech.shared.shutdown()
                        KokoroSpeech.shared.shutdown()
                    }
                    let start = Date()
                    SentenceSpeaker.shared.toggle(sentence)
                    while SentenceSpeaker.shared.loading { try? await Task.sleep(nanoseconds: 50_000_000) }
                    let voice = SentenceSpeaker.shared.source ?? "none"
                    let waited = Date().timeIntervalSince(start)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    snapshot(args[p + 1].replacingOccurrences(of: ".png", with: "-speaking.png"))
                    while SentenceSpeaker.shared.speaking != nil, Date().timeIntervalSince(start) < 30 {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    let line = String(format: "\nspoke: voice %@, first sound after %.1f s, %.1f s in all\n", voice, waited,
                                      Date().timeIntervalSince(start))
                    try? (report + line).write(toFile: args[o + 1], atomically: true, encoding: .utf8)
                }
            }
            exit(0)
        }
        app.run()
    }
    // `--source apple|ecdict` before any probe: the word knowledge for that run (see `useSource`).
    // `open -n -g Dict.app --args --readpoint <x> <y> --out <file> [--lines] [--show-text]`: reads the word at that
    // screen point (Accessibility coordinates, origin top left) as a hover would, under the same rules (a password
    // field or secure input is not read), and writes how. Text only with --show-text.
    if let i = args.firstIndex(of: "--readpoint"), i + 2 < args.count, let x = Double(args[i + 1]), let y = Double(args[i + 2]),
       let o = args.firstIndex(of: "--out"), o + 1 < args.count {
        app.setActivationPolicy(.prohibited)
        let report = ProbeReport(path: args[o + 1])
        // Written before anything else runs: a report that stops here says the run never started.
        report.append("launched")
        // On a global queue: a main queue that is never serviced (seen once, cause unknown) must not keep this alive.
        // (More with --source: the first Apple run builds its index before the read starts.)
        let budget: Double = args.contains("--source") ? 90 : 8
        DispatchQueue.global().asyncAfter(deadline: .now() + budget) {
            report.append("timed out after \(Int(budget)) s")
            exit(3)
        }
        Task { @MainActor in
            await useSource(args.firstIndex(of: "--source").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil })
            // As the other probes do: let the app finish launching (and Accessibility settle) first.
            try? await Task.sleep(nanoseconds: 500_000_000)
            let point = CGPoint(x: x, y: y)
            report.append("point: \(x), \(y)")
            report.append("window: \(ScreenText.window(at: point).map { "\($0.id) pid \($0.pid) \($0.bounds)" } ?? "none or Dict's own")")
            report.append("screen recording: \(ScreenText.isPermitted ? "granted" : "not granted")")
            let started = Date()
            ScreenText.trace = { stage in report.append(String(format: "  %@ at %.0f ms", stage, Date().timeIntervalSince(started) * 1000)) }
            let lines = await HoverReader.diagnose(
                at: point,
                accessibility: {
                    let provider = Reference.current
                    return await Task.detached { Reference.pin(provider) { HoverReader.viaAccessibility(at: point) } }.value
                },
                secureInput: { IsSecureEventInputEnabled() },
                screenPermitted: { ScreenText.isPermitted },
                screen: { point in
                    var out: [String] = []
                    var lastLines: [RecognisedLine] = []
                    var lastHit: (line: Int, range: NSRange)?
                    do {
                        // As a hover reads: the band grows while the sentence runs past it.
                        let grown = try await ScreenText.readGrowing(around: point) { lines, band in
                            lastLines = lines
                            lastHit = ScreenText.word(at: point, in: lines)
                            return lastHit.flatMap { ScreenText.read($0, in: lines, band: band) }
                        }
                        out.append(String(format: "ocr: %.0f ms in all", Date().timeIntervalSince(started) * 1000))
                        out += grown.log.map { "  " + $0 }
                        // `--lines`: every recognised line's frame, for tuning how lines join into columns.
                        if args.contains("--lines") {
                            for line in lastLines.sorted(by: { $0.frame.minY < $1.frame.minY }) {
                                out.append(String(format: "  line x %.0f–%.0f y %.1f–%.1f h %.1f: %@", line.frame.minX, line.frame.maxX,
                                                  line.frame.minY, line.frame.maxY, line.frame.height, ContextCapture.shown(line.text)))
                            }
                            if let lastHit { out.append("block: \(ScreenText.block(containing: lastHit.line, in: lastLines).order.count) lines") }
                        }
                        let read = grown.result
                        out.append("ocr word: \(read.map { ContextCapture.shown($0.word) } ?? "none at the point")")
                        out.append("ocr sentence: \(read?.context.map { ContextCapture.shown($0.sentence) + ($0.complete ? "" : " (may be cut)") } ?? "none")")
                        out.append("ocr sentence frame: \(read?.context?.frame.map { "\($0)" } ?? "none")")
                    } catch {
                        out.append("ocr: \(error)")
                    }
                    return out
                })
            lines.forEach(report.append)
            exit(0)
        }
        app.run()
    }
    // `open -g Dict.app --args --axtree <bundle id> --out <file>`: dumps that app's window tree (test documents only).
    if let i = args.firstIndex(of: "--axtree"), i + 1 < args.count, let o = args.firstIndex(of: "--out"), o + 1 < args.count {
        app.setActivationPolicy(.prohibited)
        Task.detached {
            let dump = ContextCapture.treeDump(bundleID: args[i + 1])
            try? dump.write(toFile: args[o + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    // `open -g Dict.app --args --clickprobe <word> --out <file>`: double-clicks <word> in the front window and captures.
    if let i = args.firstIndex(of: "--clickprobe"), i + 1 < args.count, let o = args.firstIndex(of: "--out"), o + 1 < args.count {
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            ContextCapture.geometryOnly = args.contains("--geometry")
            let scroll = args.firstIndex(of: "--scroll").flatMap { $0 + 1 < args.count ? Int32(args[$0 + 1]) : nil } ?? 0
            let report = await ContextCapture.clickProbe(selecting: args[i + 1], scroll: scroll)
            try? report.write(toFile: args[o + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
    }
    #endif
    if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count {
        app.setActivationPolicy(.prohibited)
        var options: [String: String] = [:]
        for name in ["dump", "model", "engine", "ecdict", "mw", "defs", "sentence", "timing", "source", "decision"] {
            if let j = args.firstIndex(of: "--\(name)"), j + 1 < args.count { options[name] = args[j + 1] }
        }
        selfTest(args[i + 1], options: options)
        app.run()
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
