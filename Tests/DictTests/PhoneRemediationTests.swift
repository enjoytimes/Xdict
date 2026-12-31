import Foundation
import Security
import Testing
@testable import Dict

struct PhoneRemediationTests {
    @Test func missingKeyIsNotReportedAsLocked() throws {
        for data in [Data("{}".utf8), Data(#"{"mw.collegiate":""}"#.utf8),
                     Data(#"{"mw.learners":"synthetic"}"#.utf8)] {
            #expect(KeyStore.keychainReadResult(.mwCollegiate, status: errSecSuccess, data: data) == .missing)
        }
        let missing = KeyStore.keychainReadResult(.mwCollegiate, status: errSecItemNotFound, data: nil)
        #expect(missing == .missing && missing.userHint == nil)
        #expect(KeyStore.keychainReadResult(.mwCollegiate, status: errSecSuccess,
                                           data: Data(#"{"mw.collegiate":"synthetic"}"#.utf8)) == .value("synthetic"))
        #expect(KeyStore.KeyReadResult.value("synthetic").userHint == nil)
    }

    @Test func interactionNotAllowedProducesUnlockHint() {
        let result = KeyStore.keychainReadResult(.mwCollegiate, status: errSecInteractionNotAllowed, data: nil)
        #expect(result == .interactionNotAllowed)
        #expect(result.userHint == KeyStore.unlockHint)
        #expect(KeyStore.unlockHint.contains("若设备刚刚重启"))
        for status in [errSecNotAvailable, errSecAuthFailed, errSecMissingEntitlement, OSStatus(-1)] {
            let unavailable = KeyStore.keychainReadResult(.mwCollegiate, status: status, data: nil)
            #expect(unavailable == .unavailable)
            #expect(unavailable.userHint != KeyStore.unlockHint)
        }
    }

    @Test func invalidKeychainDataIsDistinctFromAnEmptyOrLockedItem() {
        for data: Data? in [nil, Data(), Data("broken".utf8), Data("[]".utf8),
                            Data(#"{"mw.collegiate":42}"#.utf8)] {
            let result = KeyStore.keychainReadResult(.mwCollegiate, status: errSecSuccess, data: data)
            #expect(result == .invalidData)
            #expect(result.userHint?.contains("损坏") == true)
        }
        // A failing status wins over incidental data; it must never be interpreted as a missing key.
        #expect(KeyStore.keychainReadResult(.mwCollegiate, status: errSecInteractionNotAllowed,
                                           data: Data("{}".utf8)) == .interactionNotAllowed)
    }

    @Test func macKeyReadAndCompatibilityGetPreserveFileSemantics() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("keys.json")
        #expect(KeyStore.read(.mwCollegiate, at: url) == .missing)
        #expect(KeyStore.get(.mwCollegiate, at: url) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(KeyStore.set("  synthetic  \n", for: .mwCollegiate, at: url))
        #expect(KeyStore.set("other", for: .mwLearners, at: url))
        #expect(KeyStore.read(.mwCollegiate, at: url) == .value("synthetic"))
        #expect(KeyStore.get(.mwCollegiate, at: url) == "synthetic")
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        #expect(KeyStore.set(" \n", for: .mwCollegiate, at: url))
        #expect(KeyStore.read(.mwCollegiate, at: url) == .missing)
        #expect(KeyStore.get(.mwLearners, at: url) == "other")
    }

    @Test func macReadDoesNotModifyCorruptOrUnreadableStorage() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("keys.json")
        let corrupt = Data("cut short".utf8)
        try corrupt.write(to: url)
        #expect(KeyStore.read(.mwCollegiate, at: url) == .invalidData)
        #expect(KeyStore.get(.mwCollegiate, at: url) == nil)
        #expect(try Data(contentsOf: url) == corrupt)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.url.path) == ["keys.json"])
        // Explicit Mac saves still move readable corruption aside rather than losing it.
        #expect(KeyStore.set("new", for: .mwCollegiate, at: url))
        let damaged = try #require(FileManager.default.contentsOfDirectory(at: temp.url,
            includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("keys.json.damaged-") })
        #expect(try Data(contentsOf: damaged) == corrupt)
        #expect(KeyStore.read(.mwCollegiate, at: url) == .value("new"))
        let directory = temp.url.appendingPathComponent("not-a-file")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(KeyStore.read(.mwCollegiate, at: directory) == .unavailable)
        #expect(!KeyStore.set("new", for: .mwCollegiate, at: directory))
    }

    @Test func mwConfigurationHasNoPersistentCacheCookiesOrCredentials() {
        let configuration = MWNetwork.configuration()
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(MWNetwork.session.configuration.urlCache == nil)
        #expect(MWNetwork.session.configuration.httpCookieStorage == nil)
    }

    private func mwSession() -> URLSession {
        let configuration = MWNetwork.configuration()
        configuration.protocolClasses = [PhoneRemediationURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    @Test func mwRequestKeepsExistingTimeoutEndpointAndQueryEncoding() async throws {
        let session = mwSession()
        defer { session.invalidateAndCancel() }
        let entries = try await MWAPI.fetch("Two/Words?#", reference: .learners,
                                            key: PhoneRemediationURLProtocol.key, session: session)
        #expect(entries.count == 1)
        let result = MWAPI.parse(entries, reference: .learners)
        guard case let .found(entry) = result else { Issue.record("Expected a parsed MW entry"); return }
        #expect(entry.headword == "synthetic" && entry.definitions.first?.definitions == ["synthetic definition"])
        let suggestions = try await MWAPI.fetch("suggestions", reference: .collegiate,
                                                key: PhoneRemediationURLProtocol.key, session: session)
        #expect(suggestions as? [String] == ["synthetic"])
    }

    @Test(arguments: [URLError.timedOut, .notConnectedToInternet, .cancelled])
    func mwNetworkErrorsNeverExposeRequestURLOrKey(_ code: URLError.Code) async {
        let session = mwSession()
        defer { session.invalidateAndCancel() }
        do {
            _ = try await MWAPI.fetch("error-\(code.rawValue)", reference: .collegiate,
                                      key: PhoneRemediationURLProtocol.key, session: session)
            Issue.record("Expected a sanitized error")
        } catch {
            let urlError = error as? URLError
            #expect(urlError?.code == code)
            #expect(urlError?.userInfo.isEmpty == true)
            for message in [error.localizedDescription, String(reflecting: error), MWError.readable(error)] {
                #expect(!message.contains(PhoneRemediationURLProtocol.key))
                #expect(!message.contains("dictionaryapi.com") && !message.contains("?key="))
            }
        }
    }

    @Test func mwHTTPAndInvalidKeyParsingBehaviorIsPreservedWithoutEchoingSecrets() async throws {
        let session = mwSession()
        defer { session.invalidateAndCancel() }
        do {
            _ = try await MWAPI.fetch("http", reference: .collegiate, key: PhoneRemediationURLProtocol.key, session: session)
            Issue.record("Expected HTTP failure")
        } catch let error as MWError {
            guard case .http(403) = error else { Issue.record("Unexpected HTTP error: \(error)"); return }
        }
        for query in ["invalid-key", "echo-url", "echo-key", "empty-response"] {
            do {
                _ = try await MWAPI.fetch(query, reference: .collegiate, key: PhoneRemediationURLProtocol.key, session: session)
                Issue.record("Expected plain-text API failure")
            } catch let error as MWError {
                guard case let .api(message) = error else { Issue.record("Expected API failure"); return }
                #expect(!message.contains(PhoneRemediationURLProtocol.key))
                #expect(!message.contains("dictionaryapi.com") && !message.contains("?key="))
                if query == "invalid-key" { #expect(message == "Invalid API key") }
                if query == "empty-response" { #expect(message == "无法解析返回内容") }
            }
        }
        // Direct decoding remains compatible; sanitizing occurs at the network boundary.
        #expect(throws: MWError.self) { try MWAPI.decode(Data("Invalid API key".utf8)) }
    }

    @Test func boundedSharedTextSupportsAllTextRepresentationsWithoutAlteringUTF8() {
        let text = "  café e\u{301} 👩🏽‍💻 中文\n"
        for item: Any in [text, NSAttributedString(string: text), Data(text.utf8)] {
            #expect(SelectedTerm.boundedSharedText(item, maxBytes: text.utf8.count,
                                                  maxCharacters: text.count) == .text(text))
            #expect(SelectedTerm.sharedText(item) == text)
        }
        for item: Any in [" \n", NSAttributedString(string: "\t"), Data()] {
            #expect(SelectedTerm.boundedSharedText(item, maxBytes: 100, maxCharacters: 100) == .empty)
        }
        #expect(SelectedTerm.boundedSharedText(nil, maxBytes: 100, maxCharacters: 100) == .unsupported)
        #expect(SelectedTerm.boundedSharedText(42, maxBytes: 100, maxCharacters: 100) == .unsupported)
        #expect(SelectedTerm.boundedSharedText(Data([0xff]), maxBytes: 100, maxCharacters: 100) == .unsupported)
    }

    @Test func boundedSharedTextRejectsBytesAndCharactersBeforeTruncation() {
        for item: Any in ["éé", NSAttributedString(string: "éé"), Data("éé".utf8)] {
            #expect(SelectedTerm.boundedSharedText(item, maxBytes: 3, maxCharacters: 4) == .tooLarge)
            #expect(SelectedTerm.boundedSharedText(item, maxBytes: 4, maxCharacters: 1) == .tooLarge)
        }
        let giantGrapheme = "a" + String(repeating: "\u{301}", count: 33_000)
        #expect(SelectedTerm.boundedSharedText(giantGrapheme, maxBytes: PhoneLookupPolicy.absoluteByteLimit,
                                              maxCharacters: 4000) == .tooLarge)
        #expect(SelectedTerm.boundedSharedText(Data(repeating: 0xff, count: 101), maxBytes: 100,
                                              maxCharacters: 100) == .tooLarge)
        #expect(SelectedTerm.boundedSharedText("", maxBytes: 0, maxCharacters: 0) == .empty)
        #expect(SelectedTerm.boundedSharedText("a", maxBytes: -1, maxCharacters: 1) == .tooLarge)
        #expect(SelectedTerm.boundedSharedText("a", maxBytes: Int.max, maxCharacters: 1) == .tooLarge)
        // The old API intentionally has no newly imposed limit.
        let legacy = String(repeating: "a", count: 4001)
        #expect(SelectedTerm.sharedText(legacy) == legacy)
        #expect(SelectedTerm.boundedSharedText(legacy, maxBytes: PhoneLookupPolicy.absoluteByteLimit,
                                              maxCharacters: PhoneLookupPolicy.absoluteCharacterLimit) == .tooLarge)
    }

    @Test func boundedSharedTextRejectsLargeFileAndPreservesValidUTF8() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("shared.txt")
        let text = "café 👩🏽‍💻 e\u{301} 中文"
        try Data(text.utf8).write(to: url)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: text.utf8.count,
                                              maxCharacters: text.count) == .text(text))
        #expect(SelectedTerm.sharedText(url) == text)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: text.utf8.count - 1,
                                              maxCharacters: text.count) == .tooLarge)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: 1024, maxCharacters: 1) == .tooLarge)
        try Data(repeating: 65, count: PhoneLookupPolicy.absoluteByteLimit + 1).write(to: url)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: PhoneLookupPolicy.absoluteByteLimit,
                                              maxCharacters: 4000) == .tooLarge)
        try Data([0xff]).write(to: url)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: 1024, maxCharacters: 100) == .unsupported)
        try Data().write(to: url)
        #expect(SelectedTerm.boundedSharedText(url, maxBytes: 0, maxCharacters: 0) == .empty)
    }

    @Test func sharedURLIsNotFetchedAndOnlyLocalRegularFilesAreRead() throws {
        let temp = TemporaryDirectory()
        let limits = (maxBytes: 100, maxCharacters: 100)
        for url in [URL(string: "https://example.invalid/never-fetch")!, temp.url,
                    temp.url.appendingPathComponent("missing"), URL(fileURLWithPath: "/dev/null"),
                    URL(string: "file://example.invalid/shared.txt")!] {
            #expect(SelectedTerm.boundedSharedText(url, maxBytes: limits.maxBytes,
                                                  maxCharacters: limits.maxCharacters) == .unsupported)
        }
        let fifo = temp.url.appendingPathComponent("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(SelectedTerm.boundedSharedText(fifo, maxBytes: 100, maxCharacters: 100) == .unsupported)
        let target = temp.url.appendingPathComponent("regular.txt")
        try Data("text".utf8).write(to: target)
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(SelectedTerm.boundedSharedText(link, maxBytes: 100, maxCharacters: 100) == .unsupported)
        #expect(SelectedTerm.sharedText(URL(string: "https://example.invalid/never-fetch")!) == nil)
    }

    @Test func phonePolicyUntrustedSettingsFailClosedForEveryInputSource() throws {
        let name = "PhoneRemediationTests.\(UUID())"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set(true, forKey: PhoneLookupPolicy.allowNetworkKey)
        store.set(true, forKey: PhoneLookupPolicy.recordHistoryKey)
        for source in [PhoneLookupSource.explicitText, .clipboard, .screenshotClipboard, .shareExtension] {
            #expect(PhoneLookupOptions.defaults(for: source, store: store, trustedSettings: false) == .localOnly)
        }
    }

    @Test func phonePolicyPreservesShareLimitsAndExplicitWhitespacePrivacy() {
        var reads = 0
        #expect(PhoneLookupPolicy.resolveInput(" \n", clipboard: { reads += 1; return "secret" }) == .empty)
        #expect(reads == 0)
        for count in [3999, 4000, 4001] {
            let text = String(repeating: "a", count: count)
            let bounded = SelectedTerm.boundedSharedText(Data(text.utf8), maxBytes: PhoneLookupPolicy.absoluteByteLimit,
                                                        maxCharacters: PhoneLookupPolicy.absoluteCharacterLimit)
            #expect(bounded == (count <= 4000 ? .text(text) : .tooLarge))
            #expect(PhoneLookupPolicy.assess(text, source: .shareExtension) ==
                    (count <= 4000 ? .allowed(text) : .rejected))
        }
        #expect(PhoneLookupPolicy.assess("Bearer synthetic", source: .clipboard) ==
                .confirmationRequired("Bearer synthetic", .credentialLike))
        #expect(PhoneLookupPolicy.assess("Bearer synthetic", source: .explicitText) == .allowed("Bearer synthetic"))
    }
}

