import Foundation

/// Why a sentence couldn't be read, when the reader can act on it. An app that simply exposes no text is not one.
/// The Mac's capture makes these (from Accessibility errors, in Capture.swift); the iPhone app never does.
enum CaptureFailure: Equatable {
    case permission, unresponsive
    /// The text is only pixels (Kindle) and reading them needs Screen Recording.
    case screenRecording

    var message: String {
        switch self {
        case .permission: return "没有读到句子：Xdict 的「辅助功能」权限未开启"
        case .unresponsive: return "没有读到句子：当前应用没有响应，只查了选中的词"
        case .screenRecording: return "没有读到句子：Kindle 这类把文字画成图片的 App，要开启 Xdict 的「屏幕录制」权限才能读出整句"
        }
    }
}

/// A lookup's current, valid history payload, without opening or modifying a history store.
struct LookupHistoryRecord {
    let query: String
    let sentence: SentenceContext?
    let snapshot: LookupSnapshot
}

@MainActor
final class LookupModel: ObservableObject {
    enum MWState: Equatable {
        case idle, loading, found, notFound([String]), failed(String), skipped
    }

    @Published var query = ""
    @Published var headword = ""
    /// The word looked up when MW lists it only under `headword` ("regularization" under "regularize").
    @Published var derivedWord: String?
    @Published var prons: [Pronunciation] = []
    @Published var definitionSources: [DefinitionSource] = []
    @Published var reference: ECDictEntry?
    @Published var mwState: MWState = .idle
    @Published var translation = ""
    @Published var translating = false
    @Published var translationError: String?
    /// What the explanation is based on, shown in its header.
    enum Grounding {
        case pending, dictionary(String), modelOnly, translation

        var title: String {
            switch self {
            case .pending: return "释义"
            case let .dictionary(sources): return "释义 · 依据 \(sources)"
            case .modelOnly: return "释义 · 模型生成（无词典依据）"
            case .translation: return "翻译"
            }
        }

        var help: String {
            switch self {
            case .pending: return "正在查询词典"
            case .dictionary: return "只翻译了词典里有的意思"
            case .modelOnly: return "词典没有这个词条，意思由模型自己给出，请谨慎参考"
            case .translation: return "整句翻译"
            }
        }
    }
    @Published var grounding = Grounding.translation

    /// Chinese translations of the MW definitions, keyed by the English text; filled on demand.
    @Published var definitionTranslations: [String: String] = [:]
    @Published var translatingDefinitions = false
    @Published var definitionTranslationError: String?
    /// 中文参考: closed for every new lookup; opening it translates the definitions (a model request).
    @Published var showDefinitionTranslations = false {
        didSet { if showDefinitionTranslations { translateDefinitions() } }
    }
    /// 同义词与反义词对比: closed for every new lookup; opening it generates a visual contrast on demand.
    @Published var showWordContrast = false {
        didSet { if showWordContrast { loadContrastIfReady() } else { cancelContrast() } }
    }
    enum ContrastState: Equatable {
        case idle, waiting, loading, result(WordContrast), unavailable(String), failed(String)
    }
    @Published var contrastState = ContrastState.idle
    @Published var contrastEngine = ""
    /// 英文释义: closed for every new lookup.
    @Published var showEnglishDefinitions = false
    private var definitionTask: Task<Void, Never>?
    private var contrastTask: Task<Void, Never>?
    private var contrastGeneration = 0
    private var contrastCache: [String: WordContrast] = [:]
    private var translationCache: [String: [String: String]] = [:]
    private static let sessionCacheLimit = 200

    /// The model writing the explanation, and why it isn't the preferred one (e.g. Claude was unavailable).
    @Published var engine = ""
    @Published var engineNote: String?
    @Published var needsAccessibility = false
    /// MW is an optional capability; local lookup and synthesized speech work without a key.
    @Published var missingMWKey = false

    nonisolated static func needsKeyReminder(kind: Prompts.TextKind, hasKey: Bool) -> Bool {
        kind != .sentence && !hasKey
    }

    /// The sentence the word was selected in, when the capture could read it.
    @Published var sentenceContext: SentenceContext?
    enum ContextState: Equatable { case none, loading, result(ContextResult), failed(String) }
    @Published var contextState = ContextState.none
    @Published var contextPreview = StructuredPreview.Fields()
    @Published var contextEngine = ""
    /// Why the sense was chosen by a fallback engine, shown on the card.
    @Published var contextNote: String?
    /// The senses the model chose among, offered for the reader to overrule it.
    @Published var senseCandidates: [Sense] = []
    /// The Chinese meaning of a sense the reader picked is being written; set to a message if that failed.
    @Published var overrideState: OverrideState = .idle
    enum OverrideState: Equatable { case idle, loading, failed(String) }
    /// Why the sentence couldn't be read (permission off, app not responding), shown instead of silence.
    @Published var captureNote: String?
    /// The sentence was only on screen as pixels and Screen Recording is off.
    @Published var needsScreenRecording = false

    /// With a sentence, the general entry (all common senses) is secondary: collapsed for every new lookup,
    /// and generated only when the reader opens it.
    @Published var showFullEntry = false {
        didSet { if showFullEntry { explainNow() } }
    }
    /// What `explainNow` needs to run the general explanation later for the current lookup.
    private var pendingExplanation: (text: String, kind: Prompts.TextKind, sources: [DefinitionSource], request: Int)?
    private var contextTask: Task<Void, Never>?
    private(set) var contextTiming: LookupTiming?
    private(set) var translationTiming: LookupTiming?
    private var explanationStarted = false
    private var overrideGeneration = 0

    /// The sense the model matched, for starring it in the English definitions.
    var chosenSense: Sense? {
        if case let .result(result) = contextState { return result.chosen }
        return nil
    }

