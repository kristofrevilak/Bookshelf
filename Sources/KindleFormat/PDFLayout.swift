import Foundation

/// Turns positioned lines of text into paragraphs, headings and footnotes.
///
/// A PDF knows where each line sits and nothing about what it means, so a reflowable book has
/// to be inferred: which lines are running heads and page numbers, where a paragraph ends,
/// which hyphens belong to the typesetter. This file is that inference and nothing else — it
/// never touches PDFKit, so it can be tested with made-up lines.
///
/// The rules and thresholds were tuned against 22 real PDFs (novels, academic books, OCR'd
/// scans), counting paragraphs that start in lower case as the measure of a wrong split.
enum PDFLayout {
    struct Line {
        /// May carry `Mark` characters around italic and bold runs.
        var text: String
        var x0: Double
        var x1: Double
        /// Bottom edge, measured downwards from the top of the page.
        var y: Double
        var size: Double
        var isNote = false

        var plain: String { PDFLayout.plain(text) }
    }

    struct Figure {
        var top: Double
        var bottom: Double
        /// Index into the document's resources.
        var resource: Int
    }

    struct Page {
        var height: Double
        var lines: [Line]
        var figures: [Figure] = []
    }

    enum Kind: Equatable { case paragraph, heading1, heading2, note, image(Int) }

    struct Block: Equatable {
        var kind: Kind
        var text: String
        /// Zero-based page the block starts on.
        var page: Int
    }

    /// Private-use characters standing in for tags until the text is escaped. They survive
    /// joining and de-hyphenation, and collapse where a run continues over a line break.
    enum Mark {
        static let italicOn: Character = "\u{E000}", italicOff: Character = "\u{E001}"
        static let boldOn: Character = "\u{E002}", boldOff: Character = "\u{E003}"
        static let all: Set<Character> = [italicOn, italicOff, boldOn, boldOff]
    }

    static func plain(_ text: String) -> String { String(text.filter { !Mark.all.contains($0) }) }

    static func html(_ text: String) -> String {
        var result = text
        for joint in ["", " "] {
            result = result.replacingOccurrences(of: "\u{E003}\(joint)\u{E002}", with: joint)
            result = result.replacingOccurrences(of: "\u{E001}\(joint)\u{E000}", with: joint)
        }
        // Line ends are joined by now; any soft hyphen left is an invisible leftover.
        for (from, to) in [
            ("\u{AD}", ""),
            ("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"),
            ("\u{E000}", "<i>"), ("\u{E001}", "</i>"), ("\u{E002}", "<b>"), ("\u{E003}", "</b>"),
        ] {
            result = result.replacingOccurrences(of: from, with: to)
        }
        return result
    }

    // MARK: - Blocks

