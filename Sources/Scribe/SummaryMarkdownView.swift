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

struct SummaryMarkdownView: View, Equatable {
    let markdown: String
    var fontSize: CGFloat = NSFont.systemFontSize

    var body: some View {
        SummaryMarkdownContent(markdown: markdown, fontSize: fontSize)
            .equatable()
    }
}

private struct SummaryMarkdownContent: View, Equatable {
    let markdown: String
    let fontSize: CGFloat

    var body: some View {
        let blocks = SummaryMarkdown.cachedBlocks(markdown)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block)
                    .padding(.top, index > 0 && isHeading(block) ? 8 : 0)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: SummaryMarkdown.Block) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text, font: .system(size: fontSize + (level <= 2 ? 4 : 2), weight: .semibold))
        case .paragraph(let text):
            inline(text)
        case .bullet(let indent, let text):
            listItem(indent: indent, marker: Text("•"), text: text)
        case .numbered(let indent, let marker, let text):
            listItem(indent: indent, marker: Text(marker).monospacedDigit(), text: text)
        case .task(let indent, let done, let text):
            listItem(indent: indent,
                     marker: Text(Image(systemName: done ? "checkmark.square" : "square")).foregroundStyle(.secondary),
                     text: text)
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
