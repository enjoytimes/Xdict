import AppKit
import SwiftUI

/// Where the popup goes to leave the sentence it was read in in view: under it, else to its right, else to its
/// left, else above it. A place must hold the panel at its tallest, so a translation streaming in never makes its
/// results scroll; failing that, the place with the most room. Coordinates are AppKit's.
struct PanelPlacement: Equatable {
    enum Anchor: Equatable {
        /// The top edge stays put and the panel grows down.
        case top(CGFloat)
        /// The bottom edge stays put and the panel grows up.
        case bottom(CGFloat)
    }
    var x: CGFloat
    var anchor: Anchor
    var maxHeight: CGFloat

    /// Less room than this everywhere and the results would scroll after a line or two: the popup goes by the mouse.
    static let minimumRoom: CGFloat = 300
    static let gap: CGFloat = 8
    static let margin: CGFloat = 8

    /// Nil when no place leaves the sentence in view with room for the panel (it fills the screen).
    static func avoiding(_ sentence: CGRect, width: CGFloat, mouse: CGPoint, visible: CGRect,
                         maxHeight: CGFloat = LookupPanel.maxHeight) -> PanelPlacement? {
        let low = visible.minY + margin, high = visible.maxY - margin
        // The panel at its tallest, or as tall as the screen allows.
        let needed = min(maxHeight, high - low)
        var nearMouse = min(mouse.x + 12, visible.maxX - margin - width)
        nearMouse = max(nearMouse, visible.minX + margin)

        var places: [PanelPlacement] = []
        let under = sentence.minY - gap
        places.append(PanelPlacement(x: nearMouse, anchor: .top(under), maxHeight: min(maxHeight, under - low)))
        // Beside it, level with its first line, raised as far as needed for the panel's height.
        let top = min(high, max(min(sentence.maxY, high), low + needed))
        let beside = min(maxHeight, top - low)
        if visible.maxX - margin - (sentence.maxX + gap) >= width {
            places.append(PanelPlacement(x: sentence.maxX + gap, anchor: .top(top), maxHeight: beside))
        }
        if sentence.minX - gap - width >= visible.minX + margin {
            places.append(PanelPlacement(x: sentence.minX - gap - width, anchor: .top(top), maxHeight: beside))
        }
        let over = sentence.maxY + gap
        places.append(PanelPlacement(x: nearMouse, anchor: .bottom(over), maxHeight: min(maxHeight, high - over)))

        if let whole = places.first(where: { $0.maxHeight >= needed }) { return whole }
        // The first of the roomiest: `max` would take the last.
        guard let most = places.map(\.maxHeight).max(), most >= min(minimumRoom, needed) else { return nil }
        return places.first { $0.maxHeight == most }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// How tall the results may be, for the view: less than usual where the panel would otherwise cover the sentence.
final class PanelLayout: ObservableObject {
    @Published var resultHeight = LookupPanel.maxResultHeight
}

/// Floating, non-activating panel that shows near the mouse cursor.
/// Its top edge stays put while the content grows (streaming translation).
final class LookupPanel: NSPanel, NSWindowDelegate {
    /// The results scroll beyond this height, leaving room for the title bar and search field.
    static let maxResultHeight: CGFloat = 500
    static let maxHeight: CGFloat = 600

    private var anchor: PanelPlacement.Anchor?
    /// The tallest the panel may grow where it was put; nil: the screen's height.
    private var heightLimit: CGFloat?
    /// Set while Dict moves or resizes the panel itself: any other move is the reader dragging it.
    private var movingItself = false
    private let layout = PanelLayout()
    private let model: LookupModel
    /// While shown without focus (a hover): a click outside or Esc closes the panel.
    private var dismissMonitors: [Any] = []

    init(model: LookupModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
                   styleMask: [.titled, .closable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        delegate = self

        let controller = NSHostingController(rootView: LookupView(model: model, layout: layout))
        controller.sizingOptions = [.preferredContentSize]
        contentViewController = controller
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Hide the reusable panel through the same path as Escape and Option.
        dismiss()
        return false
    }

    /// - Parameters:
    ///   - takingFocus: false for a hover, so keys (page turns, typing) stay with the app being read.
    ///   - sentence: where the sentence read is on screen (global, origin top left), to leave it in view.
    func showNearMouse(takingFocus: Bool = true, avoiding sentence: CGRect? = nil) {
        let mouse = NSEvent.mouseLocation
        let size = frame.size
        // On the screen showing most of it; a box no screen shows is an app's stale or made-up answer: the mouse is
        // gone by instead. A sentence running off the screen's edge still has room on the other side of it.
        if let sentence = sentence.map(Self.appKitFrame), sentence.width < 4000, sentence.height < 4000,
           let screen = NSScreen.screens.max(by: { $0.frame.intersection(sentence).area < $1.frame.intersection(sentence).area }),
           screen.frame.intersection(sentence).area > 0,
           let placement = PanelPlacement.avoiding(sentence, width: size.width, mouse: mouse, visible: screen.visibleFrame) {
            place(placement, size: size)
        } else {
            placeNearMouse(mouse, size: size)
        }
        if takingFocus || isKeyWindow {
            // Focused, it closes when it loses focus: a hover's click and Esc watchers are not needed any more.
            removeDismissMonitors()
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
            watchForDismissal()
        }
    }

    /// Accessibility's and the screen reader's coordinates (origin at the main screen's top left) as AppKit's.
    static func appKitFrame(_ frame: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    private func place(_ placement: PanelPlacement, size: CGSize) {
        anchor = placement.anchor
        heightLimit = placement.maxHeight
        layout.resultHeight = max(0, min(Self.maxResultHeight, placement.maxHeight - (Self.maxHeight - Self.maxResultHeight)))
        let height = min(size.height, placement.maxHeight)
        let y: CGFloat
        switch placement.anchor {
        case .top(let top): y = top - height
        case .bottom(let bottom): y = bottom
        }
        setFrame(NSRect(x: placement.x, y: y, width: size.width, height: height), display: true)
    }

    private func placeNearMouse(_ mouse: CGPoint, size: CGSize) {
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero

        var x = mouse.x + 12
        if x + size.width > visible.maxX { x = visible.maxX - size.width - 8 }
        x = max(x, visible.minX + 8)
        var top = mouse.y - 16
        // Leave room for the panel to grow downward; flip above the cursor near the bottom edge.
        let room = min(Self.maxHeight, visible.height - 16)
        if top - room < visible.minY { top = min(visible.maxY - 8, mouse.y + room) }
        top = min(top, visible.maxY - 8)

        anchor = .top(top)
        heightLimit = nil
        layout.resultHeight = Self.maxResultHeight
        setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    private func watchForDismissal() {
        guard dismissMonitors.isEmpty else { return }
        if let click = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !NSMouseInRect(NSEvent.mouseLocation, self.frame, false) else { return }
                self.dismiss()
            }
        }) { dismissMonitors.append(click) }
        if let escape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            MainActor.assumeIsolated { if event.keyCode == 53 { self?.dismiss() } }
        }) { dismissMonitors.append(escape) }
        // A click in another of Dict's own windows (历史与收藏) never reaches the global monitor.
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated { if let self, event.window !== self { self.dismiss() } }
            return event
        }) { dismissMonitors.append(local) }
    }

    private func removeDismissMonitors() {
        dismissMonitors.forEach(NSEvent.removeMonitor)
        dismissMonitors = []
    }

    /// Content-driven resizes keep the anchored edge fixed; plain moves (dragging) pass through.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if let anchor, rect.size != frame.size {
            if let heightLimit { rect.size.height = min(rect.height, heightLimit) }
            switch anchor {
            case .top(let top):
                rect.origin.y = top - rect.height
                // The screen it is going to: on its way from another display, `screen` is still that one.
                let target = NSScreen.screens.max { $0.frame.intersection(rect).area < $1.frame.intersection(rect).area }
                if let visible = (target?.frame.intersects(rect) == true ? target : screen)?.visibleFrame {
                    rect.size.height = min(rect.height, visible.height - 16)
                    rect.origin.y = max(top - rect.height, visible.minY + 8)
                }
            case .bottom(let bottom):
                rect.origin.y = bottom
            }
        }
        movingItself = true
        defer { movingItself = false }
        super.setFrame(rect, display: flag)
    }

    func dismiss() {
        model.cancel()
        orderOut(nil)
        removeDismissMonitors()
    }

    func windowDidMove(_ notification: Notification) {
        // Dragged: it stays where it was put, growing down, as tall as the screen allows.
        if !movingItself {
            heightLimit = nil
            layout.resultHeight = Self.maxResultHeight
            anchor = .top(frame.maxY)
            return
        }
        switch anchor {
        case .bottom: anchor = .bottom(frame.minY)
        default: anchor = .top(frame.maxY)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }
}
