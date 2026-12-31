import AppKit
import CoreText
import ScreenCaptureKit
import Vision

/// Capturing the screen on the Mac; reading what was captured is in ScreenLines.swift, shared with the iPhone.
extension ScreenText {
    // MARK: - Capturing

    enum Failure: Error, Equatable {
        /// Screen Recording is off for Dict.
        case permission
        /// The pointer is over Dict's own window, or no window at all.
        case noWindow
        /// Another capture (here or in another Dict) is still running.
        case busy
        /// ScreenCaptureKit didn't answer in time.
        case timeout
        case capture(String)
        /// Vision text recognition failed even after fallback.
        case recognition
    }

    /// How long a capture may take before the read gives up (it is left to finish, holding the gate).
    static let captureTimeout: TimeInterval = 2.5
    /// How long a read waits for another capture to finish.
    static let gateWait: TimeInterval = 1.0
    /// How long Vision OCR may take before giving up (and falling back to CPU once when ANE is cold-compiling).
    static let recognitionTimeout: TimeInterval = 3.0
    /// How long a hover waits for an in-flight ANE OCR (or startup warm-up) before trying temporary CPU OCR.
    static let recognitionGateWait: TimeInterval = 0.25

    /// In-process gates keeping stalled Vision calls from piling up behind a cold ANE/Metal compile.
    static let aneRecognitionGate = CaptureGate(lockFile: nil)
    static let cpuRecognitionGate = CaptureGate(lockFile: nil)

    private static let warmUpLock = NSLock()
    private nonisolated(unsafe) static var warmUpStarted = false

    /// Compiles Vision's text-recognition models on ANE/Metal in the background so the first hover after a cold boot
    /// or macOS upgrade doesn't stall for tens of seconds. Uses an in-memory image (no Screen Recording needed).
    static func warmUpVision() {
        guard !prefersCPUFallback else { return }
        let shouldStart = warmUpLock.withLock {
            guard !warmUpStarted else { return false }
            warmUpStarted = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) {
            guard await aneRecognitionGate.acquire(within: 0) else { return }
            defer { aneRecognitionGate.release() }
            guard let image = warmUpImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = true
            try? VNImageRequestHandler(cgImage: image).perform([request])
        }
    }