    static func blocks(of input: [Page]) -> [Block] {
        var pages = input
        removeRunningHeads(&pages)

        let body = normaliseSizes(&pages)
        guard body > 0 else {
            return pages.enumerated().flatMap { index, page in
                page.figures.map { Block(kind: .image($0.resource), text: "", page: index) }
            }
        }
        let leading = medianLeading(pages, body: body) ?? body * 1.3
        let words = wordCounts(pages)
        func similar(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 0.12 * body }

        var output: [Block] = []
        var current: Block?
        /// Footnotes and figures met in the middle of a paragraph wait here until it ends, so
        /// a sentence running over the page is not cut in half by them.
        var waiting: [Block] = []
        func flush() {
            if let current { output.append(current) }
            output.append(contentsOf: waiting)
            current = nil
            waiting = []
        }

        func extend(_ text: String) {
            guard var open = current else { return }
            open.text = join(open.text, text, words: words)
            current = open
        }

        var previous: Line?
        var previousPage = -1
        var previousColumn = (left: 0.0, right: 0.0)

        for (pageIndex, page) in pages.enumerated() {
            let lines = markNotes(page, body: body)
            var figures = page.figures.sorted { $0.top < $1.top }
            var lastNote: Line?

            for line in lines {
                while let figure = figures.first, figure.bottom <= line.y {
                    waiting.append(Block(kind: .image(figure.resource), text: "", page: pageIndex))
                    figures.removeFirst()
                }
                let text = collapse(line.text)
                let plainText = plain(text)
                guard let first = plainText.first else { continue }

                if line.isNote {
                    if let lastNote, line.y - lastNote.y < 1.6 * line.size, !startsNote(plainText),
                       let index = waiting.lastIndex(where: { $0.kind == .note }) {
                        waiting[index].text = join(waiting[index].text, text, words: words)
                    } else {
                        waiting.append(Block(kind: .note, text: text, page: pageIndex))
                    }
                    lastNote = line
                    continue
                }

                if line.size >= 1.15 * body, plainText.count < 140,
                   plainText.contains(where: { $0.isLetter || $0.isNumber }) {
                    let kind: Kind = line.size >= 1.45 * body ? .heading1 : .heading2
                    if current?.kind == kind, previousPage == pageIndex, let previous,
                       line.y - previous.y > 0, line.y - previous.y < 2.2 * line.size {
                        extend(text)
                    } else {
                        flush()
                        current = Block(kind: kind, text: text, page: pageIndex)
                    }
                    previous = line
                    previousPage = pageIndex
                    continue
                }

                let column = self.column(of: line, in: lines, tolerance: 0.12 * body)
                var breaks = true
                if let open = current, open.kind == .paragraph, let previous {
                    let sameColumn = previousPage == pageIndex && line.y > previous.y
                    let drop = line.y - previous.y
                    let indent = line.x0 - column.left
                    let sameSize = similar(line.size, previous.size)

                    // The line above stopped short: would this line's first word have fitted?
                    let characterWidth = (previous.x1 - previous.x0) / Double(max(1, previous.plain.count))
                    let firstWord = Double(plainText.prefix { $0 != " " }.count) * characterWidth
                    let slack = previousColumn.right - previous.x1
                    let columnWidth = previousColumn.right - previousColumn.left
                    let stoppedShort = slack > firstWord + 1.5 * characterWidth
                        && (endsSentence(plain(open.text)) || slack > 0.25 * columnWidth)

                    breaks = (sameColumn && drop > 1.45 * leading)
                        || !sameSize
                        || (indent > 0.7 * body && indent < 6 * body)
                        || stoppedShort

                    // Mid-sentence above and lower case below is one sentence whatever the
                    // geometry says, short of a clear change of size or a real gap.
                    if breaks, first.isLowercase, endsMidSentence(plain(open.text)),
                       !sameColumn || (sameSize && slack <= 0.25 * columnWidth && drop < 2.2 * leading) {
                        breaks = false
                    }
                }
                if breaks {
                    flush()
                    current = Block(kind: .paragraph, text: text, page: pageIndex)
                } else {
                    extend(text)
                }
                previous = line
                previousPage = pageIndex
                previousColumn = column
            }
            for figure in figures {
                waiting.append(Block(kind: .image(figure.resource), text: "", page: pageIndex))
            }
            if current == nil { flush() }
        }
        flush()
        return output
    }

    // MARK: - Running heads

    /// Drops page numbers, and lines at the top or bottom edge that recur — with digits
    /// ignored — on three pages or more.
    static func removeRunningHeads(_ pages: inout [Page]) {
        var counts: [String: Int] = [:]
        let candidates: [Set<Int>] = pages.map { page in
            let order = page.lines.indices.sorted { page.lines[$0].y < page.lines[$1].y }
            let top = order.prefix(3).filter { page.lines[$0].y < 0.15 * page.height }
            let bottom = order.suffix(3).filter { page.lines[$0].y > 0.85 * page.height }
            for key in Set((top + bottom).map { headKey(page.lines[$0].plain) }) { counts[key, default: 0] += 1 }
            return Set(top + bottom)
        }
        for index in pages.indices {
            pages[index].lines = pages[index].lines.enumerated().filter { offset, line in
                guard candidates[index].contains(offset) else { return true }
                return !isPageNumber(line.plain) && counts[headKey(line.plain), default: 0] < 3
            }.map(\.element)
        }
    }

    static func headKey(_ text: String) -> String {
        var key = ""
        for character in text.lowercased() where !character.isWhitespace {
            if character.isNumber {
                if key.last != "#" { key.append("#") }
            } else {
                key.append(character)
            }
        }
        return key
    }

    static func isPageNumber(_ text: String) -> Bool {
        let core = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !core.isEmpty, core.count <= 7 else { return false }
        return core.allSatisfy(\.isNumber) || core.allSatisfy { "ivxlc".contains($0) }
    }

    // MARK: - Sizes and spacing

    /// The body text size, by characters set in it. OCR gives every line a slightly different
    /// size, which would read as a book full of headings; when more than one character in
    /// twenty sits in long "headings", sizes near the body's are flattened to it.
    private static func normaliseSizes(_ pages: inout [Page]) -> Double {
        var weight: [Double: Int] = [:]
        for line in pages.flatMap(\.lines) { weight[(line.size * 2).rounded() / 2, default: 0] += line.text.count }
        guard let body = weight.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return 0 }

