import SwiftUI

final class MonitorWindow: NSPanel {
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { close() }

    static func placement(on screen: NSScreen, anchorX: CGFloat) -> NSRect {
        let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        // A secondary display can include the menu bar in its visible frame.
        let menuHeight = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
        let top = min(area.maxY, screen.frame.maxY - menuHeight - 8)
        let width = min(510, area.width)
        let height = min(582, top - area.minY)
        let left = min(max(area.minX, anchorX - width / 2), area.maxX - width)
        return NSRect(x: left.rounded(.down), y: top - height, width: width, height: height)
    }
}

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let monitor = Monitor()
    private var panel: MonitorWindow?
    private var item: NSStatusItem!
    private var outsideClick: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }
        button.imagePosition = .imageLeading
        button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "LagWatch")
        button.title = " LagWatch"
        button.target = self
        button.action = #selector(toggle)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        monitor.changed = { state in
            let r = state.reading
            let title: String
            if let first = state.findings.first {
                title = " LagWatch · ⚠ \(first.metric.rawValue)"
            } else {
                title = r.ready ? " LagWatch · \(Metric.cpu.format(r.cpu))" : " LagWatch"
            }
            if button.title != title { button.title = title }
            let load = "CPU \(Metric.cpu.format(r.cpu))   GPU \(r.gpu.map(Metric.gpu.format) ?? "—")   内存压力\(r.pressureName)"
            button.toolTip = (["LagWatch   " + load] + state.findings.map { $0.name + " · " + $0.evidence }).joined(separator: "\n")
        }
        monitor.start()
        DispatchQueue.main.async { [weak self] in
            self?.showPanel()
        }
    }

    @objc private func toggle() {
        let point = NSEvent.mouseLocation
        // The click can land exactly on the shared edge of stacked displays.
        showPanel(at: NSPoint(x: point.x, y: point.y - 1), toggle: true)
    }

    private func showPanel(at point: NSPoint = NSEvent.mouseLocation, toggle: Bool = false) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })
                ?? item.button?.window?.screen ?? NSScreen.main else { return }
        if toggle, let panel, panel.screen == screen, panel.isOnActiveSpace,
           panel.isVisible, panel.occlusionState.contains(.visible) {
            panel.close()
            return
        }
        let frame = MonitorWindow.placement(on: screen, anchorX: point.x)
        let window = panel ?? makePanel(frame: frame)
        panel = window
        window.setFrame(frame, display: true)
        window.makeKeyAndOrderFront(nil)
        if outsideClick == nil {
            outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.panel?.close()
            }
        }
    }

    private func makePanel(frame: NSRect) -> MonitorWindow {
        let window = MonitorWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .statusBar
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.delegate = self
        let view = NSHostingView(rootView: Panel(monitor: monitor))
        view.sizingOptions = []
        view.wantsLayer = true
        view.layer?.cornerRadius = 14
        view.layer?.masksToBounds = true
        window.contentView = view
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? MonitorWindow, window === panel else { return }
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        panel = nil
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard let panel, panel.isVisible, let screen = panel.screen ?? NSScreen.main else { return }
        panel.setFrame(MonitorWindow.placement(on: screen, anchorX: panel.frame.midX), display: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
