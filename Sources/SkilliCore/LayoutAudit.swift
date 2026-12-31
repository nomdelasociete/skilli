import Foundation

/// Arguments after the executable name. Either marker reserves the invocation
/// so a typo cannot fall through to a normal launch, even in a shipping build.
public struct InspectOptions: Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case launcher, clipboard, actions, ask, settings, recorder
    }

    public enum Appearance: String, Codable, Sendable {
        case light, dark
    }

    public struct Problem: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }

        public init(_ message: String) { self.message = message }
    }

    public let mode: Mode
    public let query: String
    public let pane: String?
    public let appearance: Appearance
    public let screenshotPath: String?
    public let outputPath: String?

    public static func parse(_ arguments: [String]) throws -> Self? {
        guard arguments.contains("--demo") || arguments.contains("--inspect") else { return nil }
        var values: [String: String] = [:]
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            guard values[flag] == nil else { throw Problem("Repeated option \(flag)") }
            switch flag {
            case "--demo", "--inspect":
                values[flag] = ""
            case "--mode", "--query", "--pane", "--appearance", "--screenshot", "--output":
                guard let value = rest.popFirst(), !value.hasPrefix("--"), !value.isEmpty || flag == "--query" else {
                    throw Problem("Missing value for \(flag)")
                }
                values[flag] = value
            default:
                throw Problem("Unknown option \(flag)")
            }
        }
        guard values["--demo"] != nil, values["--inspect"] != nil else { throw Problem("Use --demo and --inspect together") }
        guard let mode = Mode(rawValue: values["--mode"] ?? "launcher") else {
            throw Problem("Expected --mode \(Mode.allCases.map(\.rawValue).joined(separator: "|"))")
        }
        guard let appearance = Appearance(rawValue: values["--appearance"] ?? "dark") else {
            throw Problem("Expected --appearance light|dark")
        }
        guard mode == .settings || values["--pane"] == nil else { throw Problem("--pane requires --mode settings") }
        if values["--query"] != nil, mode == .settings || mode == .recorder {
            throw Problem("--query is unavailable in \(mode.rawValue) mode")
        }
        if let png = values["--screenshot"], let json = values["--output"],
           URL(fileURLWithPath: png).standardizedFileURL == URL(fileURLWithPath: json).standardizedFileURL {
            throw Problem("Use different paths for --screenshot and --output")
        }
        return Self(mode: mode, query: values["--query"] ?? "", pane: values["--pane"], appearance: appearance,
                    screenshotPath: values["--screenshot"], outputPath: values["--output"])
    }
}

/// A snapshot, independent of AppKit. Frames share window coordinates
/// (points, bottom left). Bounds stay local, including any scroll offset.
public struct ViewNode: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case container, scroll, decoration, text, control, editable, image

        var needsSize: Bool { self == .control || self == .editable || self == .text }
        var checksOverlap: Bool { needsSize || self == .image }
    }

    public let className: String
    public let role: Role
    public let identifier: String?
    public let accessibilityLabel: String?
    public let title: String?
    public let text: String?
    public let frame: CGRect
    /// The occupied width of an aligned label can be much smaller than its
    /// frame. Use that span for overlap, but the full frame for containment.
    public let textFrame: CGRect?
    public let bounds: CGRect
    public let isHidden: Bool
    public let isTruncated: Bool
    public let children: [ViewNode]

    public init(className: String, role: Role, identifier: String? = nil, accessibilityLabel: String? = nil,
                title: String? = nil, text: String? = nil, frame: CGRect, bounds: CGRect? = nil, textFrame: CGRect? = nil,
                isHidden: Bool = false, isTruncated: Bool = false, children: [ViewNode] = []) {
        self.className = className
        self.role = role
        self.identifier = identifier
        self.accessibilityLabel = accessibilityLabel
        self.title = title
        self.text = text
        self.frame = frame
        self.textFrame = textFrame
        self.bounds = bounds ?? CGRect(origin: .zero, size: frame.size)
        self.isHidden = isHidden
        self.isTruncated = isTruncated
        self.children = children
    }
}