    /// The triangle and automatic playback use the same recording, including after a reader's sense override: the
    /// sense's, else the reading the model heard the word in (read's past tense, which no sense settles).
    var contextPronunciation: Pronunciation? {
        guard !didSynthesizeWord, sentenceContext != nil, case let .result(result) = contextState else { return nil }
        // A form said one way (printed) is said by the synthesized voice, not as its base's recording.
        if synthesizedWord != nil && formReadingIsSettled { return nil }
        if result.status == .matched {
            if !result.byReader, let sense = result.chosen, !sense.isPhrase,
               let pos = result.selectedPartOfSpeech,
               !PartOfSpeech.matches(sense.partOfSpeech, pos) { return nil }
            let eligible = result.chosen?.isPhrase == true && result.selectedPartOfSpeech != nil
                ? prons.filter { PartOfSpeech.matches($0.partOfSpeech, result.selectedPartOfSpeech!) } : prons
            if let sensed = Pronunciation.inContext(eligible, sense: result.chosen, derivedFrom: result.derivedFrom,
                                                    selectedWord: sentenceContext?.selected,
                                                    selectedPartOfSpeech: result.selectedPartOfSpeech) { return sensed }
            // A local tag can be wrong (abreast tagged as a noun). A phrase's component still has a safe
            // recording when all its dictionary entries agree on a single reading.
            if result.chosen?.isPhrase == true, result.selectedPartOfSpeech == nil,
               let selected = sentenceContext?.selected,
               Pronunciation.beforeContext(prons, selectedWord: selected) != nil,
               let sensed = Pronunciation.inContext(prons, sense: result.chosen, derivedFrom: result.derivedFrom,
                                                    selectedWord: selected) { return sensed }
        }
        guard let heard = result.reading else { return nil }
        let same = prons.filter {
            $0.headword.localizedCaseInsensitiveCompare(heard.headword) == .orderedSame && $0.transcription == heard.transcription
                && $0.ipa == heard.ipa && $0.usageLabel == heard.usageLabel
                && PartOfSpeech.abbreviation($0.partOfSpeech) == PartOfSpeech.abbreviation(heard.partOfSpeech)
        }
        return same.first { $0.audioURL != nil } ?? same.first
    }

    /// The word looked up when Merriam-Webster has no recording of it itself, only of the word it is a form of
    /// (printed, kept, years), or doesn't have the word at all (battle-hardened): a synthesized voice says it.
    private var singleWord: String? {
        guard let word = SelectedTerm.lookupText(sentenceContext?.selected ?? lookedUp), !word.isEmpty,
              word.allSatisfy({ $0.isLetter || "'’-".contains($0) }) else { return nil }
        return word
    }

    var synthesizedWord: String? {
        guard mwState == .found || mwState == .skipped || isNotFound || dictionaryFailed, let word = singleWord else { return nil }
        if didSynthesizeWord { return word }
        let recorded = prons.contains { $0.audioURL != nil && $0.headword.localizedCaseInsensitiveCompare(word) == .orderedSame }
        return recorded ? nil : word
    }

    private var dictionaryFailed: Bool {
        if case .failed = mwState { return true }
        return false
    }
    @Published private var didSynthesizeWord = false

    /// The word the looked-up one is a form of is said one way only (print), so the form needs no sense to be said;
    /// contract's readings, by sense, do: the base's reading for this sentence is played instead.
    var formReadingIsSettled: Bool {
        guard let base = prons.first(where: { !PartOfSpeech.abbreviation($0.partOfSpeech).contains("name") })?.headword else { return true }
        guard Pronunciation.beforeContext(prons, selectedWord: base) != nil else { return false }
        // A sole recording isn't proof when the selected occurrence uses a missing POS entry.
        if let word = singleWord, base.localizedCaseInsensitiveCompare(word) == .orderedSame,
           let pos = playbackPOS {
            let eligible: [Pronunciation]
            if case let .result(result) = contextState, result.selectedPartOfSpeech != nil, !result.byReader {
                eligible = prons.filter { PartOfSpeech.matches($0.partOfSpeech, pos) }
            } else { eligible = prons }
            return Pronunciation.beforeContext(eligible, selectedWord: word, selectedPartOfSpeech: pos,
                                               baseReadings: baseReadings) != nil
        }
        return true
    }

    private var isNotFound: Bool {
        if case .notFound = mwState { return true }
        return false
    }

    /// The synthesized voice is how the word is said in this sentence: the triangle marks it.
    var synthesizedIsContextReading: Bool {
        sentenceContext != nil && synthesizedWord != nil && (didSynthesizeSettledReading || formReadingIsSettled)
    }

    private var didSynthesizeSettledReading = false
    private var playbackPOS: String? {
        if case let .result(result) = contextState {
            if result.status == .matched, let sense = result.chosen, !sense.isPhrase, result.derivedFrom == nil {
                return result.byReader ? sense.partOfSpeech : result.selectedPartOfSpeech ?? sense.partOfSpeech
            }
            return result.selectedPartOfSpeech
        }
        return selectedWordPartOfSpeech
    }

    private var didPlayWord = false
    private var playbackGeneration = 0
    /// How the words the selected one is a form of are said, to check a recording of the form against.
    private var baseReadings: [String] = []
    private var selectedWordPartOfSpeech: String?

    static let defaultModel = "qwen3.5:latest"

    var model: String {
        get { AppDefaults.store.string(forKey: "model") ?? Self.defaultModel }
        set { AppDefaults.store.set(newValue, forKey: "model") }
    }
    var autoPlay: Bool {
        get { services.autoPlay() }
        set { AppDefaults.store.set(newValue, forKey: "autoPlay") }
    }

