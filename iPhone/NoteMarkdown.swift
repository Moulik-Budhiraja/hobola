import SwiftUI

/// The note writer's Markdown, as the Mac shows it: headings, `-` bullets
/// nested by indent, and paragraphs, with inline bold, italics, code and
/// links. `resolve` writes out handles like `@S2` before each line is parsed.
/// Links written from the website's root, as links between notes are, get
/// its address.
struct NoteMarkdown: View {
    let markdown: String
    let resolve: (String) -> String

    private enum Block: Hashable {
        case heading(level: Int, text: String)
        case bullet(level: Int, text: String)
        case paragraph(String)
    }

    var body: some View {
        let blocks = Self.blocks(markdown)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(block)
                    .padding(.top, index == 0 ? 0 : spacing(before: block, after: blocks[index - 1]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(inline(text))
                .font(.system(size: level <= 2 ? 22 : level == 3 ? 19 : 17, weight: .semibold))
        case .bullet(let level, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(level == 0 ? "•" : "◦")
                    .foregroundStyle(.tertiary)
                Text(inline(text))
            }
            .font(Theme.noteBody)
            .lineSpacing(5)
            .padding(.leading, CGFloat(level) * 20)
        case .paragraph(let text):
            Text(inline(text))
                .font(Theme.noteBody)
                .lineSpacing(5)
        }
    }

    private func spacing(before block: Block, after previous: Block) -> CGFloat {
        switch (block, previous) {
        case (.heading, _): 28
        case (.bullet, .heading): 6
        case (.bullet, _): 8
        case (.paragraph, .heading): 6
        case (.paragraph, _): 14
        }
    }

    private func inline(_ text: String) -> AttributedString {
        let text = resolve(text)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var parsed = (try? AttributedString(markdown: text, options: options, baseURL: NotesServer.baseURL))
            ?? AttributedString(text)
        for run in parsed.runs where run.link != nil {
            parsed[run.range].foregroundColor = Theme.live
        }
        return parsed
    }

    private static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
            } else if trimmed.hasPrefix("#") {
                flush()
                let level = trimmed.prefix { $0 == "#" }.count
                blocks.append(.heading(level: level, text: trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
            } else if let marker = ["- ", "* ", "+ "].first(where: { trimmed.hasPrefix($0) }) {
                flush()
                let spaces = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                blocks.append(.bullet(level: min(spaces / 2, 3), text: String(trimmed.dropFirst(marker.count))))
            } else {
                paragraph.append(trimmed)
            }
        }
        flush()
        return blocks
    }
}
