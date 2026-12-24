import AppKit
import DayScribeCore

/// A small window for a download the user started: what is downloading, how far it
/// has got, and a Cancel button. Automatic downloads never show it.
@MainActor
final class UpdateProgressWindow: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString:
        "Your notes and recordings aren't touched. Transcription stays on this Mac.")
    private let bar = NSProgressIndicator()
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    var onCancel: (() -> Void)?

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
                        styleMask: [.titled, .closable], backing: .buffered, defer: true)
        super.init()
        panel.title = "DayScribe Update"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        detail.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        detail.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        cancel.target = self
        cancel.action = #selector(cancelClicked)
        cancel.keyEquivalent = "\u{1b}"

        let buttons = NSStackView(views: [NSView(), cancel])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [heading, bar, detail, note, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttons.widthAnchor.constraint(equalTo: bar.widthAnchor),
            note.widthAnchor.constraint(equalTo: bar.widthAnchor),
        ])
        panel.contentView = content
    }

    var isVisible: Bool { panel.isVisible }

    /// Shows the window for `state`; anything but a download closes it.
    func show(_ state: Updater.State) {
        guard case .downloading(let version, let received, let total) = state else { close(); return }
        if let total, total > 0, received >= total {
            heading.stringValue = "Checking DayScribe \(version)…"
            detail.stringValue = "Checking the checksum and Laldinsoft’s signature"
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        } else {
            heading.stringValue = "Downloading DayScribe \(version)…"
            detail.stringValue = Updater.amount(received, of: total)
            if let total, total > 0 {
                bar.stopAnimation(nil)
                bar.isIndeterminate = false
                bar.doubleValue = Double(received) / Double(total)
            } else {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
            }
        }
        if !panel.isVisible {
            panel.center()
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func close() {
        bar.stopAnimation(nil)
        if panel.isVisible { panel.orderOut(nil) }
    }

    @objc private func cancelClicked() { onCancel?() }

    /// Closing the window with its close button cancels too: a 430 MB download should
    /// never carry on unseen after the user dismissed it.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onCancel?()
        return true
    }
}