    /// Where lookups are recorded; nil (tests, probes) records nothing.
    var history: HistoryStore? {
        didSet { if history != nil { onHistoryRecord = nil } }
    }
    /// The asynchronous extension path is exclusive with the synchronous full store.
    var onHistoryRecord: (@MainActor (_ requestID: Int, _ record: LookupHistoryRecord) -> Void)? {
        didSet { if onHistoryRecord != nil { history = nil } }
    }
    var historyRequestID: Int { requestID }
    /// The dictionary and the models; tests pass fakes.
    var services = LookupServices.live
    /// The history entry of the current lookup, made once it has something to show.
    @Published private(set) var historyID: UUID?
    /// The text of the current lookup; `query` follows the search field as the reader types.
    private(set) var lookedUp = ""
    /// The current lookup when it is a sentence, for reading it aloud.
    var sentenceLookedUp: String? { !lookedUp.isEmpty && Prompts.classify(lookedUp) == .sentence ? lookedUp : nil }

    private var task: Task<Void, Never>?
    /// Kept separate from explanation work: the offline audio deadline does not abandon MW.
    private var dictionaryTask: Task<Void, Never>?
    private var dictionaryDeadlineTask: Task<Void, Never>?
    /// Incremented per lookup; results from an older request are dropped.
    private var requestID = 0

    var mwPageURL: URL? {
        MerriamWebster.pageURL(for: headword.isEmpty ? query : headword)
    }

    /// Long selections are truncated before they reach the model.
    nonisolated static let maxInputLength = PhoneLookupPolicy.absoluteCharacterLimit

    /// - Parameter context: the sentence the selection was read in; nil for typed queries and clipboard captures.
    func lookup(_ raw: String, context: SentenceContext? = nil, captureFailure: CaptureFailure? = nil) {
        Reference.pin { performLookup(raw, context: context, captureFailure: captureFailure) }
    }

