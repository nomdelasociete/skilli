#if SKILLI_SELFTEST
import AppKit
import SkilliCore
import SwiftUI

/// A synchronous CLI. No application delegate, run loop, window ordering,
/// event delivery, system AX client or screen capture.
@MainActor
enum DemoInspect {
    static func run(_ options: InspectOptions) throws {
        let app = NSApplication.shared
        guard app.setActivationPolicy(.prohibited),
              let appearance = NSAppearance(named: options.appearance == .dark ? .darkAqua : .aqua)
        else { throw InspectOptions.Problem("Cannot prepare offscreen rendering") }
        app.appearance = appearance
        var result: Result<Void, Error> = .success(())
        appearance.performAsCurrentDrawingAppearance {
            result = Result { try render(options) }
        }
        try result.get()
    }

    private static func render(_ options: InspectOptions) throws {
        switch options.mode {
        case .launcher, .clipboard, .actions:
            let index = AppIndex(demoApps: [("Notes", "note.text"), ("Calendar", "calendar"), ("Safari", "safari"),
                                            ("Mail", "envelope"), ("Terminal", "terminal")])
            let usage = UsageStore(counts: [:])
            let launcher = LauncherController(index: index, usage: usage, learning: LearningStore(fileURL: nil),
                                              recentSearches: RecentSearchStore(fileURL: nil))
            let rows = options.mode == .clipboard ? copies(options.query) : results(options, index: index, usage: usage)
            launcher.prepareInspection(options, rows: rows)
            try withExtendedLifetime(launcher) { try capture(launcher.window, options) }
        case .ask:
            let card = AIPopover()
            card.prepareInspection(question: options.query.isEmpty ? "What did we agree on?" : options.query,
                                   answer: "Margot Martin will send the revised brief on Thursday.\n\nCamille will review it before Friday’s meeting.")
            try capture(card.window, options)
        case .recorder:
            let card = RecordCardView()
            card.showRecord(name: "Weekly review", consent: true, attendees: ["Margot Martin", "Camille"])
            card.setLanguages([("en-US", "English")], picked: "en-US")
            card.setMicrophone(.on("Built-in microphone"), level: 0.4)
            card.setMacSound(failure: nil, blockedWhile: nil, level: 0.2)
            card.frame.size = NSSize(width: RecordCardView.width, height: card.fittingHeight)
            let glass = Theme.glass(cornerRadius: Theme.Radius.card, content: card)
            let root = NSView(frame: glass.bounds.insetBy(dx: -Theme.glassMargin, dy: -Theme.glassMargin))
            glass.frame.origin = NSPoint(x: Theme.glassMargin, y: Theme.glassMargin)
            root.addSubview(glass)
            try capture(panel(root), options)
        case .settings:
            let name = options.pane ?? "general"
            guard let pane = SettingsPane.allCases.first(where: {
                $0.rawValue.caseInsensitiveCompare(name) == .orderedSame || $0.title.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw InspectOptions.Problem("Unknown Settings pane \(name)") }
            let view = NSHostingView(rootView: InspectionSettings(pane: pane))
            view.frame.size = NSSize(width: 760, height: 680)
            view.identifier = NSUserInterfaceItemIdentifier(pane.rawValue)
            try capture(panel(view), options)
        }
    }

    private static func panel(_ content: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: content.bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = content
        return panel
    }

    private static func results(_ options: InspectOptions, index: AppIndex, usage: UsageStore) -> [LauncherItem] {
        let query = FuzzyMatcher.Query(options.query)
        var rows: [LauncherItem] = []
        // Use commands for ⌘K. An app's actions would inspect its bundle.
        if options.mode == .launcher {
            rows = index.search(options.query, usage: usage, limit: 5).map(LauncherItem.app)
        }
        let commands = LauncherCommand.all.filter { command in
            query.isEmpty || FuzzyMatcher.score(query, FuzzyCandidate(command.title)) != nil
        }
        rows += commands.prefix(8 - rows.count).map(LauncherItem.command)
        if !query.isEmpty { rows.append(.ask(options.query)) }
        return rows
    }

    // Fix all three dates (list, day header and preview) to the same
    // calendar, time zone and reference day in this isolated process.
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let reference = Date(timeIntervalSince1970: 1_700_000_000)
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    static func clipDate(_ date: Date, header: Bool) -> String {
        header ? ClipboardDay.header(date, now: reference, calendar: calendar, locale: locale)
               : ClipboardDay.short(date, now: reference, calendar: calendar, locale: locale)
    }

    private static func copies(_ query: String) -> [LauncherItem] {
        let formatter = ClipboardPreviewView.copied
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        formatter.calendar = calendar
        formatter.doesRelativeDateFormatting = false
        formatter.dateFormat = "d MMM yyyy 'at' HH:mm"
        let texts = ["Camille’s brief", "Margot Martin", "hi@example.com",
                     "#368A7B", "Weekly review", "Jean-François", "Design notes", "Meeting agenda"]
        return texts.enumerated().compactMap { offset, text in
            guard query.isEmpty || text.localizedCaseInsensitiveContains(query) else { return nil }
            let date = reference.addingTimeInterval(-Double(offset * 300))
            return .clip(ClipboardStore.Item(id: Int64(offset + 1), kind: .text, text: text, ocr: nil, image: nil,
                                             size: nil, app: nil, appName: "Notes", copiedAt: date))
        }
    }

    private static func capture(_ window: NSWindow, _ options: InspectOptions) throws {
        guard let root = window.contentView, !window.isVisible else { throw InspectOptions.Problem("Expected an offscreen view") }
        window.appearance = NSApp.appearance
        root.layoutSubtreeIfNeeded()
        if let path = options.screenshotPath {
            guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
                throw InspectOptions.Problem("Could not allocate the screenshot")
            }
            root.cacheDisplay(in: root.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw InspectOptions.Problem("Could not encode the screenshot")
            }
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let report = InspectReport(options: options, tree: node(root), screenshotPath: options.screenshotPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(report)
        data.append(0x0a)
        if let path = options.outputPath {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } else {
            try FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    private static func node(_ view: NSView) -> ViewNode {
        let field = view as? NSTextField
        let textView = view as? NSTextView
        let button = view as? NSButton
        let role: ViewNode.Role
        if let field {
            role = field.isEditable ? .editable : field.stringValue.isEmpty ? .decoration : .text
        } else if let textView {
            role = textView.isEditable ? .editable : .text
        } else if view is NSImageView {
            role = .image
        } else if view is NSScrollView || view is NSClipView {
            role = .scroll
        } else if button != nil || view is NSSwitch || view is NSSlider || view is NSSegmentedControl ||
                    [.button, .popUpButton, .checkBox, .radioButton].contains(view.accessibilityRole()) {
            role = .control
        } else if view is HairlineView || view is NSScroller {
            role = .decoration
        } else {
            role = .container
        }
        var textFrame: CGRect?
        let truncated: Bool
        if let field, role == .text, field.maximumNumberOfLines == 1 || field.cell?.wraps == false {
            let width = field.intrinsicContentSize.width
            truncated = width > field.bounds.width + 2
            if width > 0, width < field.bounds.width {
                var rect = field.bounds
                rect.size.width = width
                switch field.alignment {
                case .right: rect.origin.x = field.bounds.maxX - width
                case .center: rect.origin.x = field.bounds.midX - width / 2
                default: break
                }
                textFrame = field.convert(rect, to: nil)
            }
        } else {
            truncated = false
        }
        // A search field owns the magnifier and cancel button. AppKit
        // deliberately extends their hit targets past its private subviews.
        let children = view is NSSearchField ? [] : view.subviews.map(node)
        return ViewNode(className: String(describing: type(of: view)), role: role, identifier: view.identifier?.rawValue,
                        accessibilityLabel: view.accessibilityLabel(), title: button?.title ?? view.accessibilityTitle(),
                        text: field?.stringValue ?? textView?.string, frame: view.convert(view.bounds, to: nil), bounds: view.bounds, textFrame: textFrame,
                        isHidden: view.isHidden || view.alphaValue == 0, isTruncated: truncated, children: children)
    }
}

/// The live panes refresh permissions, accounts and files on appearance.
/// Keep their sidebar, headers and setting names, with inert values instead.
private struct InspectionSettings: View {
    let pane: SettingsPane
    let navigation: SettingsNavigation
    let search: SettingsSearchModel

    init(pane: SettingsPane) {
        self.pane = pane
        let navigation = SettingsNavigation()
        // The sidebar's selected-row material is transparent off screen.
        navigation.pane = nil
        self.navigation = navigation
        search = SettingsSearchModel(navigation: navigation)
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(navigation: navigation, search: search).padding(.top, 12).frame(width: 196)
            Divider()
            Form {
                Section {
                    ForEach(SettingsTable.entries.filter { $0.pane == pane.rawValue }, id: \.key) { entry in
                        LabeledContent {
                            if entry.kind == .toggle {
                                InspectionSwitch(entry: entry)
                            } else {
                                Text(SettingsTable.options(of: entry).first?.title ?? "None")
                            }
                        } label: {
                            InspectionLabel(entry: entry)
                        }
                    }
                } header: {
                    PaneHeader(pane: pane)
                }
            }
            .formStyle(.grouped)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: 760, height: 680)
    }
}

/// SwiftUI draws plain Text directly. Expose the fixture labels to the
/// AppKit walk, including the setting key for callers locating a row.
private struct InspectionLabel: NSViewRepresentable {
    let entry: SettingEntry

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: entry.name)
        field.identifier = NSUserInterfaceItemIdentifier(entry.key)
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {}
}

private struct InspectionSwitch: NSViewRepresentable {
    let entry: SettingEntry

    func makeNSView(context: Context) -> NSSwitch {
        let control = NSSwitch()
        control.setAccessibilityLabel(entry.name)
        return control
    }

    func updateNSView(_ control: NSSwitch, context: Context) {}
}
#endif