public enum LayoutAudit {
    public struct Finding: Codable, Equatable, Sendable {
        public enum Severity: String, Codable, Sendable { case warning, info }
        public enum Kind: String, Codable, Sendable {
            case outOfBounds, siblingOverlap, truncatedText, missingAccessibilityLabel, zeroSize
        }

        public let severity: Severity
        public let kind: Kind
        public let path: String
        public let message: String
        public let frame: CGRect
    }

    /// The path is a JSON pointer. Keep original indices even for hidden
    /// siblings. Count the entire snapshot, audit only the visible portion.
    public static func inspect(_ root: ViewNode) -> (nodeCount: Int, findings: [Finding]) {
        let tolerance: CGFloat = 2
        var findings: [Finding] = []
        var count = 0

        func visit(_ node: ViewNode, path: String, clip: CGRect) {
            count += 1
            // Only a hidden ancestor or a scroll clip hides descendants.
            // AppKit can draw children outside a collapsed container.
            let active = !node.isHidden && !clip.isEmpty
            if active, node.frame.isEmpty, node.role.needsSize,
               clip.intersects(node.frame.insetBy(dx: -0.5, dy: -0.5)) {
                findings.append(Finding(severity: .warning, kind: .zeroSize, path: path,
                                        message: "Visible content has zero width or height.", frame: node.frame))
            }
            if active, !node.frame.intersection(clip).isEmpty {
                if node.role == .text && node.isTruncated {
                    findings.append(Finding(severity: .info, kind: .truncatedText, path: path,
                                            message: "Label exceeds its width. Check whether truncation is intended.", frame: node.frame))
                }
                if node.role == .control || node.role == .editable,
                   [node.accessibilityLabel, node.title].allSatisfy({ ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    findings.append(Finding(severity: .warning, kind: .missingAccessibilityLabel, path: path,
                                            message: "Control has no accessible label or title.", frame: node.frame))
                }
            }

            // A scroll document can be much larger than its viewport. Only
            // siblings inside that viewport can overlap on screen.
            let viewport = !active ? .null : node.role == .scroll ? clip.intersection(node.frame) : clip
            let checkBounds = active && node.role != .scroll && (node.frame.isEmpty || node.frame.intersects(clip))
            var siblings: [(path: String, frame: CGRect)] = []
            for (index, child) in node.children.enumerated() {
                let childPath = "\(path)/children/\(index)"
                let frame = (child.textFrame ?? child.frame).intersection(viewport)
                if active, !child.isHidden, !child.frame.isEmpty, child.role != .decoration {
                    if checkBounds, !node.frame.insetBy(dx: -tolerance, dy: -tolerance).contains(child.frame) {
                        findings.append(Finding(severity: .warning, kind: .outOfBounds, path: childPath,
                                                message: "Extends beyond \(path).", frame: child.frame))
                    }
                    if !frame.isEmpty, child.role.checksOverlap {
                        for other in siblings {
                            let overlap = frame.intersection(other.frame)
                            if overlap.width > tolerance && overlap.height > tolerance {
                                findings.append(Finding(severity: .warning, kind: .siblingOverlap, path: childPath,
                                                        message: "Overlaps \(other.path).", frame: overlap))
                            }
                        }
                        siblings.append((childPath, frame))
                    }
                }
                visit(child, path: childPath, clip: viewport)
            }
        }
        visit(root, path: "/tree", clip: root.frame.isEmpty ? .infinite : root.frame)
        return (count, findings)
    }
}

public struct InspectReport: Codable, Equatable, Sendable {
    public let fixture: Bool
    public let mode: InspectOptions.Mode
    public let query: String
    public let pane: String?
    public let appearance: InspectOptions.Appearance
    public let windowSize: CGSize
    public let nodeCount: Int
    public let findings: [LayoutAudit.Finding]
    public let tree: ViewNode
    public let screenshotPath: String?

    public init(options: InspectOptions, tree: ViewNode, screenshotPath: String?) {
        fixture = true
        mode = options.mode
        query = options.query
        pane = options.pane
        appearance = options.appearance
        windowSize = tree.frame.size
        self.tree = tree
        self.screenshotPath = screenshotPath
        (nodeCount, findings) = LayoutAudit.inspect(tree)
    }
}