/// Per-session interception, no shared handler or global URLProtocol registration; never contacts MW.
private final class PhoneRemediationURLProtocol: URLProtocol {
    static let key = "synthetic-key&value=+"
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        #expect(url.scheme == "https" && url.host == "www.dictionaryapi.com")
        #expect(request.timeoutInterval == 10)
        #expect(components.queryItems == [URLQueryItem(name: "key", value: Self.key)])
        #expect(url.path.hasPrefix("/api/v3/references/"))
        if let marker = url.lastPathComponent.range(of: "error-") {
            let code = Int(url.lastPathComponent[marker.upperBound...])!
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code, userInfo: [
                NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString,
                NSLocalizedDescriptionKey: "Failed request \(url.absoluteString)",
                NSUnderlyingErrorKey: NSError(domain: "synthetic", code: 1, userInfo: [NSLocalizedDescriptionKey: Self.key])]))
            return
        }
        let body: String
        switch url.lastPathComponent {
        case "http", "invalid-key": body = "Invalid API key"
        case "echo-url": body = "Invalid API key for \(url.absoluteString)"
        case "echo-key": body = "Invalid API key: \(Self.key)"
        case "empty-response": body = " \n "
        case "suggestions": body = #"["synthetic"]"#
        default:
            body = #"[{"meta":{"id":"synthetic"},"hwi":{"hw":"synthetic"},"fl":"noun","shortdef":["synthetic definition"]}]"#
            #expect(components.percentEncodedPath.lowercased().hasSuffix("two%2fwords%3f%23"))
            #expect(url.path.contains("/learners/json/"))
        }
        let response = HTTPURLResponse(url: url, statusCode: url.lastPathComponent == "http" ? 403 : 200,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
struct PhoneRemediationGlossTests {
    @Test func offlineGlossRemainsVisibleOnFailure() async {
        for error in [MWError.noKey, .timeout] {
            let model = LookupModel()
            defer { model.cancel() }
            model.services = LookupServices(dictionary: { _ in throw error },
                transports: .fake(stream: { _ in failing(MWError.timeout) }),
                gather: { _, _ in ([], nil, [], nil, []) }, engines: { [.claudeCode] }, autoPlay: { false },
                wordContrastEnabled: { false }, hasDictionaryKey: { false })
            model.lookup("auditrecordpayload")
            model.reference = localReference
            #expect(await eventually { !model.translating && model.translationError != nil })
            #expect(model.localGlosses == ["n. synthetic local gloss"])
            #expect(model.showsLocalReference)
            #expect(model.historySnapshot().explanationTitle == "本地词典")
        }
    }

    @Test func completeRemoteAnswerHidesFallbackGlossWithoutRemovingIt() async {
        let model = LookupModel()
        defer { model.cancel() }
        model.services = LookupServices(dictionary: { word in
            .found(MWEntry(headword: word, prons: [], definitions: [DefinitionGroup(partOfSpeech: "n.",
                definitions: ["synthetic definition"])], definitionSource: "synthetic"))
        }, transports: .fake(stream: { _ in chunks(["complete synthetic answer"]) }),
        gather: { _, _ in ([], nil, [], nil, []) }, engines: { [.claudeCode] }, autoPlay: { false },
        wordContrastEnabled: { false }, hasDictionaryKey: { true })
        model.lookup("auditrecordpayload")
        model.reference = localReference
        #expect(await eventually { !model.translating && model.translation == "complete synthetic answer" })
        #expect(!model.showsLocalReference)
        #expect(model.localGlosses == ["n. synthetic local gloss"])
        model.translationError = "synthetic interruption"
        #expect(model.showsLocalReference)
    }

    @Test func streamingAndContextualCompletionControlFallbackVisibility() throws {
        let model = LookupModel()
        model.reference = localReference
        model.translation = "partial synthetic answer"
        model.translating = true
        #expect(model.showsLocalReference)
        model.translating = false
        #expect(!model.showsLocalReference)
        model.translation = ""
        model.sentenceContext = try #require(SentenceContext.locating("auditrecordpayload", in: "The auditrecordpayload is synthetic."))
        model.contextState = .loading
        #expect(model.showsLocalReference)
        model.contextState = .result(ContextResult(status: .ambiguous, chosen: nil, meaningZh: "", sentenceZh: ""))
        #expect(model.showsLocalReference)
        model.contextState = .result(ContextResult(status: .ambiguous, chosen: nil,
                                                   meaningZh: "synthetic sentence meaning", sentenceZh: "synthetic translation"))
        #expect(!model.showsLocalReference)
        #expect(model.localGlosses == ["n. synthetic local gloss"])
        model.contextState = .failed("synthetic failure")
        #expect(model.showsLocalReference)
    }

    @Test func contextualFailureKeepsCommonGlossSeparateFromSentenceMeaning() throws {
        let model = LookupModel()
        model.reference = localReference
        model.sentenceContext = try #require(SentenceContext.locating("auditrecordpayload", in: "The auditrecordpayload is synthetic."))
        model.contextState = .failed("synthetic failure")
        #expect(model.showsLocalReference)
        #expect(model.localGlosses == ["n. synthetic local gloss"])
        #expect(model.historySnapshot().explanationTitle == "本地词典")
        #expect(model.historySnapshot().context?.meaningZh.isEmpty != false)
        model.reference = ECDictEntry(word: "synthetic", translations: [" ", "\n"], tags: [],
                                     collinsStars: 0, oxford3000: false, lemma: nil)
        #expect(!model.showsLocalReference && model.localGlosses.isEmpty)
    }

    private var localReference: ECDictEntry {
        ECDictEntry(word: "auditrecordpayload", translations: [" \n", "n. synthetic local gloss"], tags: [],
                    collinsStars: 0, oxford3000: false, lemma: nil)
    }
}
