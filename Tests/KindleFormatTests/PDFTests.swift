import AppKit
import CoreText
import Foundation
import PDFKit
import Testing
@testable import KindleFormat

private func line(_ text: String, x: Double = 50, to right: Double = 350, y: Double, size: Double = 10) -> PDFLayout.Line {
    PDFLayout.Line(text: text, x0: x, x1: right, y: y, size: size)
}

@Suite struct PDFLayoutTests {
    @Test func joinsLinesSplitsParagraphsAndDropsRunningHeads() {
        let pages = (1...4).map { number in
            PDFLayout.Page(height: 600, lines: [
                line("A Running Head \(number)", y: 30),
                line("The first paragraph runs over two lines and is con-", x: 62, y: 100),
                line("tinued here until it ends.", to: 200, y: 113),
                line("Another one starts with an indent and goes to the", x: 62, y: 126),
                line("bottom of the page without ending, because the", y: 139),
                line("\(number)", x: 195, to: 205, y: 580),
            ])
        } + [PDFLayout.Page(height: 600, lines: [line("sentence ends overleaf.", to: 180, y: 100)])]

        let text = PDFLayout.blocks(of: pages).map(\.text)
        #expect(!text.contains { $0.contains("Running Head") })
        #expect(!text.contains { $0.allSatisfy(\.isNumber) })
        #expect(text.first == "The first paragraph runs over two lines and is continued here until it ends.")
        #expect(text.last == "Another one starts with an indent and goes to the bottom of the page without ending, because the sentence ends overleaf.")
    }

    @Test func keepsRealHyphensAndSeparatesHeadingsAndNotes() {
        let page = PDFLayout.Page(height: 600, lines: [
            line("Chapter One", to: 150, y: 60, size: 18),
            line("A well-known fact, and it is well-known because a well-", y: 100),
            line("known author wrote it down and somebody read it and", y: 113),
            line("told everyone else about it.1", to: 200, y: 126),
            line("1 The author in question.", to: 180, y: 520, size: 7),
        ])
        let blocks = PDFLayout.blocks(of: [page])
        #expect(blocks.map(\.kind) == [.heading1, .paragraph, .note])
        #expect(blocks[1].text.contains("because a well-known author"))
    }

    @Test func stylesSurviveTheJoinAndAreEscaped() {
        let joined = PDFLayout.join("see \u{E000}The Per-\u{E001}", "\u{E000}fect Day\u{E001} & <more>", words: [:])
        #expect(PDFLayout.html(joined) == "see <i>The Perfect Day</i> &amp; &lt;more&gt;")
    }
}

/// Draws a small book with Core Text, so the whole path — PDFKit, layout, picture finder,
/// KF8 writer — runs on a PDF nobody holds the rights to.
private func makePDF(text: Bool = true) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "bookshelf-\(UUID().uuidString).pdf")
    var box = CGRect(x: 0, y: 0, width: 400, height: 600)
    let context = try #require(CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextTitle: "Old Title"] as CFDictionary))
    func draw(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat = 11, font: String = "Times-Roman") {
        let attributed = NSAttributedString(string: string, attributes: [.font: NSFont(name: font, size: size)!])
        context.textPosition = CGPoint(x: x, y: 600 - y)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }
    let bitmap = try #require(CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    bitmap.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    bitmap.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    let picture = try #require(bitmap.makeImage())

    for chapter in 1...3 {
        context.beginPDFPage(nil)
        if text {
            draw("Chapter Number \(["One", "Two", "Three"][chapter - 1])", x: 50, y: 60, size: 20)
            for row in 0..<12 {
                draw("Line \(row) of a paragraph that is set across the page in chapter \(chapter)", x: 50, y: 100 + CGFloat(row) * 14)
            }
            draw("ending in italics.", x: 50, y: 268, font: "Times-Italic")
            draw("\(chapter)", x: 198, y: 585)
        }
        context.draw(picture, in: CGRect(x: 120, y: 80, width: 160, height: 160))
        context.endPDFPage()
    }
    context.closePDF()
    return url
}

