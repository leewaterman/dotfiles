import AppKit
import Foundation

@MainActor
final class SwitcherMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller: Switcher
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let statusText = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let detailText = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let switchItem = NSMenuItem(title: "", action: #selector(requestSwitch), keyEquivalent: "")
    private let interruption = NSMenuItem(title: "Active requests may be interrupted", action: nil, keyEquivalent: "")
    private var rendered: Status = .checking
    private var checking = false
    private var busy = false
    private var requestedSource: Engine?
    private var timer: Timer?

    init(controller: Switcher) {
        self.controller = controller
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        for row in [statusText, detailText] { row.isEnabled = false; menu.addItem(row) }
        menu.addItem(.separator())
        switchItem.target = self
        menu.addItem(switchItem)
        interruption.isEnabled = false
        menu.addItem(interruption)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Qwen4 Switcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        quit.isEnabled = true
        menu.addItem(quit)
        item.menu = menu
        item.button?.image = QwenMark.image()
        item.button?.imagePosition = .imageLeading
        render(.checking)
        refresh(recover: true)
        timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        busy ? .terminateCancel : .terminateNow
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    private func refresh(recover: Bool = false) {
        guard !checking, !busy else { return }
        checking = true
        busy = recover
        Task {
            let status = await controller.status(recover: recover)
            checking = false
            busy = false
            if let source = requestedSource {
                requestedSource = nil
                switchFrom(source)
            } else {
                render(status)
            }
        }
    }

    @objc private func requestSwitch() {
        guard !busy, case .serving(let source, _) = rendered else { return }
        if checking {
            requestedSource = source
            render(.switching)
            return
        }
        switchFrom(source)
    }

    private func switchFrom(_ source: Engine) {
        busy = true
        render(.switching)
        Task {
            let status = await controller.switchFrom(source)
            busy = false
            render(status)
        }
    }

    private func render(_ status: Status) {
        rendered = status
        let title: String
        let detail: String?
        let target: Engine?
        switch status {
        case .checking: (title, detail, target) = ("Checking…", nil, nil)
        case .switching: (title, detail, target) = ("Switching…", "Waiting for the engine handoff.", nil)
        case let .serving(engine, note): (title, detail, target) = (engine.title, note, engine.other)
        case let .conflict(reason): (title, detail, target) = ("Conflict", reason, nil)
        case let .unavailable(reason): (title, detail, target) = ("Unavailable", reason, nil)
        }
        item.button?.title = MenuBarTitle.title(for: title)
        item.button?.setAccessibilityLabel(MenuBarTitle.accessibilityLabel(for: title))
        statusText.title = target == nil ? title : "\(title) is serving"
        detailText.isHidden = detail == nil
        if let detail {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            let label = NSTextField(wrappingLabelWithString: detail)
            label.attributedStringValue = NSAttributedString(string: detail, attributes: [
                .font: NSFont.menuFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ])
            let width: CGFloat = 290
            let height = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 2_000)).height ?? 20
            let view = NSView(frame: NSRect(x: 0, y: 0, width: width + 32, height: height + 8))
            label.frame = NSRect(x: 16, y: 4, width: width, height: height)
            view.addSubview(label)
            detailText.view = view
            detailText.title = detail
        }
        switchItem.isHidden = target == nil
        interruption.isHidden = target == nil
        switchItem.isEnabled = target != nil && !busy
        if let target { switchItem.title = "Switch to \(target.title)" }
    }
}

/// The menu bar item shows the logo plus the state word alone; VoiceOver still hears the model name.
enum MenuBarTitle {
    static func title(for word: String) -> String { word }
    static func accessibilityLabel(for word: String) -> String { "Qwen4: \(word)" }
}

@main
struct QwenSwitcherApp {
    @MainActor static func main() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let layout = AgentLayout.production(home: home)
        let journal = Journal(folder: home.appendingPathComponent("Library/Application Support/Qwen4 Switcher"))
        let app = NSApplication.shared
        let delegate = SwitcherMenu(controller: Switcher(journal: journal) { try MacSystem(layout: layout) })
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
