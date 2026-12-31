import AppKit
import SkilliCore

/// Code's colors: one for each kind of `SyntaxHighlight`, light and dark.
/// Each keeps 4.5:1 on the plain light and dark backgrounds; marks and
/// plain code stay the system's label colors.
extension Theme {
    enum Syntax {
        /// nil: the text keeps the color it has.
        nonisolated static func color(_ kind: SyntaxHighlight.Kind) -> NSColor? {
            switch kind {
            case .keyword: keyword
            case .string: string
            case .comment: comment
            case .number: number
            case .type: type
            case .key: key
            case .punctuation: .secondaryLabelColor
            case .plain: nil
            }
        }

        private nonisolated static let keyword = adaptive(light: 0x9B2393, dark: 0xFF7AB2)
        private nonisolated static let string = adaptive(light: 0xB3261E, dark: 0xFF8A7A)
        private nonisolated static let comment = adaptive(light: 0x5D6C79, dark: 0x94A3B0)
        private nonisolated static let number = adaptive(light: 0x7A4E00, dark: 0xE3C878)
        private nonisolated static let type = adaptive(light: 0x1F6B66, dark: 0x7FDCCB)
        private nonisolated static let key = adaptive(light: 0x1F5FAF, dark: 0x8AB8FF)

        /// Resolved as it is drawn: the text follows the appearance
        /// without being colored again.
        private nonisolated static func adaptive(light: Int, dark: Int) -> NSColor {
            let (light, dark) = (rgb(light), rgb(dark))
            return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
        }

        private nonisolated static func rgb(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

extension NSMutableAttributedString {
    /// Colors code by its spans; `offset`: where the code's first
    /// character is in this text.
    func color(_ spans: [SyntaxHighlight.Span], offset: Int = 0) {
        for span in spans {
            guard let color = Theme.Syntax.color(span.kind) else { continue }
            addAttribute(.foregroundColor, value: color, range: NSRange(location: span.range.lowerBound + offset, length: span.range.count))
        }
    }
}