@Test func convertsAPDFWithChaptersAndPictures() throws {
    let url = try makePDF()
    defer { try? FileManager.default.removeItem(at: url) }
    let document = try PDFConverter.read(url)

    #expect(document.toc.map(\.title) == ["Chapter Number One", "Chapter Number Two", "Chapter Number Three"])
    #expect(document.sections.count == 3)
    #expect(document.resources.count == 4)  // the cover and one picture a page
    #expect(document.coverResourceIndex == 0)
    let first = try #require(document.sections.first?.xhtml)
    #expect(first.components(separatedBy: "<p").count == 2, "\(first)")
    #expect(first.contains("<i>ending in italics.</i>"), "\(first)")
    #expect(first.contains("<img"), "\(first)")

    let file = try KF8File(data: KF8Writer.write(document))
    let text = String(decoding: try file.rawText(), as: UTF8.self)
    #expect(text.contains("Line 11 of a paragraph"))
    #expect(try file.index(at: file.skeletonIndex).entries.count == 4)  // three chapters and the contents page the writer adds
}

@Test func refusesAScan() throws {
    let url = try makePDF(text: false)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: Converter.ConversionError.self) { try PDFConverter.read(url) }
}

/// The same promise on real books: calibre's own files, and whatever else is in the library.
/// Nothing but the headers may differ, or a reading position on the Kindle would drift.
@Test func patchingRealBooksChangesOnlyTheHeaders() throws {
    var edited = EbookMetadata(title: "Patched title with ľščťžýáí")
    edited.authors = ["First Author", "Second Author"]
    edited.comments = String(repeating: "A long description. ", count: 600)
    for url in corpusFiles(withExtension: "azw3") + corpusFiles(withExtension: "mobi") {
        let name = url.lastPathComponent
        let original = try Data(contentsOf: url)
        guard let patched = MOBIMetadataPatcher.patched(original, with: edited) else { continue }
        let read = try MOBIReader.metadata(of: patched, fallbackTitle: "")
        #expect(read.title == edited.title, "\(name)")
        #expect(read.authors == edited.authors, "\(name)")
        #expect(read.cover == (try MOBIReader.metadata(of: original, fallbackTitle: "")).cover, "\(name)")
        if let id = MOBIReader.kindleIdentity(of: original) {
            #expect(MOBIReader.kindleIdentity(of: patched) == id, "\(name)")
        }
        let before = try MOBIReader.recordOffsets(original) + [original.count]
        let after = try MOBIReader.recordOffsets(patched) + [patched.count]
        let changed = (0..<before.count - 1).filter {
            original.subdata(in: before[$0]..<before[$0 + 1]) != patched.subdata(in: after[$0]..<after[$0 + 1])
        }
        // Record 0, and the KF8 header of a file that holds both formats.
        #expect(changed.first == 0 && changed.count <= 2, "\(name): \(changed)")
        print("patched \(name): records changed \(changed) of \(before.count - 1)")
    }
}

@Test func patchingDetailsLeavesTheTextAlone() throws {
    var metadata = EbookMetadata(title: "Old")
    metadata.authors = ["Somebody"]
    metadata.asin = "device-id"
    var document = BookDocument(metadata: metadata)
    document.sections = [BookDocument.Section(
        path: "a", xhtml: "<html><body><p>\(String(repeating: "Čítanie ", count: 3_000))</p></body></html>"
    )]
    document.resources = [Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 7, count: 900))]
    document.coverResourceIndex = 0

    var edited = EbookMetadata(title: String(repeating: "A much longer title. ", count: 20) + "Jeseň")
    edited.authors = ["Jean Baudrillard", "Sheila Glaser"]
    edited.publisher = "Michigan"
    edited.comments = String(repeating: "x", count: 5_000)
    edited.asin = "library-id"

    for original in [KF8Writer.write(document), MOBIWriter.write(document)] {
        let patched = try #require(MOBIMetadataPatcher.patched(original, with: edited))
        let read = try MOBIReader.metadata(of: patched, fallbackTitle: "")
        #expect(read.title == edited.title)
        #expect(read.authors == edited.authors)
        #expect(read.publisher == "Michigan")
        #expect(read.cover == document.resources[0])
        #expect(MOBIReader.kindleIdentity(of: patched)?.asin == "device-id")

        let before = try MOBIReader.recordOffsets(original) + [original.count]
        let after = try MOBIReader.recordOffsets(patched) + [patched.count]
        #expect(before.count == after.count)
        for index in 1..<before.count - 1 {
            #expect(original[before[index]..<before[index + 1]] == patched[after[index]..<after[index + 1]])
        }
        // Doing it twice changes nothing, so an unchanged book is not written again.
        #expect(MOBIMetadataPatcher.patched(patched, with: edited) == patched)
    }
    #expect(MOBIMetadataPatcher.patched(Data("not a book".utf8), with: edited) == nil)
}
