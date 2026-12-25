import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit

/// Reads a PDF into a `BookDocument`: text through PDFKit, structure through `PDFLayout`,
/// pictures by rendering the part of the page they cover.
///
/// This is a reflow, so it suits books that are mostly text. A scan with no text layer has
/// nothing to reflow and is refused with `ConversionError.scannedPDF`; the sync then sends the
/// PDF itself.
enum PDFConverter {
    /// Fewer characters a page than this, on average, and there is no text layer to speak of.
    static let minimumCharactersPerPage = 100
    static let stylesheet = """
    p { margin: 0; text-indent: 1.2em; }
    h1 + p, h2 + p { text-indent: 0; }
    h1, h2 { margin: 1.4em 0 0.8em 0; line-height: 1.2; }
    p.note { font-size: 0.8em; margin: 0.6em 0; text-indent: 0; }
    div.figure { margin: 1em 0; text-align: center; }
    div.figure img { max-width: 100%; }
    """

    static func read(_ url: URL) throws -> BookDocument {
        guard let pdf = PDFDocument(url: url) else { throw Converter.ConversionError.unsupported("PDF") }
        guard !pdf.isLocked else { throw Converter.ConversionError.lockedPDF }
        let pageCount = pdf.pageCount
        guard pageCount > 0 else { throw Converter.ConversionError.emptyBook }

        // Cheap check first, so a scan is turned away before any layout work.
        let characters = (0..<pageCount).reduce(0) { $0 + (pdf.page(at: $1)?.numberOfCharacters ?? 0) }
        guard characters >= minimumCharactersPerPage * pageCount else {
            throw Converter.ConversionError.scannedPDF
        }

        var document = BookDocument(
            metadata: PDFReader.metadata(of: url)
                ?? EbookMetadata(title: url.deletingPathExtension().lastPathComponent)
        )
        if let first = pdf.page(at: 0), let cover = renderPage(first) {
            document.resources.append(cover)
            document.coverResourceIndex = 0
            document.metadata.cover = cover
        }

        var pages: [PDFLayout.Page] = []
        for index in 0..<pageCount {
            autoreleasepool {
                guard let page = pdf.page(at: index) else {
                    pages.append(PDFLayout.Page(height: 1, lines: []))
                    return
                }
                pages.append(read(page, isCover: index == 0, into: &document))
            }
        }
        useLineHeightsIfSizesAreMissing(&pages)

        let blocks = PDFLayout.blocks(of: pages)
        guard blocks.contains(where: { !$0.text.isEmpty }) else { throw Converter.ConversionError.emptyBook }
        assemble(blocks, outline: outline(of: pdf), into: &document)
        return document
    }

    // MARK: - One page

    private static func read(_ page: PDFPage, isCover: Bool, into document: inout BookDocument) -> PDFLayout.Page {
        let box = page.bounds(for: .cropBox)
        var lines = page.rotation == 0 || page.numberOfCharacters > 0 ? textLines(of: page, box: box) : []
        let characters = lines.reduce(0) { $0 + $1.plain.count }
        let pageArea = Double(box.width * box.height)
        let rects = page.rotation == 0 ? pictureRects(of: page, box: box) : []
        let covered = rects.map { Double($0.width * $0.height) }.max() ?? 0

        var result = PDFLayout.Page(height: Double(box.height), lines: lines)

        // A plate, a title page set as artwork, a scanned page among typed ones: keep the page.
        if characters < 80, characters == 0 || covered > 0.3 * pageArea {
            // The first page is already the cover image.
            if !isCover, !isBlank(page), let image = renderPage(page) {
                document.resources.append(image)
                result.figures = [PDFLayout.Figure(
                    top: 0, bottom: Double(box.height), resource: document.resources.count - 1
                )]
            }
            result.lines = []
            return result
        }

        for rect in rects {
            guard rect.width >= 50, rect.height >= 50 else { continue }
            let area = Double(rect.width * rect.height)
            guard area >= 0.025 * pageArea else { continue }

            let top = Double(box.maxY - rect.maxY)
            let bottom = Double(box.maxY - rect.minY)
            let left = Double(rect.minX - box.minX)
            let right = Double(rect.maxX - box.minX)
            func isInside(_ line: PDFLayout.Line) -> Bool {
                let x = (line.x0 + line.x1) / 2
                let y = line.y - line.size / 2
                return x > left && x < right && y > top && y < bottom
            }
            // A picture behind most of the text is a background or the scan under an OCR layer.
            let inside = lines.filter(isInside)
            if inside.count > 3, inside.count * 2 > lines.count { continue }
            guard let image = render(page, rect: rect) else { continue }

            document.resources.append(image)
            result.figures.append(PDFLayout.Figure(top: top, bottom: bottom, resource: document.resources.count - 1))
            lines.removeAll(where: isInside)
        }
        result.lines = lines
        return result
    }