    private func performLookup(_ raw: String, context: SentenceContext?, captureFailure: CaptureFailure?) {
        // "Account." → "Account", "ﬁnd" → "find": what was selected, without the page's punctuation and glyph quirks.
        let text = String((SelectedTerm.lookupText(raw) ?? "").prefix(Self.maxInputLength))
        cancel()
        didPlayWord = false
        didSynthesizeWord = false
        didSynthesizeSettledReading = false
        query = text
        lookedUp = text
        historyID = nil
        sentenceContext = nil
        selectedWordPartOfSpeech = nil
        captureNote = context == nil ? captureFailure?.message : nil
        needsScreenRecording = context == nil && captureFailure == .screenRecording
        collapseSections()
        contextState = .none
        contextPreview = StructuredPreview.Fields()
        senseCandidates = []
        overrideState = .idle
        contextEngine = ""
        contextNote = nil
        pendingExplanation = nil
        explanationStarted = false
        headword = ""
        derivedWord = nil
        baseReadings = []
        prons = []
        definitionSources = []
        definitionTranslations = [:]
        definitionTranslationError = nil
        translatingDefinitions = false
        contrastState = .idle
        contrastEngine = ""
        reference = nil
        translation = ""
        translationError = nil
        engineNote = nil
        guard !text.isEmpty else { mwState = .idle; return }

        let kind = Prompts.classify(text)
        let timing = LookupTiming(kind == .sentence ? "translation" : context == nil ? "explanation" : "context")
        timing.mark("lookupStarted")
        if kind == .sentence || context == nil { translationTiming = timing } else { contextTiming = timing }
        let request = requestID
        translating = true
        grounding = kind == .sentence ? .translation : .pending
        missingMWKey = Self.needsKeyReminder(kind: kind, hasKey: services.hasDictionaryKey())
        if kind == .sentence {
            mwState = .skipped
            task = Task { [weak self] in
                await self?.explain(text, kind: kind, sources: [], request: request, timing: timing)
            }
            return
        }

        // Only a word or short phrase selected inside a longer sentence has a sense to pick.
        if let context = context?.narrowedToCleanSelection(), context.sentence.count > text.count + 3 { sentenceContext = context }
        if sentenceContext == nil, let timing = contextTiming {
            translationTiming = timing
            contextTiming = nil
        }
        if let context = sentenceContext {
            let tokens = PhraseFinder.tokens(context.sentence)
            selectedWordPartOfSpeech = PhraseFinder.index(of: context.target, in: tokens).flatMap { tokens[$0].partOfSpeech }
        }

        // Inflections ("allowing") have bare rows; tags, stars and wording come from the base form.
        let resolved = Reference.current.resolve(text)
        let lemma = kind == .word ? resolved.lemma : nil
        reference = resolved.entry
        recordHistory()
        mwState = .loading
        // The sense choice needs only the sentence: it runs alongside the headline lookup, sharing its MW requests.
        if let context = sentenceContext { selectSense(text, context: context, request: request) }
        dictionaryTask = Task { [weak self, services] in
            let outcome: Result<MWResult, Error>
            do {
                if kind == .word, try await services.isOffline() {
                    guard let self, request == self.requestID, !Task.isCancelled else { return }
                    self.dictionaryDeadlineTask = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: UInt64(max(0, services.wordLookupTimeout) * 1_000_000_000)) }
                        catch { return }
                        guard let self, request == self.requestID, self.mwState == .loading else { return }
                        self.receiveDictionary(.failure(MWError.timeout), text: text, kind: kind, lemma: lemma, request: request, timing: timing, timedOut: true)
                    }
                }
                try Task.checkCancellation()
                outcome = .success(try await services.dictionary(text))
            } catch { outcome = .failure(error) }
            guard let self, request == self.requestID, !Task.isCancelled else { return }
            self.dictionaryDeadlineTask?.cancel()
            self.receiveDictionary(outcome, text: text, kind: kind, lemma: lemma, request: request, timing: timing)
        }
    }

    /// The first result (or offline deadline) starts the explanation exactly once. A late success enriches
    /// the entry, never the grounding or text of an explanation that has already started.
    private func receiveDictionary(_ outcome: Result<MWResult, Error>, text: String, kind: Prompts.TextKind,
                                   lemma: String?, request: Int, timing: LookupTiming, timedOut: Bool = false) {
        if timedOut { timing.mark("dictionaryTimeout") }
        else if case .failure = outcome { timing.mark("dictionaryFailed") }
        else { timing.mark("dictionaryReady") }
        let initial = mwState == .loading
        if !initial {
            // The deadline is provisional, but a later failure/not-found must not replace it.
            guard case .success(.found) = outcome else { return }
        }
        var sources: [DefinitionSource] = []
        switch outcome {
        case let .success(.found(entry)) where kind == .phrase && !Prompts.headwordMatches(entry.headword, query: text, lemma: nil):
            mwState = .skipped
        case let .success(.found(entry)):
            headword = entry.headword
            derivedWord = entry.derivedWord
            baseReadings = entry.baseReadings
            prons = entry.prons
            mwState = .found
            if Prompts.entryDescribes(entry, query: text, lemma: lemma), !entry.definitions.isEmpty {
                sources.append(DefinitionSource(name: entry.definitionSource ?? "Merriam-Webster", groups: entry.definitions,
                                                derivedFrom: entry.derivedWord == nil ? nil : entry.headword))
            }
        case let .success(.notFound(suggestions)):
            mwState = kind == .phrase ? .skipped : .notFound(suggestions)
        case let .failure(error):
            if let error = error as? MWError, case .noKey = error {
                mwState = .skipped
            } else {
                mwState = .failed(MWError.readable(error))
            }
        }
        definitionSources = sources
        // A collapsed explanation has not consumed its sources yet; keep those up to date too.
        let canUpdatePending = pendingExplanation != nil && !explanationStarted
        if initial || canUpdatePending {
            grounding = sources.isEmpty ? .modelOnly : .dictionary(sources.map(\.name).joined(separator: "、"))
        }
        recordHistory()
        autoPlayIfReady()
        loadContrastIfReady()
        if initial {
            if sentenceContext != nil {
                pendingExplanation = (text, kind, sources, request)
                translating = false
            } else if let timing = translationTiming {
                task = Task { [weak self] in
                    await self?.explain(text, kind: kind, sources: sources, request: request, timing: timing)
                }
            }
        } else if canUpdatePending {
            pendingExplanation = (text, kind, sources, request)
        }
    }

    /// Picks the sense the selected word carries in its sentence, from the dictionary candidates.
    private func selectSense(_ word: String, context: SentenceContext, request: Int) {
        contextState = .loading
        contextPreview = StructuredPreview.Fields()
        let timing = contextTiming
        contextTask = Task { [weak self, model, services] in
            guard let self else { timing?.finish("cancelled"); return }
            do {
                if let error = services.explanationUnavailable() { throw error }
                let choice = try await ContextSenses.choose(word, in: context, model: model, engines: services.engines(),
                                                            transports: services.transports, gather: services.gather,
                                                            readings: services.readings, timing: timing,
                                                            onEngine: { name in if request == self.requestID { self.contextEngine = name } },
                                                            onNote: { note in if request == self.requestID { self.contextNote = note } },
                                                            onPartial: { text in
                                                                guard request == self.requestID, self.contextState == .loading else { return }
                                                                self.contextPreview = StructuredPreview.fields(in: text)
                                                                if !self.contextPreview.meaning.isEmpty { timing?.mark("firstMeaning") }
                                                            })
                guard request == self.requestID else { return }
                self.contextState = .result(choice.result)
                if !choice.result.meaningZh.isEmpty { timing?.mark("firstMeaning") }
                self.contextPreview = StructuredPreview.Fields()
                self.senseCandidates = choice.candidates
                timing?.finish("applied")
                self.recordHistory()
                self.autoPlayIfReady()
                self.loadContrastIfReady()
            } catch {
                timing?.finish(error is CancellationError || Task.isCancelled ? "cancelled" : "failed")
                guard request == self.requestID else { return }
                self.contextState = .failed(error.localizedDescription)
                self.contextPreview = StructuredPreview.Fields()
                self.autoPlayIfReady()
                self.loadContrastIfReady()
            }
        }
    }

    /// The reader overrules the model: `sense` is the one, and only its Chinese meaning is asked for. The pick
    /// replaces the answer at once; a pick made later, or a new lookup, wins over this one's late reply.
    func choose(_ sense: Sense) {
        guard case let .result(current) = contextState, let context = sentenceContext, current.chosen != sense else { return }
        // Picking A, then B, then A again: only the last pick's reply may land, even if it is the same sense.
        overrideGeneration += 1
        let generation = overrideGeneration
        contextState = .result(current.overridden(with: sense))
        overrideState = .loading
        // A manual choice can replace an earlier synthesized guess with its now-settled recording.
        var replacingGuess = false
        if didSynthesizeWord {
            didSynthesizeWord = false
            if contextPronunciation?.audioURL != nil {
                didPlayWord = false
                replacingGuess = true
            } else { didSynthesizeWord = true }
        }
        autoPlayIfReady(replacingActiveAudio: replacingGuess)
        cancelContrast()
        contrastState = .idle
        if showWordContrast { loadContrastIfReady() }
        contextTask?.cancel()
        let request = requestID
        let prompt = SenseSelection.overrideRequest(context: context, sense: sense, derivedFrom: current.derivedFrom)
        contextTask = Task { [weak self, model, services] in
            guard let self else { return }
            @MainActor func stillCurrent() -> Bool {
                guard request == self.requestID, generation == self.overrideGeneration,
                      case let .result(shown) = self.contextState else { return false }
                return shown.chosen == sense
            }
            do {
                if let error = services.explanationUnavailable() { throw error }
                // A meaning without Chinese from Claude is asked of the local model, like a failure.
                let meaning = try await Explainer.structured(system: prompt.system, user: prompt.user, schema: prompt.schema,
                                                             localModel: model, engines: services.engines(),
                                                             transports: services.transports, onEngine: { _ in }, onNote: { _ in },
                                                             validate: SenseSelection.overrideMeaning(from:))
                guard stillCurrent(), case let .result(shown) = self.contextState else { return }
                var updated = ContextResult(status: shown.status, chosen: shown.chosen, meaningZh: meaning, sentenceZh: shown.sentenceZh)
                updated.derivedFrom = shown.derivedFrom
                updated.byReader = true
                updated.reading = shown.reading
                updated.selectedPartOfSpeech = shown.selectedPartOfSpeech
                self.contextState = .result(updated)
                self.overrideState = .idle
                self.recordHistory()
            } catch {
                guard stillCurrent(), !(error is CancellationError) else { return }
                self.overrideState = .failed(error.localizedDescription)
            }
        }
    }

    /// 常用释义, 英文释义, 中文参考 and 同义词与反义词对比 start closed on every lookup, not as the last one left them.
    func collapseSections() {
        showFullEntry = false
        showEnglishDefinitions = false
        showDefinitionTranslations = false
        showWordContrast = false
    }

    /// Local glosses remain visible while remote capabilities load or fail; these are not a contextual sense.
    var localGlosses: [String] {
        reference?.translations.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? []
    }

    var showsLocalReference: Bool {
        guard !localGlosses.isEmpty else { return false }
        if sentenceContext != nil, case let .result(result) = contextState, !result.meaningZh.isEmpty { return false }
        return translating || translation.isEmpty || translationError != nil
    }

    var canShowWordContrast: Bool {
        services.wordContrastEnabled() && WordContrast.isEligible(lookedUp)
    }

    func retryContrast() {
        cancelContrast()
        contrastState = .idle
        loadContrastIfReady()
    }

    func cancelContrast() {
        contrastGeneration += 1
        contrastTask?.cancel()
        contrastTask = nil
        // Reset in-flight states so re-expanding can start a fresh request; keep completed `.result`.
        if contrastState == .loading || contrastState == .waiting {
            contrastState = .idle
            contrastEngine = ""
        }
    }

    /// Starts generating the synonym/antonym contrast once the section is expanded and dictionary/context have settled.
    func loadContrastIfReady() {
        guard showWordContrast, canShowWordContrast else { return }
        let word = lookedUp
        // Wait for MW and (when in a sentence) context sense selection to settle so we ground on the chosen sense
        // and don't contend with the sense selection request.
        if mwState == .loading || (sentenceContext != nil && contextState == .loading) {
            if contrastState == .idle || isUnavailableContrast { contrastState = .waiting }
            return
        }
        guard contrastState == .idle || contrastState == .waiting || isUnavailableContrast else { return }
        let sense = chosenSense
        let contextMeaning: String? = if sense == nil, case let .result(r) = contextState, !r.meaningZh.isEmpty { r.meaningZh } else { nil }
        let definitions = definitionSources
        let cacheKey = WordContrast.userPrompt(word: word, sense: sense, contextMeaning: contextMeaning, definitions: definitions)
        if let cached = contrastCache[cacheKey] {
            contrastState = Self.contrastState(for: cached)
            return
        }
        contrastGeneration += 1
        let generation = contrastGeneration
        let request = requestID
        contrastState = .loading
        contrastEngine = ""
        let localModel = model
        let services = self.services
        contrastTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let error = services.explanationUnavailable() { throw error }
                let contrast = try await WordContrast.generate(
                    word: word,
                    sense: sense,
                    contextMeaning: contextMeaning,
                    definitions: definitions,
                    localModel: localModel,
                    engines: services.engines(),
                    transports: services.transports,
                    allowLocal: services.allowLocalContrast(),
                    onEngine: { name in
                        guard request == self.requestID, generation == self.contrastGeneration else { return }
                        self.contrastEngine = name
                    }
                )
                guard !Task.isCancelled, request == self.requestID, generation == self.contrastGeneration,
                      self.showWordContrast, services.wordContrastEnabled() else { return }
                if self.contrastCache.count >= Self.sessionCacheLimit { self.contrastCache.removeAll() }
                self.contrastCache[cacheKey] = contrast
                self.contrastState = Self.contrastState(for: contrast)
            } catch is CancellationError {
                return
            } catch let error as WordContrast.AvailabilityError {
                guard request == self.requestID, generation == self.contrastGeneration else { return }
                self.contrastState = .unavailable(error.localizedDescription)
            } catch {
                guard request == self.requestID, generation == self.contrastGeneration else { return }
                self.contrastState = .failed(error.localizedDescription)
            }
        }
    }

    static func contrastState(for contrast: WordContrast) -> ContrastState {
        contrast.isEmpty ? .unavailable("这个词暂无合适的同义词或反义词对比。") : .result(contrast)
    }

    private var isUnavailableContrast: Bool {
        if case .unavailable = contrastState { return true }
        return false
    }

    /// Runs the general explanation for the current lookup on demand (the sentence view keeps it collapsed).
    func explainNow() {
        guard let pending = pendingExplanation, pending.request == requestID,
              (translation.isEmpty || translationError != nil), !translating else { return }
        translating = true
        explanationStarted = true
        // Opened again after a failure (including mid-stream): the retry starts clean without the old partial text or error.
        translation = ""
        translationError = nil
        let timing = LookupTiming("explanation")
        translationTiming = timing
        task = Task { [weak self] in
            await self?.explain(pending.text, kind: pending.kind, sources: pending.sources, request: pending.request, timing: timing)
        }
    }

    /// Streams the explanation; the dictionary lookups finish first so their definitions can ground it.
    private func explain(_ text: String, kind: Prompts.TextKind, sources: [DefinitionSource], request: Int, timing: LookupTiming) async {
        guard request == requestID, !Task.isCancelled else { timing.finish("cancelled"); return }
        timing.mark("translationStarted")
        let prompt = Prompts.make(for: text, kind: kind, sources: sources, reference: reference)
        do {
            if let error = services.explanationUnavailable() { throw error }
            try await LookupTiming.$current.withValue(timing) {
                try await Explainer.run(
                system: prompt.system, user: prompt.user, localModel: model, engines: services.engines(),
                transports: services.transports, onEngine: { name in if request == requestID { engine = name } },
                onNote: { note in if request == requestID { engineNote = note; translation = "" } },
                onChunk: { chunk in
                    if request == requestID, !chunk.isEmpty {
                        timing.mark("firstOutput")
                        translation += chunk
                    }
                })
            }
        } catch {
            timing.finish(error is CancellationError || Task.isCancelled ? "cancelled" : "failed")
            guard request == requestID else { return }
            translationError = error.localizedDescription
        }
        // An older lookup finishing late must not clear the newer one's loading state.
        guard request == requestID else { return }
        translating = false
        if translationError == nil { timing.finish("applied") }
        recordHistory()
    }

    /// Translates every MW definition into Chinese with the explanation engine, alongside the explanation.
    /// Results are cached per list of definitions, so reopening a word doesn't spend another request. Not per
    /// headword: another form or dictionary can define the same headword otherwise.
    func translateDefinitions() {
        let sources = definitionSources
        // A run that failed or left lines out is tried again when 中文参考 is reopened.
        guard !sources.isEmpty, definitionTranslations.isEmpty || definitionTranslationError != nil, !translatingDefinitions else { return }
        let prompt = Prompts.definitionTranslation(sources)
        let cacheKey = prompt.user
        if let cached = translationCache[cacheKey] {
            definitionTranslations = cached
            recordHistory()
            return
        }
        let request = requestID
        translatingDefinitions = true
        definitionTranslationError = nil
        definitionTask = Task { [weak self, model, services] in
            var text = ""
            var failure: Error?
            do {
                if let error = services.explanationUnavailable() { throw error }
                try await Explainer.run(
                    system: prompt.system, user: prompt.user, localModel: model, engines: services.engines(),
                    transports: services.transports, onEngine: { _ in }, onNote: { _ in text = "" },
                    onChunk: { chunk in
                        text += chunk
                        guard chunk.contains("\n"), let self, request == self.requestID else { return }
                        // Show each line as soon as it is complete without reparsing on every intra-line token.
                        let updated = Self.map(Prompts.parseNumberedTranslations(text), onto: prompt.numbered)
                        if updated != self.definitionTranslations { self.definitionTranslations = updated }
                    })
            } catch {
                failure = error
            }
            guard let self, request == self.requestID else { return }
            let translations = Self.map(Prompts.parseNumberedTranslations(text), onto: prompt.numbered)
            self.definitionTranslations = translations
            self.translatingDefinitions = false
            if let failure {
                self.definitionTranslationError = failure.localizedDescription
            } else if translations.count == prompt.numbered.count {
                if self.translationCache.count >= Self.sessionCacheLimit { self.translationCache.removeAll() }
                self.translationCache[cacheKey] = translations
                self.recordHistory()
            } else {
                self.definitionTranslationError = "有 \(prompt.numbered.count - translations.count) 条释义没有译出，收起再打开「中文参考」可重试"
            }
        }
    }

    /// Records what is on screen now, for a caller that has to stop waiting (the Shortcuts card returns once): an
    /// explanation still being written is kept as far as it got, marked as cut short.
    func saveWhatIsShown() {
        recordHistory(includingPartialExplanation: true)
    }

    /// Builds what could be saved without creating a row, incrementing its count, or changing this model.
    /// Whole-sentence translations and lookups with no valid result retain their existing exclusion rules.
    func historyRecord(includingPartialExplanation: Bool = false) -> LookupHistoryRecord? {
        guard !lookedUp.isEmpty, Prompts.classify(lookedUp) != .sentence else { return nil }
        var snapshot = historySnapshot()
        if includingPartialExplanation, translating, !translation.isEmpty, translationError == nil {
            snapshot.explanation = translation + "\n\n（未完：生成被中断）"
            snapshot.explanationTitle = grounding.title
            snapshot.engine = engine
        }
        guard !snapshot.prons.isEmpty || !snapshot.definitions.isEmpty || !snapshot.explanation.isEmpty
                || snapshot.context?.isAnswered == true else { return nil }
        return LookupHistoryRecord(query: lookedUp, sentence: sentenceContext, snapshot: snapshot)
    }

    /// Records each arriving part at the Mac's existing incremental save points.
    private func recordHistory(includingPartialExplanation: Bool = false) {
        guard history != nil || onHistoryRecord != nil,
              let record = historyRecord(includingPartialExplanation: includingPartialExplanation) else { return }
        if let history {
            if historyID == nil { historyID = history.begin(query: record.query, sentence: record.sentence) }
            if let historyID { history.update(historyID, with: record.snapshot) }
        } else {
            onHistoryRecord?(requestID, record)
        }
    }

    func historySnapshot() -> LookupSnapshot {
        var s = LookupSnapshot()
        s.headword = headword
        s.derivedWord = derivedWord
        s.prons = prons.map { HistoryEntry.Pron(partOfSpeech: $0.partOfSpeech, transcription: $0.transcription, ipa: $0.ipa, audioURL: $0.audioURL, headword: $0.headword) }
        s.definitions = definitionSources
        s.definitionTranslations = definitionTranslations
        // Keep persistence semantics independent of the UI's streaming/context fallback visibility.
        if !localGlosses.isEmpty && (translation.isEmpty || translationError != nil) {
            s.explanation = localGlosses.joined(separator: "\n")
            s.explanationTitle = "本地词典"
        } else if !translating, translationError == nil {
            s.explanation = translation
            s.explanationTitle = grounding.title
            s.engine = engine
        }
        if let context = sentenceContext {
            var c = HistoryEntry.Context(sentence: context.sentence, location: context.target.location, length: context.target.length,
                                         complete: context.complete)
            // A reader's pick whose Chinese meaning is still being written isn't an answer yet.
            if case let .result(result) = contextState, !result.meaningZh.isEmpty {
                c.meaningZh = result.meaningZh
                c.sentenceZh = result.sentenceZh
                c.byReader = result.byReader
                c.sense = result.chosen.map {
                    HistoryEntry.SenseRecord(headword: $0.headword, partOfSpeech: $0.partOfSpeech, text: $0.text, source: $0.source, isPhrase: $0.isPhrase)
                }
                if result.chosen == nil {
                    c.note = result.unmatchedBanner
                }
            }
            s.context = c
        }
        return s
    }

    private static func map(_ byIndex: [Int: String], onto definitions: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for (i, translation) in byIndex where i < definitions.count { result[definitions[i]] = translation }
        return result
    }

    /// Drops in-flight results and stops audio, e.g. when the panel closes or a new lookup starts.
    func cancel() {
        contextTiming?.finish("cancelled")
        translationTiming?.finish("cancelled")
        contextTiming = nil
        translationTiming = nil
        requestID += 1
        playbackGeneration += 1
        task?.cancel()
        dictionaryTask?.cancel()
        dictionaryDeadlineTask?.cancel()
        contextTask?.cancel()
        definitionTask?.cancel()
        cancelContrast()
        WordAudio.shared.stop()
        SentenceSpeaker.shared.stop()
        translating = false
    }

    func play(_ url: URL, word: String? = nil) {
        didSynthesizeWord = false
        didSynthesizeSettledReading = false
        playAutomatically(url, fallbackWord: word ?? singleWord)
    }

    /// The reader started audio manually (for example, the sentence speaker): don't let a late dictionary or sense
    /// reply auto-play a word over it, and cancel any pending startup-failure fallback from an earlier word.
    func userStartedAudio() {
        playbackGeneration += 1
        didPlayWord = true
    }

    /// Says the word in the synthesized voice; again stops it.
    func speakSynthesized(_ word: String) {
        playbackGeneration += 1
        didPlayWord = true
        if word.localizedCaseInsensitiveCompare(singleWord ?? "") == .orderedSame {
            didSynthesizeSettledReading = formReadingIsSettled
            didSynthesizeWord = true
        }
        services.speakWord(word)
    }

    private func playAutomatically(_ url: URL, fallbackWord: String? = nil) {
        playbackGeneration += 1
        let generation = playbackGeneration, request = requestID
        let word = fallbackWord ?? singleWord
        didPlayWord = true
        guard let play = services.playWordWithFailure else { services.playWord(url); return }
        play(url) { [weak self] in
            guard let self, self.requestID == request, self.playbackGeneration == generation,
                  let word else { return }
            self.speakSynthesized(word)
        }
    }

    private func autoPlayIfReady(replacingActiveAudio: Bool = false) {
        guard autoPlay, !didPlayWord, replacingActiveAudio || !services.isAudioActive(),
              mwState == .found || mwState == .skipped || isNotFound || dictionaryFailed else { return }
        if let word = synthesizedWord, dictionaryFailed || formReadingIsSettled { return speakSynthesized(word) }
        let pronunciation: Pronunciation?
        if let context = sentenceContext {
            let eligible: [Pronunciation]
            if case let .result(result) = contextState, let pos = result.selectedPartOfSpeech, !result.byReader {
                eligible = prons.filter { PartOfSpeech.matches($0.partOfSpeech, pos) }
            } else { eligible = prons }
            pronunciation = contextPronunciation ?? Pronunciation.beforeContext(eligible, selectedWord: context.selected,
                                                                                selectedPartOfSpeech: playbackPOS,
                                                                                derivedFrom: derivedWord == nil ? nil : headword,
                                                                                baseReadings: baseReadings)
        } else {
            pronunciation = prons.first(where: { $0.audioURL != nil })
        }
        if let url = pronunciation?.audioURL { return playAutomatically(url) }
        // A pending sense can still settle a heteronym or supply the correct part of speech.
        if sentenceContext != nil, contextState == .loading { return }
        if let word = singleWord { speakSynthesized(word) }
    }
}