    /// A tiny synthetic image containing a word so Vision warms both text detection and sequence recognition models.
    static func warmUpImage() -> CGImage? {
        let width = 160, height = 40
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 22, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        if let attributed = CFAttributedStringCreate(nil, "Hello" as CFString, attrs as CFDictionary) {
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 16, y: 12)
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    static var isPermitted: Bool { CGPreflightScreenCaptureAccess() }

    /// Diagnostics (`--readpoint`): each stage of a read, as it is reached.
    nonisolated(unsafe) static var trace: (String) -> Void = { _ in }

    /// Asks macOS for Screen Recording: the system prompt appears once; after that, only System Settings changes it.
    static func requestPermission() { CGRequestScreenCaptureAccess() }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Reads the window under `point` through `read`, growing the captured band while the sentence runs past it.
    static func readGrowing(around point: CGPoint, onCPUFallback: (@Sendable () -> Void)? = nil,
                            read: ([RecognisedLine], CGRect) -> ScreenRead?) async throws
        -> (result: ScreenRead?, log: [String], bundleID: String?) {
        guard isPermitted else { throw Failure.permission }
        guard let window = window(at: point) else { throw Failure.noWindow }
        let grown = try await readGrowing(around: point, window: window.bounds, capture: { band in
            try await lines(in: band, of: window, pointer: point, onCPUFallback: onCPUFallback)
        }, read: read)
        return (grown.result, grown.log, NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier)
    }

    /// The lines read in a band of the window under `point` (screen points, origin top left), the band, and the app.
    static func lines(around point: CGPoint) async throws -> (lines: [RecognisedLine], band: CGRect, bundleID: String?) {
        guard isPermitted else { throw Failure.permission }
        guard let window = window(at: point) else { throw Failure.noWindow }
        let band = window.bounds.intersection(CGRect(x: window.bounds.minX, y: point.y - bandHeight / 2,
                                                     width: window.bounds.width, height: bandHeight))
        guard !band.isEmpty else { throw Failure.noWindow }
        return (try await lines(in: band, of: window, pointer: point), band, NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier)
    }

    /// The lines recognised in `band` of `window`.
    private static func lines(in band: CGRect, of window: (id: CGWindowID, bounds: CGRect, pid: pid_t),
                              pointer: CGPoint, onCPUFallback: (@Sendable () -> Void)? = nil) async throws -> [RecognisedLine] {
        trace("window \(window.id), band \(band)")
        try Task.checkCancellation()
        let (image, captured) = try await capture(through: .shared, within: captureTimeout) {
            try await snapshot(windowID: window.id, band: band, pointer: pointer)
        }
        trace("captured \(image.width)x\(image.height) of \(captured)")
        try Task.checkCancellation()
        let provider = Reference.current
        let lines: [RecognisedLine]
        do {
            lines = try await recogniseBounded(onCPUFallback: {
                trace("vision: CPU fallback")
                onCPUFallback?()
            }) { forceCPU, cancellation in
                try Reference.pin(provider) {
                    try recognise(image, band: captured, forceCPU: forceCPU, cancellation: cancellation, onCPUFallback: {
                        trace("vision: CPU fallback")
                        onCPUFallback?()
                    })
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.recognition
        }
        trace("recognised \(lines.count) lines")
        return lines
    }

    /// Runs synchronous Vision OCR through `gate` with a `timeout` and bridged `VNRequest` cancellation.
    /// When `timeout` fires or the caller cancels, `cancellation.cancel()` invokes `VNRequest.cancel()`,
    /// while the detached task keeps holding `gate` until Vision actually returns so stalled calls cannot pile up.
    static func runGatedRecognition<T: Sendable>(
        through gate: CaptureGate,
        gateWait: TimeInterval,
        within timeout: TimeInterval,
        _ work: @escaping @Sendable (VisionCancellation) throws -> T
    ) async throws -> T {
        guard await gate.acquire(within: gateWait) else {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.busy
        }
        guard !Task.isCancelled else {
            gate.release()
            throw CancellationError()
        }
        let cancellation = VisionCancellation()
        let running = Task.detached(priority: .userInitiated) { () throws -> T in
            defer { gate.release() }
            return try work(cancellation)
        }
        return try await Deadline.value(within: timeout, timeout: Failure.timeout) {
            try await withTaskCancellationHandler {
                try await running.value
            } onCancel: {
                cancellation.cancel()
                running.cancel()
            }
        }
    }

    /// Runs Vision OCR with ANE/CPU gates, timeout, and temporary CPU fallback when ANE is cold-compiling or busy.
    /// Unlike `prefersCPUFallback` (which latches after a real E5RT/ANE error), a timeout/busy fallback is temporary
    /// so subsequent hovers return to ANE once cold compilation finishes.
    static func recogniseBounded<T: Sendable>(
        aneGate: CaptureGate = aneRecognitionGate,
        cpuGate: CaptureGate = cpuRecognitionGate,
        aneGateWait: TimeInterval = recognitionGateWait,
        cpuGateWait: TimeInterval = gateWait,
        timeout: TimeInterval = recognitionTimeout,
        preferCPU: Bool = prefersCPUFallback,
        onCPUFallback: (@Sendable () -> Void)? = nil,
        run: @escaping @Sendable (_ forceCPU: Bool, _ cancellation: VisionCancellation) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        if preferCPU {
            return try await runGatedRecognition(through: cpuGate, gateWait: cpuGateWait, within: timeout) { cancellation in
                try run(true, cancellation)
            }
        }
        do {
            return try await runGatedRecognition(through: aneGate, gateWait: aneGateWait, within: timeout) { cancellation in
                try run(false, cancellation)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch Failure.timeout, Failure.busy {
            try Task.checkCancellation()
            let result = try await runGatedRecognition(through: cpuGate, gateWait: cpuGateWait, within: timeout) { cancellation in
                try run(true, cancellation)
            }
            onCPUFallback?()
            return result
        }
    }

    /// The topmost ordinary window under `point`, unless one of Dict's own windows is in front of it.
    static func window(at point: CGPoint) -> (id: CGWindowID, bounds: CGRect, pid: pid_t)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return window(at: point, in: list, ownPID: getpid())
    }

    /// Front to back, any layer: a Dict window (the floating lookup panel among them) over the point means nothing
    /// is read; other apps' floating windows are passed over for the ordinary window beneath.
    static func window(at point: CGPoint, in list: [[String: Any]], ownPID: pid_t) -> (id: CGWindowID, bounds: CGRect, pid: pid_t)? {
        for info in list {
            guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo), bounds.contains(point),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if pid == ownPID { return nil }
            guard info[kCGWindowLayer as String] as? Int == 0, let number = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            return (number, bounds, pid)
        }
        return nil
    }

    /// Runs `work` (a capture) holding `gate`, and waits for it at most `seconds`. Past that the read fails with
    /// `.timeout`, while `work` goes on holding the gate until it really returns: a capture that is late must not
    /// overlap the next one.
    static func capture<T: Sendable>(through gate: CaptureGate, within seconds: TimeInterval,
                                     _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        guard await gate.acquire(within: gateWait) else { throw Failure.busy }
        guard !Task.isCancelled else {
            gate.release()
            throw CancellationError()
        }
        let running = Task.detached { () async throws -> T in
            defer { gate.release() }
            return try await work()
        }
        return try await Deadline.value(within: seconds, timeout: Failure.timeout) { try await running.value }
    }

    /// Where to capture `band` (screen points, origin top left): on the display the pointer is on, else the one
    /// holding most of it, the band cut to that display, and the cut band in the display's own points. A window over
    /// two displays is read where the pointer is, even on the smaller part of it.
    static func displayBand(_ band: CGRect, displays: [CGRect], pointer: CGPoint? = nil) -> (display: Int, band: CGRect, source: CGRect)? {
        let parts = displays.enumerated().map { ($0.offset, band.intersection($0.element), $0.element) }
            .filter { !$0.1.isNull && !$0.1.isEmpty }
        let under = pointer.flatMap { point in parts.first { $0.2.contains(point) } }
        guard let best = under ?? parts.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else { return nil }
        return (best.0, best.1, best.1.offsetBy(dx: -best.2.minX, dy: -best.2.minY))
    }

    /// A band of one window as it is on screen, and the part of the band the image covers. Captured from the display,
    /// showing that window alone: a rect in the window's own points is not where the window is drawn for every window
    /// (Chrome full screen on a second display read its title bar, on macOS 27).
    private static func snapshot(windowID: CGWindowID, band: CGRect, pointer: CGPoint) async throws -> (CGImage, CGRect) {
        trace("asking for shareable content")
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        trace("shareable content: \(content.windows.count) windows")
        guard let window = content.windows.first(where: { $0.windowID == windowID }),
              let placed = displayBand(band, displays: content.displays.map(\.frame), pointer: pointer) else { throw Failure.noWindow }
        let filter = SCContentFilter(display: content.displays[placed.display], including: [window])
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.sourceRect = placed.source
        configuration.width = Int(placed.source.width * scale)
        configuration.height = Int(placed.source.height * scale)
        configuration.showsCursor = false
        do {
            return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration), placed.band)
        } catch {
            throw Failure.capture(error.localizedDescription)
        }
    }
}

/// One screen capture at a time, in this process and in any other Dict (the menu-bar app and a `--readpoint`
/// diagnostic): two at once can deadlock ScreenCaptureKit (XiaolaiDict measured 6 of 6). An actor is not enough:
/// it lets another call in at every `await`. Held from before the capture starts until it really ends.
final class CaptureGate: @unchecked Sendable {
    static let shared = CaptureGate(lockFile: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/capture.lock"))

    private let lock = NSLock()
    private var busy = false
    private let lockFile: URL?
    private var descriptor: Int32 = -1

    /// - Parameter lockFile: shared with other processes through `flock`; nil keeps the gate to this process.
    init(lockFile: URL?) { self.lockFile = lockFile }

    /// Waits until the gate is free here and in every other Dict, for at most `seconds`; false if it never was.
    func acquire(within seconds: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while true {
            if tryAcquire() { return true }
            if Date() >= end || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !busy else { return false }
        if let lockFile {
            try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return false }
            // Released by the system too if the holder dies.
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                return false
            }
            descriptor = fd
        }
        busy = true
        return true
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
        busy = false
    }
}