    private static func textLines(of page: PDFPage, box: CGRect) -> [PDFLayout.Line] {
        guard let selection = page.selection(for: box) else { return [] }
        var lines: [PDFLayout.Line] = []
        for part in selection.selectionsByLine() {
            let bounds = part.bounds(for: page)
            guard let styled = part.attributedString, bounds.width > 0, bounds.height > 0 else { continue }
            let (text, size) = markUp(styled)
            guard PDFLayout.plain(text).contains(where: { !$0.isWhitespace }) else { continue }
            lines.append(PDFLayout.Line(
                text: text,
                x0: Double(bounds.minX - box.minX),
                x1: Double(bounds.maxX - box.minX),
                y: Double(box.maxY - bounds.minY),
                size: size > 0 ? size : Double(bounds.height)
            ))
        }
        return lines
    }

    /// The line's text with italic and bold runs marked, and the size most of it is set in.
    private static func markUp(_ styled: NSAttributedString) -> (String, Double) {
        var text = ""
        var sizes: [Double: Int] = [:]
        styled.enumerateAttribute(.font, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
            var run = (styled.string as NSString).substring(with: range)
            for (ligature, letters) in [("ﬀ", "ff"), ("ﬁ", "fi"), ("ﬂ", "fl"), ("ﬃ", "ffi"), ("ﬄ", "ffl")] {
                run = run.replacingOccurrences(of: ligature, with: letters)
            }
            // XML 1.0 has no place for control characters, and some PDFs are full of them.
            run = String(String.UnicodeScalarView(run.unicodeScalars.map {
                $0.value < 0x20 || $0.value == 0xFFFC || (0xE000...0xE003).contains($0.value) ? " " : $0
            }))
            guard let font = value as? NSFont, run.contains(where: { !$0.isWhitespace }) else {
                text += run
                return
            }
            sizes[Double(font.pointSize), default: 0] += range.length
            let traits = font.fontDescriptor.symbolicTraits
            if traits.contains(.italic) { run = "\(PDFLayout.Mark.italicOn)\(run)\(PDFLayout.Mark.italicOff)" }
            if traits.contains(.bold) { run = "\(PDFLayout.Mark.boldOn)\(run)\(PDFLayout.Mark.boldOff)" }
            text += run
        }
        return (text, sizes.max { $0.value < $1.value }?.key ?? 0)
    }

    /// Some producers set type at size 1 and scale it with the text matrix. The size then says
    /// nothing, and the height of the line stands in for it.
    private static func useLineHeightsIfSizesAreMissing(_ pages: inout [PDFLayout.Page]) {
        let lines = pages.flatMap(\.lines)
        guard lines.count(where: { $0.size < 4 }) * 2 > lines.count else { return }
        for page in pages.indices {
            let gaps = zip(pages[page].lines, pages[page].lines.dropFirst()).map { $1.y - $0.y }.filter { $0 > 4 }.sorted()
            let size = gaps.isEmpty ? 10 : min(max(gaps[gaps.count / 2] / 1.25, 6), 16)
            for line in pages[page].lines.indices { pages[page].lines[line].size = size }
        }
    }

    // MARK: - Pictures

    private static func pictureRects(of page: PDFPage, box: CGRect) -> [CGRect] {
        guard let reference = page.pageRef else { return [] }
        var rects = PDFPictureFinder.rects(in: reference)
            .map { $0.intersection(box) }
            .filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        // Pictures are often stored in strips; put touching pieces back together.
        var merged = rects.count < 2_000
        while merged {
            merged = false
            search: for i in rects.indices {
                for j in rects.indices where j > i && rects[i].insetBy(dx: -3, dy: -3).intersects(rects[j]) {
                    rects[i] = rects[i].union(rects[j])
                    rects.remove(at: j)
                    merged = true
                    break search
                }
            }
        }
        return rects
    }