enum PhoneLookupServiceError: LocalizedError {
    case networkNotAllowed, localModelNotAllowed, localUnavailableInExtension

    var errorDescription: String? {
        switch self {
        case .networkNotAllowed: return "本次查询仅使用本机服务；在线词典、发音和云端释义已关闭。"
        case .localModelNotAllowed: return "本次查询不使用本机模型。"
        case .localUnavailableInExtension: return "共享面板不运行本机模型，可在 Xdict App 中使用。这里仍可查看本地词典释义。"
        }
    }
}

/// Everything a lookup asks of the outside world. The app uses `live`; tests pass fakes.
struct LookupServices {
    var dictionary: (String) async throws -> MWResult
    var transports: ModelTransports
    var gather: ContextSenses.Gather
    /// The engines tried, in order: the app's are the ones switched on in Settings; fakes get the out-of-the-box
    /// order, so a test's answers don't depend on how this Mac is set (local only would skip them).
    var engines: () -> [Explainer.Engine] = { [.claudeCode, .local] }
    var autoPlay: () -> Bool = { AppDefaults.store.bool(forKey: "autoPlay") }
    var playWord: @MainActor (URL) -> Void = { WordAudio.shared.play($0) }
    /// A word without a recording of its own, said in the configured voice order.
    var speakWord: @MainActor (String) -> Void = { SentenceSpeaker.shared.speakWord($0) }
    /// The word's readings, for the model to say which one the sentence uses; none in tests unless given.
    var readings: @MainActor (String) async -> [Pronunciation] = { _ in [] }
    /// Whether the user or another path is already playing word or sentence audio.
    var isAudioActive: @MainActor () -> Bool = { false }
    var playWordWithFailure: (@MainActor (URL, @escaping @MainActor () -> Void) -> Void)? = nil
    /// A word lookup's network budget before the existing synthesized-audio fallback becomes available.
    var wordLookupTimeout: TimeInterval = 3
    var isOffline: () async throws -> Bool = { false }
    var wordContrastEnabled: () -> Bool = { WordContrast.isEnabled() }
    var allowLocalContrast: () -> Bool = { WordContrast.allowLocalModel }
    /// Local-only requests suppress the optional online dictionary's setup reminder.
    var hasDictionaryKey: @MainActor () -> Bool = { MerriamWebster.hasAPIKey }
    /// A request-specific explanation restriction, separate from dictionary availability.
    var explanationUnavailable: @MainActor () -> Error? = { nil }