        let total = weight.values.reduce(0, +)
        let large = pages.flatMap(\.lines)
            .filter { $0.size >= 1.15 * body && $0.text.count > 25 }
            .reduce(0) { $0 + $1.text.count }
        if Double(large) > 0.05 * Double(total) {
            for page in pages.indices {
                for line in pages[page].lines.indices {
                    let size = pages[page].lines[line].size
                    if size > 0.6 * body, size < 1.7 * body { pages[page].lines[line].size = body }
                }
            }
        }
        return body
    }

    private static func medianLeading(_ pages: [Page], body: Double) -> Double? {
        var gaps: [Double] = []
        for page in pages {
            for (above, below) in zip(page.lines, page.lines.dropFirst())
            where abs(above.size - body) <= 0.12 * body && abs(below.size - body) <= 0.12 * body {
                let gap = below.y - above.y
                if gap > 0.3 * body, gap < 3 * body { gaps.append(gap) }
            }
        }
        guard !gaps.isEmpty else { return nil }
        return gaps.sorted()[gaps.count / 2]
    }

    /// Small lines closing the lower half of a page.
    private static func markNotes(_ page: Page, body: Double) -> [Line] {
        var lines = page.lines
        var start = lines.count
        while start > 0, lines[start - 1].size <= 0.88 * body, lines[start - 1].y > 0.5 * page.height { start -= 1 }
        guard start > 0 else { return lines }
        for index in start..<lines.count { lines[index].isNote = true }
        return lines
    }

    /// The margins of the text column a line sits in, from the page's lines that overlap it.
    private static func column(of line: Line, in lines: [Line], tolerance: Double) -> (left: Double, right: Double) {
        let middle = (line.x0 + line.x1) / 2
        let peers = lines.filter { $0.x0 < middle && middle < $0.x1 && abs($0.size - line.size) <= tolerance }
        guard !peers.isEmpty else { return (line.x0, line.x1) }
        var starts: [Double: Int] = [:]
        for peer in peers { starts[(peer.x0 / 2).rounded() * 2, default: 0] += 1 }
        let most = Double(starts.values.max() ?? 1)
        let left = starts.filter { Double($0.value) >= max(1, 0.6 * most) }.keys.min() ?? line.x0
        let rights = peers.map(\.x1).sorted()
        return (left, rights[Int(0.9 * Double(rights.count - 1))])
    }

    // MARK: - Text

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func endsSentence(_ text: String) -> Bool {
        let closing: Set<Character> = ["\"", "”", "’", "»", "'", ")", "]"]
        let trimmed = text.reversed().drop { $0.isNumber }.drop { closing.contains($0) }
        return trimmed.first.map { ".!?:;…".contains($0) } ?? false
    }

    private static func endsMidSentence(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last.isLowercase || ",-—\u{AD}\u{2010}".contains(last)
    }

    private static func startsNote(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        if "*†‡".contains(first) { return true }
        let digits = text.prefix { $0.isNumber }
        return !digits.isEmpty && digits.count <= 3 && text.dropFirst(digits.count).contains { $0.isLetter }
    }

    private static func wordCounts(_ pages: [Page]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for line in pages.flatMap(\.lines) {
            for word in line.plain.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") }) {
                counts[String(word), default: 0] += 1
            }
        }
        return counts
    }

    /// Joins two lines, taking out a hyphen the typesetter added. A real one ("well-known"
    /// broken after "well-") is kept when the book uses the hyphenated word more often.
    static func join(_ above: String, _ below: String, words: [String: Int]) -> String {
        let end = plain(above)
        let start = plain(below)
        guard let last = end.last, "-\u{AD}\u{2010}".contains(last),
              let first = start.first, first.isLowercase
        else { return "\(above) \(below)" }

        let head = String(end.dropLast().reversed().prefix { $0.isLetter }.reversed()).lowercased()
        let tail = String(start.prefix { $0.isLetter }).lowercased()
        guard !head.isEmpty else { return "\(above) \(below)" }
        if words["\(head)-\(tail)", default: 0] > words[head + tail, default: 0] { return above + below }
        var joined = above
        if let hyphen = joined.lastIndex(of: last) { joined.remove(at: hyphen) }
        return joined + below
    }
}