    private static func renderPage(_ page: PDFPage) -> Data? {
        guard let reference = page.pageRef else { return nil }
        let box = page.bounds(for: .cropBox)
        let turned = page.rotation % 180 != 0
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        return bitmap(size: size, longSide: 1_400) { context, target in
            context.concatenate(reference.getDrawingTransform(
                .cropBox, rect: target, rotate: 0, preserveAspectRatio: true
            ))
            context.drawPDFPage(reference)
        }.flatMap(jpeg)
    }

    private static func render(_ page: PDFPage, rect: CGRect) -> Data? {
        guard let reference = page.pageRef else { return nil }
        return bitmap(size: rect.size, longSide: 1_200) { context, target in
            context.scaleBy(x: target.width / rect.width, y: target.height / rect.height)
            context.translateBy(x: -rect.minX, y: -rect.minY)
            context.drawPDFPage(reference)
        }.flatMap(jpeg)
    }

    /// `getDrawingTransform` never enlarges, so the page is drawn at its own size into a
    /// scaled context.
    private static func bitmap(size: CGSize, longSide: CGFloat, draw: (CGContext, CGRect) -> Void) -> CGImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let scale = min(longSide / max(size.width, size.height), 4)
        let width = max(1, Int(size.width * scale)), height = max(1, Int(size.height * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        draw(context, CGRect(origin: .zero, size: size))
        return context.makeImage()
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func isBlank(_ page: PDFPage) -> Bool {
        guard let reference = page.pageRef else { return true }
        let image = bitmap(size: page.bounds(for: .cropBox).size, longSide: 120) { context, target in
            context.concatenate(reference.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(reference)
        }
        guard let image, let data = image.dataProvider?.data as Data? else { return false }
        var darkest: UInt8 = 255
        for row in 0..<image.height {
            for column in 0..<image.width {
                darkest = min(darkest, data[data.startIndex + row * image.bytesPerRow + column * 4 + 1])
            }
        }
        return darkest > 235
    }

    // MARK: - Chapters

    struct Entry {
        var title: String
        var page: Int
        var depth: Int
    }

    private static func outline(of pdf: PDFDocument) -> [Entry] {
        guard let root = pdf.outlineRoot else { return [] }
        var entries: [Entry] = []
        func visit(_ node: PDFOutline, depth: Int) {
            for index in 0..<node.numberOfChildren {
                guard let child = node.child(at: index) else { continue }
                let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
                if let page = destination?.page, let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty {
                    entries.append(Entry(title: label, page: pdf.index(for: page), depth: depth))
                }
                if depth < 2 { visit(child, depth: depth + 1) }
            }
        }
        visit(root, depth: 0)
        return entries
    }

    /// Lays the blocks out as one section per chapter. Chapters come from the PDF's own
    /// outline; without one, from the headings, if there is a believable number of them.
    static func assemble(_ blocks: [PDFLayout.Block], outline: [Entry], into document: inout BookDocument) {
        var entries: [(title: String, block: Int, depth: Int)] = []
        if outline.count > 1 {
            for entry in outline {
                let key = PDFLayout.headKey(entry.title)
                let named = blocks.firstIndex {
                    $0.page == entry.page && !$0.text.isEmpty && $0.text.count < 200
                        && (PDFLayout.headKey(PDFLayout.plain($0.text)).contains(key)
                            || key.contains(PDFLayout.headKey(PDFLayout.plain($0.text))))
                }
                guard let block = named ?? blocks.firstIndex(where: { $0.page >= entry.page }) else { continue }
                // The index is written in reading order; a destination that goes backwards is
                // left out rather than allowed to scramble it.
                if let last = entries.last, block < last.block { continue }
                let depth = min(entry.depth, (entries.last?.depth ?? -1) + 1)
                entries.append((entry.title, block, depth))
            }
        } else {
            for kind in [PDFLayout.Kind.heading1, .heading2] where entries.isEmpty {
                let headings = blocks.indices.filter {
                    blocks[$0].kind == kind && PDFLayout.plain(blocks[$0].text).count(where: \.isLetter) >= 3
                }
                if (2...100).contains(headings.count) {
                    entries = headings.map { (PDFLayout.plain(blocks[$0].text), $0, 0) }
                }
            }
        }

        document.stylesheets = [stylesheet]
        let starts = Set(entries.filter { $0.depth == 0 }.map(\.block))
        let targets = Set(entries.map(\.block))
        var sectionOfBlock: [Int: Int] = [:]
        var body = ""
        var resources: [String: Int] = [:]
        func close() {
            guard !body.isEmpty else { return }
            document.sections.append(BookDocument.Section(
                path: "section-\(document.sections.count).xhtml",
                xhtml: "<html><body>\(body)</body></html>",
                resources: resources,
                stylesheets: [0]
            ))
            body = ""
            resources = [:]
        }

        for (index, block) in blocks.enumerated() {
            if starts.contains(index) { close() }
            sectionOfBlock[index] = document.sections.count
            let id = targets.contains(index) ? " id=\"b\(index)\"" : ""
            let html = PDFLayout.html(block.text)
            switch block.kind {
            case .paragraph: body += "<p\(id)>\(html)</p>\n"
            case .heading1: body += "<h1\(id)>\(html)</h1>\n"
            case .heading2: body += "<h2\(id)>\(html)</h2>\n"
            case .note: body += "<p class=\"note\"\(id)>\(html)</p>\n"
            case .image(let resource):
                let name = "image-\(resource).jpg"
                resources[name] = resource
                body += "<div class=\"figure\"\(id)><img src=\"\(name)\"/></div>\n"
            }
        }
        close()
        document.toc = entries.compactMap { entry in
            sectionOfBlock[entry.block].map {
                BookDocument.TOCEntry(title: entry.title, sectionIndex: $0, anchor: "b\(entry.block)", depth: entry.depth)
            }
        }
    }
}

/// Walks a page's drawing operators for the rectangles images are drawn into. PDFKit has no
/// API for this; Core Graphics' content scanner does it with four operators: `q`/`Q` save and
/// restore the transform, `cm` changes it, and `Do` draws an image into the unit square — or a
/// form, which is a page within the page and is walked the same way.
private final class PDFPictureFinder {
    private var transform = CGAffineTransform.identity
    private var saved: [CGAffineTransform] = []
    private var found: [CGRect] = []
    private var depth = 0

    static func rects(in page: CGPDFPage) -> [CGRect] {
        let finder = PDFPictureFinder()
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        finder.scan(stream)
        return finder.found
    }

    private func scan(_ stream: CGPDFContentStreamRef) {
        guard let table = CGPDFOperatorTableCreate() else { return }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let finder = PDFPictureFinder.from(info)
            finder.saved.append(finder.transform)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let finder = PDFPictureFinder.from(info)
            if let last = finder.saved.popLast() { finder.transform = last }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            var values = [CGPDFReal](repeating: 0, count: 6)
            for index in (0..<6).reversed() {
                guard CGPDFScannerPopNumber(scanner, &values[index]) else { return }
            }
            let finder = PDFPictureFinder.from(info)
            finder.transform = CGAffineTransform(
                a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5]
            ).concatenating(finder.transform)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name else { return }
            PDFPictureFinder.from(info).draw(name, from: CGPDFScannerGetContentStream(scanner))
        }
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(self).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        CGPDFScannerScan(scanner)
    }

    private static func from(_ info: UnsafeMutableRawPointer?) -> PDFPictureFinder {
        Unmanaged<PDFPictureFinder>.fromOpaque(info!).takeUnretainedValue()
    }

    private func draw(_ name: UnsafePointer<CChar>, from stream: CGPDFContentStreamRef) {
        guard let object = CGPDFContentStreamGetResource(stream, "XObject", name) else { return }
        var value: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &value), let value,
              let dictionary = CGPDFStreamGetDictionary(value)
        else { return }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype else { return }

        switch String(cString: subtype) {
        case "Image":
            found.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(transform))
        case "Form":
            var resources: CGPDFDictionaryRef?
            guard depth < 6, CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources
            else { return }
            let before = (transform, saved)
            var matrix: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dictionary, "Matrix", &matrix), let matrix, CGPDFArrayGetCount(matrix) == 6 {
                var values = [CGPDFReal](repeating: 0, count: 6)
                for index in 0..<6 { _ = CGPDFArrayGetNumber(matrix, index, &values[index]) }
                transform = CGAffineTransform(
                    a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5]
                ).concatenating(transform)
            }
            depth += 1
            let form = CGPDFContentStreamCreateWithStream(value, resources, stream)
            scan(form)
            CGPDFContentStreamRelease(form)
            depth -= 1
            (transform, saved) = before
        default:
            break
        }
    }
}