    /// Request-scoped capability restrictions, shared with tests; never mutates global engine preferences.
    @MainActor
    func restricted(to options: PhoneLookupOptions, engines requestedEngines: [Explainer.Engine],
                    runtime: PhoneRuntime = .application) -> LookupServices {
        let options = PhoneLookupOptions(allowsNetwork: options.allowsNetwork, recordsHistory: options.recordsHistory,
                                         allowsLocalModel: options.allowsLocalModel && runtime != .actionExtension)
        var result = self
        // Do not invoke a live transport snapshot in local-only mode: it may prepare remote capabilities.
        var transport = options.allowsNetwork ? (transports.snapshot?() ?? transports) : transports
        transport.snapshot = nil
        if options.allowsNetwork {
            let enabled = requestedEngines.filter { options.allowsLocalModel || $0 != .local }
            result.engines = { enabled }
        } else {
            result.dictionary = { _ in .notFound(suggestions: []) }
            result.gather = { _, _ in ([], nil, [], nil, []) }
            result.readings = { _ in [] }
            result.engines = { options.allowsLocalModel ? [.local] : [] }
            result.autoPlay = { false }
            result.playWord = { _ in }
            result.playWordWithFailure = { _, _ in }
            result.speakWord = { _ in }
            result.isAudioActive = { false }
            result.isOffline = { false }
            result.wordContrastEnabled = { false }
            result.allowLocalContrast = { false }
            result.hasDictionaryKey = { true }
            transport.isAvailable = { $0 == .local && options.allowsLocalModel }
            transport.stream = { _, _, _ in Self.deniedStream(.networkNotAllowed) }
            transport.structured = { _, _, _, _ in throw PhoneLookupServiceError.networkNotAllowed }
            transport.structuredStream = { _, _, _, _ in Self.deniedStream(.networkNotAllowed) }
        }
        // A platform's alternate offline route must not re-enable a denied capability.
        if !options.allowsNetwork || !options.allowsLocalModel {
            transport.isOffline = { false }
            transport.offlineLocal = nil
        }
        if !options.allowsLocalModel {
            let available = transport.isAvailable
            transport.isAvailable = { $0 != .local && available($0) }
            let localError: PhoneLookupServiceError = runtime == .actionExtension ? .localUnavailableInExtension : .localModelNotAllowed
            transport.local = { _, _, _, _ in Self.deniedStream(localError) }
            // Reject alternate entry points too, even if a caller accidentally supplies .local as a remote engine.
            let stream = transport.stream
            let structured = transport.structured
            let structuredStream = transport.structuredStream
            transport.stream = { engine, system, user in
                engine == .local ? Self.deniedStream(localError) : stream(engine, system, user)
            }
            transport.structured = { engine, system, user, schema in
                guard engine != .local else { throw localError }
                return try await structured(engine, system, user, schema)
            }
            transport.structuredStream = { engine, system, user, schema in
                engine == .local ? Self.deniedStream(localError) : structuredStream(engine, system, user, schema)
            }
            result.allowLocalContrast = { false }
        }
        if runtime == .actionExtension, result.engines().isEmpty {
            result.explanationUnavailable = { PhoneLookupServiceError.localUnavailableInExtension }
        }
        result.transports = transport
        return result
    }

    private static func deniedStream(_ error: PhoneLookupServiceError) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    @MainActor static let live = LookupServices(dictionary: { try await MerriamWebster.lookup($0) }, transports: .live,
                                                gather: { await ContextSenses.candidates(for: $0, in: $1) },
                                                engines: { Explainer.engines },
                                                readings: { word in
                                                    // The website gives no tenses; loading it again would only delay the sense.
                                                    guard MerriamWebster.hasAPIKey,
                                                          case let .found(entry)? = try? await MerriamWebster.lookup(word) else { return [] }
                                                    return entry.prons
                                                },
                                                isAudioActive: { WordAudio.shared.isPlaying || SentenceSpeaker.shared.speaking != nil },
                                                playWordWithFailure: { WordAudio.shared.play($0, onStartupFailure: $1) },
                                                isOffline: {
                                                    return try await Connectivity.isOffline()
                                                })
}
