import AppKit
import SwiftUI

/// The block-level Markdown that summaries use. SwiftUI's `Text` only renders
/// inline styles, so headings and lists are split out here.
enum SummaryMarkdown {
    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullet(indent: Int, text: String)
        case numbered(indent: Int, marker: String, text: String)
        case task(indent: Int, done: Bool, text: String)
        case blockquote(String)
        case horizontalRule
    }

    static func togglingTask(in markdown: String, block: Int) -> String? {
        let parsed = cachedBlocks(markdown)
        guard parsed.indices.contains(block), case .task = parsed[block] else { return nil }
        let tasks = parsed.indices.filter { if case .task = parsed[$0] { return true }; return false }
        let matches = markdown.matches(of: #/(?m)^[ \t]*[-*+][ \t]+\[([ xX])\]/#)
        guard matches.count == tasks.count, let index = tasks.firstIndex(of: block) else { return nil }
        let mark = matches[index].1
        return markdown.replacingCharacters(in: mark.startIndex..<mark.endIndex, with: mark == " " ? "x" : " ")
    }

    static func citation(_ text: String, times: [String: TimeInterval]) -> (time: TimeInterval, body: String)? {
        guard let match = text.wholeMatch(of: #/\[([0-9:]+)\]\s+(.+)/#),
              let time = times[String(match.1)] else { return nil }
        return (time, String(match.2))
    }

    private final class CachedBlocks: NSObject {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }

    private static let blockCache: NSCache<NSString, CachedBlocks> = {
        let cache = NSCache<NSString, CachedBlocks>()
        cache.countLimit = 64
        return cache
    }()

    static func cachedBlocks(_ markdown: String) -> [Block] {
        let key = markdown as NSString
        if let cached = blockCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = blocks(markdown)
        blockCache.setObject(CachedBlocks(parsed), forKey: key)
        return parsed
    }

    static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var quote: [String] = []
        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        func flushQuote() {
            if !quote.isEmpty { blocks.append(.blockquote(quote.joined(separator: " "))) }
            quote = []
        }
        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }
                .reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
            if line.isEmpty {
                flushParagraph()
                flushQuote()
            } else if let match = line.wholeMatch(of: #/>\s*(.*)/#) {
                flushParagraph()
                let text = String(match.1).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    quote.append(text)
                } else {
                    flushQuote()
                }
            } else if line.wholeMatch(of: #/([-*_])(?:\s*\1){2,}/#) != nil {
                flushParagraph()
                flushQuote()
                blocks.append(.horizontalRule)
            } else if let match = line.wholeMatch(of: #/(#{1,6})\s+(.+?)\s*#*/#) {
                flushParagraph()
                flushQuote()
                blocks.append(.heading(level: match.1.count, text: String(match.2)))
            } else if let match = line.wholeMatch(of: #/[-*+]\s+\[([ xX])\]\s*(.*)/#) {
                flushParagraph()
                flushQuote()
                blocks.append(.task(indent: indent, done: match.1 != " ", text: String(match.2)))
            } else if let match = line.wholeMatch(of: #/[-*+]\s+(.+)/#) {
                flushParagraph()
                flushQuote()
                blocks.append(.bullet(indent: indent, text: String(match.1)))
            } else if let match = line.wholeMatch(of: #/(\d+[.)])\s+(.+)/#) {
                flushParagraph()
                flushQuote()
                blocks.append(.numbered(indent: indent, marker: String(match.1), text: String(match.2)))
            } else {
                flushQuote()
                paragraph.append(line)
            }
        }
        flushParagraph()
        flushQuote()
        return blocks
    }
}

struct SummaryActions {
    let seek: (TimeInterval) -> Void
    let toggle: ((Int) -> Void)?
}

extension EnvironmentValues {
    @Entry var summaryActions: SummaryActions?
}

struct SummaryMarkdownView: View, Equatable {
    let markdown: String
    var fontSize: CGFloat = NSFont.systemFontSize
    var times: [String: TimeInterval] = [:]

    var body: some View {
        SummaryMarkdownContent(markdown: markdown, fontSize: fontSize, times: times)
            .equatable()
    }
}

private struct SummaryMarkdownContent: View, Equatable {
    let markdown: String
    let fontSize: CGFloat
    let times: [String: TimeInterval]

    var body: some View {
        let blocks = SummaryMarkdown.cachedBlocks(markdown)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                if index != 0 || block != .heading(level: 2, text: "Summary") || blocks.count == 1 {
                    blockView(block, index: index)
                        .padding(.top, index > 0 && isHeading(block) ? 12 : 0)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: SummaryMarkdown.Block, index: Int) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text, font: .system(size: fontSize + (level <= 2 ? 1 : 0), weight: .semibold))
        case .paragraph(let text):
            inline(text)
        case .bullet(let indent, let text):
            if let citation = SummaryMarkdown.citation(text, times: times) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    SummaryTimeButton(time: citation.time)
                    inline(citation.body)
                }
            } else {
                listItem(indent: indent, marker: Text("•"), text: text)
            }
        case .numbered(let indent, let marker, let text):
            listItem(indent: indent, marker: Text(marker).monospacedDigit(), text: text)
        case .task(let indent, let done, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SummaryCheckmark(index: index, done: done, text: text)
                inline(text).strikethrough(done)
            }
            .padding(.leading, CGFloat(indent) * 18)
        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                inline(text)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .horizontalRule:
            Divider()
                .padding(.vertical, 4)
        }
    }

    private func listItem(indent: Int, marker: Text, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker.font(.system(size: fontSize))
            inline(text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indent) * 18)
    }

    private func inline(_ text: String, font: Font? = nil) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let attributed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        return Text(attributed).font(font ?? .system(size: fontSize))
    }

    private func isHeading(_ block: SummaryMarkdown.Block) -> Bool {
        if case .heading = block { return true }
        return false
    }
}

private struct SummaryTimeButton: View {
    @Environment(\.summaryActions) private var actions
    let time: TimeInterval

    var body: some View {
        Button { actions?.seek(time) } label: {
            Label(time.clockString, systemImage: "play.fill")
                .font(.caption.monospacedDigit().weight(.semibold))
        }
        .buttonStyle(.link)
        .fixedSize()
        .help("Jump to this point in the transcript")
    }
}

private struct SummaryCheckmark: View {
    @Environment(\.summaryActions) private var actions
    let index: Int
    let done: Bool
    let text: String

    var body: some View {
        Button { actions?.toggle?(index) } label: {
            Image(systemName: done ? "checkmark.square.fill" : "square")
                .foregroundStyle(done ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .disabled(actions?.toggle == nil)
        .accessibilityLabel(text)
        .accessibilityValue(done ? "Completed" : "Incomplete")
        .help(done ? "Mark incomplete" : "Mark complete")
    }
}
