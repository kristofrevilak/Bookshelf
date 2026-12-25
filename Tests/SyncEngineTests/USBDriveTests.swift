import CalibreLibrary
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KindleFormat
@testable import SyncEngine

// A Kindle mounted as a drive is a folder, so — unlike the MTP path — the whole sync can be
// exercised end to end on any Mac: a temp folder laid out like the Kindle 10th generation's
// volume stands in for the device.

/// documents/, system/thumbnails/ and system/version.txt, as the firmware lays them out.
private func makeKindleVolume(thumbnails: Bool = true) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "kindle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appending(path: "documents"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appending(path: "system"), withIntermediateDirectories: true)
    if thumbnails {
        try FileManager.default.createDirectory(
            at: root.appending(path: "system/thumbnails"), withIntermediateDirectories: true
        )
    }
    try "Kindle 5.18.1 (4567890123) built on Mon Jun 2 2025\n"
        .write(to: root.appending(path: "system/version.txt"), atomically: true, encoding: .utf8)
    return root
}

/// A real JPEG ImageIO can decode — the thumbnail path rejects anything else.
private func makeJPEG(width: Int = 200, height: Int = 300) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}

/// A small AZW3 written by Bookshelf's own KF8 writer, with an ASIN like the sync's conversion gives it.
private func makeAZW3(asin: String?, cover: Data? = nil, title: String = "Thumbnail Test", authors: [String] = ["Bookshelf"]) -> Data {
    var metadata = EbookMetadata(title: title)
    metadata.authors = authors
    metadata.asin = asin
    var document = BookDocument(metadata: metadata)
    document.sections.append(BookDocument.Section(
        path: "text.xhtml",
        xhtml: "<html><body><p>\(String(repeating: "Kindle ", count: 400))</p></body></html>"
    ))
    if let cover {
        document.resources.append(cover)
        document.coverResourceIndex = 0
    }
    return KF8Writer.write(document)
}

// MARK: - Guards and detection

@Test func recognisesAKindleVolumeByItsLayout() throws {
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(KindleVolume.isKindle(root))
    #expect(KindleVolume.firmware(at: root) == "5.18.1")

    // documents/ alone is not a Kindle — a USB stick can have one.
    let stick = FileManager.default.temporaryDirectory.appending(path: "stick-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: stick.appending(path: "documents"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: stick) }
    #expect(!KindleVolume.isKindle(stick))
}

@Test func refusesNamesThatLeaveDocumentsOrLookLikeFirmware() {
    for name in ["", ".", "..", "../escape.azw3", "a/b.azw3", "update.bin", "Update_Kindle.BIN", "x:y.azw3"] {
        #expect(throws: SyncError.self, "\(name)") { try KindleStorageGuard.checkDocumentName(name) }
    }
    #expect(throws: Never.self) { try KindleStorageGuard.checkDocumentName("Ремесло - Sergej Dovlatov.azw3") }

    #expect(KindleStorageGuard.isThumbnailName("thumbnail_8b2c5c8e-1e0f-4c1e-9e7a-0d2b9d4c1a11_EBOK_portrait.jpg"))
    #expect(KindleStorageGuard.isThumbnailName("thumbnail_B00TEST123_PDOC_portrait.jpg"))
    #expect(!KindleStorageGuard.isThumbnailName("thumbnail_../../etc_EBOK_portrait.jpg"))
    #expect(!KindleStorageGuard.isThumbnailName("update.bin"))
    #expect(!KindleStorageGuard.isThumbnailName("thumbnail_x_EBOK_portrait.jpg.bin"))
}

// MARK: - The storage

@Test func volumeStorageWritesListsAndDeletesInsideDocuments() throws {
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = try VolumeKindleStorage(root: root)
    let documents = root.appending(path: "documents")

    try storage.writeDocument(Array("book".utf8), named: "Book - Author.azw3", modified: Date(timeIntervalSince1970: 1_700_000_000))
    // What macOS and the Kindle leave lying around, none of which is a book.
    try Data().write(to: documents.appending(path: "._Book - Author.azw3"))
    try Data().write(to: documents.appending(path: ".DS_Store"))
    try FileManager.default.createDirectory(at: documents.appending(path: "Book - Author.sdr"), withIntermediateDirectories: true)

    let listed = try storage.documentsChildren()
    #expect(Set(listed.map(\.filename)) == ["Book - Author.azw3", "Book - Author.sdr"])
    let book = try #require(listed.first { $0.filename == "Book - Author.azw3" })
    #expect(book.size == 4)
    #expect(!book.isFolder)
    #expect(book.modified == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(try storage.readDocumentPrefix(named: "Book - Author.azw3", length: 2) == Array("bo".utf8))

    // Replacing keeps one file, and no temp file survives the rename.
    try storage.writeDocument(Array("book, again".utf8), named: "Book - Author.azw3", modified: Date())
    #expect(try storage.readDocument(named: "Book - Author.azw3") == Array("book, again".utf8))
    let raw = try FileManager.default.contentsOfDirectory(atPath: documents.path(percentEncoded: false))
    #expect(!raw.contains { $0.hasSuffix(VolumeKindleStorage.partialSuffix) })

    // Deleting a book takes its AppleDouble along and never touches the .sdr sidecar.
    try storage.deleteDocument(named: "Book - Author.azw3")
    try storage.deleteDocument(named: "Book - Author.sdr")
    let after = try FileManager.default.contentsOfDirectory(atPath: documents.path(percentEncoded: false))
    #expect(Set(after) == [".DS_Store", "Book - Author.sdr"])

    #expect(throws: SyncError.self) { try storage.writeDocument([1], named: "update.bin", modified: Date()) }
    #expect(throws: SyncError.self) { try storage.writeThumbnail([1], named: "../documents/x.jpg") }
}

@Test func thumbnailsNeedTheFirmwaresFolder() throws {
    let root = try makeKindleVolume(thumbnails: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = try VolumeKindleStorage(root: root)
    #expect(!storage.supportsThumbnails)
    #expect(try storage.thumbnailNames().isEmpty)
}

// MARK: - ASIN and thumbnails

@Test func writerStampsTheASINTheThumbnailIsNamedAfter() throws {
    let file = makeAZW3(asin: "8b2c5c8e-1e0f-4c1e-9e7a-0d2b9d4c1a11")
    let identity = try #require(MOBIReader.kindleIdentity(of: file))
    #expect(identity == MOBIReader.KindleIdentity(asin: "8b2c5c8e-1e0f-4c1e-9e7a-0d2b9d4c1a11", cdetype: "EBOK"))
    #expect(CoverThumbnail.filename(for: identity)
        == "thumbnail_8b2c5c8e-1e0f-4c1e-9e7a-0d2b9d4c1a11_EBOK_portrait.jpg")
    // Record 0 is at the start: the prefix the device path reads is enough.
    #expect(MOBIReader.kindleIdentity(of: file.prefix(SyncEngine.identityPrefixLength)) == identity)

    // No ASIN, no stable name, nothing to fix.
    #expect(MOBIReader.kindleIdentity(of: makeAZW3(asin: nil)) == nil)
}

@Test func thumbnailIsAJPEGAt330PixelsHigh() throws {
    let jpeg = try #require(CoverThumbnail.jpeg(from: try makeJPEG(width: 600, height: 900)))
    #expect(jpeg.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.height == CoverThumbnail.height)
    #expect(image.width == 220)
}

// MARK: - End to end

/// Library → USB-drive Kindle: the book lands in documents/, its cover in system/thumbnails/,
/// the manifest remembers both, a re-plan sees nothing to do, and a thumbnail the firmware
/// deletes comes back on the next connect.
@Test func syncsToAMountedKindleAndKeepsTheCover() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-e2e-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)

    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }

    let cover = try makeJPEG()
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let azw3 = temp.appending(path: "source.azw3")
    try makeAZW3(asin: "asin-e2e-0001", cover: cover).write(to: azw3)
    let book = try store.add(fileAt: azw3, metadata: NewBook(title: "Thumbnail Test", authors: ["Bookshelf"], cover: cover))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.conversionCache = ConversionCache(directory: temp.appending(path: "converted"))
    engine.thumbnailCache = ThumbnailCache(directory: temp.appending(path: "thumbnails"))

    let books = try store.books()
    let plan = try engine.plan(books: books, manifest: engine.loadManifest())
    #expect(plan.send.count == 1)
    #expect(plan.send.first?.conversion == nil)

    let manifest = try engine.execute(plan, manifest: engine.loadManifest())
    let entry = try #require(manifest.entries[book.uuid])
    let thumbnail = "thumbnail_asin-e2e-0001_EBOK_portrait.jpg"
    #expect(entry.thumbnail == thumbnail)

    let thumbnailURL = root.appending(path: "system/thumbnails/\(thumbnail)")
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "documents/\(entry.filename)").path(percentEncoded: false)))
    #expect(FileManager.default.fileExists(atPath: thumbnailURL.path(percentEncoded: false)))
    #expect(try engine.loadManifest().entries[book.uuid]?.thumbnail == thumbnail)

    let again = try engine.plan(books: books, manifest: engine.loadManifest())
    #expect(again.isEmpty)
    #expect(again.upToDate.count == 1)
    #expect(again.orphans.isEmpty)

    // The firmware deletes it; a connect puts it back without touching documents/.
    try FileManager.default.removeItem(at: thumbnailURL)
    let manifestBefore = try Data(contentsOf: root.appending(path: "documents/\(DeviceManifest.filename)"))
    let report = try engine.restoreThumbnails(for: books, recordNew: false)
    #expect(report.restored == 1)
    #expect(FileManager.default.fileExists(atPath: thumbnailURL.path(percentEncoded: false)))
    #expect(try Data(contentsOf: root.appending(path: "documents/\(DeviceManifest.filename)")) == manifestBefore)
}

/// Books already on the Kindle — calibre's, or sent before thumbnails existed — get one on the
/// next sync, named from the ASIN inside the file on the device.
@Test func backfillsThumbnailsForBooksAlreadyOnTheKindle() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-backfill-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }

    let cover = try makeJPEG()
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let azw3 = temp.appending(path: "source.azw3")
    try makeAZW3(asin: "asin-old-0002").write(to: azw3)
    let book = try store.add(fileAt: azw3, metadata: NewBook(title: "Old Book", authors: ["Bookshelf"], cover: cover))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.thumbnailCache = ThumbnailCache(directory: temp.appending(path: "thumbnails"))
    engine.writesThumbnails = false
    let books = try store.books()
    _ = try engine.execute(try engine.plan(books: books, manifest: engine.loadManifest()), manifest: engine.loadManifest())
    #expect(try engine.loadManifest().entries[book.uuid]?.thumbnail == nil)

    engine.writesThumbnails = true
    // A connect does not record anything new…
    #expect(try engine.restoreThumbnails(for: books, recordNew: false).total == 0)
    // …a sync does.
    let report = try engine.restoreThumbnails(for: books, recordNew: true)
    #expect(report.created == 1)
    #expect(try engine.loadManifest().entries[book.uuid]?.thumbnail == "thumbnail_asin-old-0002_EBOK_portrait.jpg")
    #expect(FileManager.default.fileExists(
        atPath: root.appending(path: "system/thumbnails/thumbnail_asin-old-0002_EBOK_portrait.jpg").path(percentEncoded: false)
    ))
}

// MARK: - calibre's layout

@Test func acceptsCalibresAuthorFoldersButNothingOutsideThem() {
    #expect(throws: Never.self) { try KindleStorageGuard.checkDocumentPath("Camus, Albert/Stranger, The - Albert Camus.azw3") }
    #expect(throws: Never.self) { try KindleStorageGuard.checkDocumentPath("Flat - Book.azw3") }
    for path in ["../x.azw3", "a/../b.azw3", "/abs.azw3", "a//b.azw3", "Book.sdr/x.azw3",
                 ".hidden/x.azw3", "a/b/c/d.azw3", "Author/update.bin"] {
        #expect(throws: SyncError.self, "\(path)") { try KindleStorageGuard.checkDocumentPath(path) }
    }
}

/// The Kindle 10th generation as calibre leaves it: books in author folders, most of them listed
/// in `metadata.calibre`, one only identifiable by the ASIN inside it, and Amazon's own content in
/// `Downloads/`. Every library book already there must be recognised — none sent twice — and the
/// one that is genuinely new must be the only send.
@Test func recognisesBooksCalibrePutInAuthorFolders() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-calibre-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let documents = root.appending(path: "documents")

    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    func addBook(_ title: String) throws -> Book {
        let file = temp.appending(path: "\(title).azw3")
        try makeAZW3(asin: nil).write(to: file)
        return try store.add(fileAt: file, metadata: NewBook(title: title, authors: ["Albert Camus"]))
    }
    let listed = try addBook("The Stranger")
    let unlisted = try addBook("The Fall")
    let new = try addBook("The Plague")

    // On the device, the way calibre writes them: author-sort folder, uuid as ASIN.
    let folder = documents.appending(path: "Camus, Albert")
    try FileManager.default.createDirectory(at: folder.appending(path: "Stranger, The - Albert Camus.sdr"), withIntermediateDirectories: true)
    let stranger = makeAZW3(asin: listed.uuid, title: "The Stranger", authors: ["Albert Camus"])
    try stranger.write(to: folder.appending(path: "Stranger, The - Albert Camus.azw3"))
    try makeAZW3(asin: unlisted.uuid, title: "The Fall", authors: ["Albert Camus"]).write(to: folder.appending(path: "Fall, The - Albert Camus.azw3"))
    try Data().write(to: folder.appending(path: "._Fall, The - Albert Camus.azw3"))
    // Amazon's own downloads: never listed, never matched, never written.
    try FileManager.default.createDirectory(at: documents.appending(path: "Downloads/Items01"), withIntermediateDirectories: true)
    try makeAZW3(asin: new.uuid).write(to: documents.appending(path: "Downloads/Items01/store.azw3"))

    // calibre records the library's last_modified at send time; unchanged since, so not stale.
    let sentStamp = ISO8601DateFormatter().string(from: listed.lastModified.addingTimeInterval(1))
    let calibreManifest = """
    [{"uuid": "\(listed.uuid)", "lpath": "documents/Camus, Albert/Stranger, The - Albert Camus.azw3",
      "size": \(stranger.count), "last_modified": "\(sentStamp)"},
     {"uuid": null, "lpath": "documents/My Clippings.txt", "size": 10}]
    """
    try calibreManifest.write(to: root.appending(path: "metadata.calibre"), atomically: true, encoding: .utf8)

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    let books = try store.books()

    let files = try engine.documentsChildren().filter { !$0.isFolder }.map(\.filename)
    #expect(Set(files) == ["Camus, Albert/Stranger, The - Albert Camus.azw3", "Camus, Albert/Fall, The - Albert Camus.azw3"])

    let manifest = try engine.reconciledManifest(books: books)
    #expect(manifest.entries[listed.uuid]?.filename == "Camus, Albert/Stranger, The - Albert Camus.azw3")
    #expect(manifest.entries[unlisted.uuid]?.filename == "Camus, Albert/Fall, The - Albert Camus.azw3")
    #expect(manifest.entries[new.uuid] == nil)

    let plan = try engine.plan(books: books, manifest: manifest)
    #expect(Set(plan.upToDate.map(\.uuid)) == [listed.uuid, unlisted.uuid])
    #expect(plan.send.map(\.book.uuid) == [new.uuid])
    #expect(plan.orphans.isEmpty)

    // The sync writes the new book flat and records all three; the next plan is empty.
    _ = try engine.execute(plan, manifest: manifest)
    let saved = try engine.loadManifest()
    #expect(saved.entries.count == 3)
    #expect(!(saved.entries[new.uuid]?.filename.contains("/") ?? true))
    #expect(try engine.plan(books: books, manifest: engine.reconciledManifest(books: books)).isEmpty)
    // Amazon's folder was left exactly as it was.
    #expect(try FileManager.default.contentsOfDirectory(atPath: documents.appending(path: "Downloads/Items01").path(percentEncoded: false)) == ["store.azw3"])

    // Removing a nested book takes its ._ companion and leaves the author folder and .sdr.
    try engine.device.deleteDocument(named: "Camus, Albert/Fall, The - Albert Camus.azw3")
    let left = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    #expect(Set(left) == ["Stranger, The - Albert Camus.azw3", "Stranger, The - Albert Camus.sdr"])
}

/// A book re-added to the library has a new uuid while the copy on the Kindle still carries the
/// old one as its ASIN. Title and author find it; a same-titled book by someone else does not.
@Test func matchesReAddedBooksByTitleAndAuthor() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-readded-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let documents = root.appending(path: "documents")

    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let epub = temp.appending(path: "x.epub")
    try Data("not really an epub".utf8).write(to: epub)
    let guide = try store.add(fileAt: epub, metadata: NewBook(
        title: "The Perfectionist's Guide to Losing Control: A Path to Peace and Power",
        authors: ["Katherine Morgan Schafler"]
    ))
    let stories = try store.add(fileAt: epub, metadata: NewBook(title: "Collected Stories", authors: ["Wiliam Faulkner"]))

    let folder = documents.appending(path: "Schafler, Morgan Katherine")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try makeAZW3(
        asin: "6fe6d290-136e-4534-ae9b-8e1ed1e40cba",
        title: "The Perfectionist’s Guide to Losing Control: A Path to Peace and Power",
        authors: ["Katherine Morgan Schafler"]
    ).write(to: folder.appending(path: "The perfectionist's guide to losing control.mobi"))
    // Same title, different author, old uuid: must stay unmatched.
    try makeAZW3(asin: "11111111-0000-0000-0000-000000000000", title: "Collected Stories", authors: ["Someone Else"])
        .write(to: documents.appending(path: "Collected Stories - Someone Else.azw3"))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    let manifest = try engine.reconciledManifest(books: try store.books())
    #expect(manifest.entries[guide.uuid]?.filename == "Schafler, Morgan Katherine/The perfectionist's guide to losing control.mobi")
    #expect(manifest.entries[stories.uuid] == nil)

    // The library has only an EPUB; the Kindle has calibre's MOBI. That copy is the book on
    // the device — it must count as up to date, not be "upgraded" to AZW3 over the user's
    // reading progress.
    try "".write(to: documents.appending(path: "My Clippings.txt"), atomically: true, encoding: .utf8)
    let books = try store.books()
    let plan = try engine.plan(books: books, manifest: manifest)
    // (Its title has a curly apostrophe where the library's is straight, so the library's
    // spelling is written into that same file; the book itself is not sent.)
    let update = try #require(plan.send.first { $0.book.uuid == guide.uuid })
    #expect(update.reason == .details)
    #expect(update.conversion == nil && update.replaces == nil)

    // What is left over is offered for cleanup, described from the file itself; the Kindle's
    // own clippings file never is.
    #expect(plan.orphans.map(\.filename) == ["Collected Stories - Someone Else.azw3"])
    #expect(plan.orphanDetails["Collected Stories - Someone Else.azw3"]?.authors == ["Someone Else"])

    // Deleting refuses anything that is not an orphan, and removes the orphan.
    let deleted = try engine.deleteOrphans(
        ["Collected Stories - Someone Else.azw3",
         "Schafler, Morgan Katherine/The perfectionist's guide to losing control.mobi",
         "My Clippings.txt"],
        books: books
    )
    #expect(deleted == 1)
    let remaining = try engine.documentsChildren().filter { !$0.isFolder }.map(\.filename)
    #expect(Set(remaining) == ["Schafler, Morgan Katherine/The perfectionist's guide to losing control.mobi", "My Clippings.txt"])

    #expect(SyncEngine.matchKey("Jeseň") == SyncEngine.matchKey("jesen"))
    #expect(SyncEngine.matchKey("The Perfectionist’s Guide") == SyncEngine.matchKey("the perfectionists guide"))
}

// MARK: - Format choice and dates

/// AZW3 as it is first; otherwise an EPUB converted, even when a MOBI or PDF is also there;
/// MOBI, PDF or TXT as they are only when there is nothing to convert.
@Test func prefersConvertingToAZW3OverSendingMOBIOrPDF() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-choice-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))

    func book(_ formats: String...) -> Book {
        Book(id: 1, uuid: "u", title: "T", sort: "T", authors: ["A"], authorSort: "A", path: "A/T (1)",
             formats: formats.map { BookFormat(format: $0, name: "T - A", size: 10) })
    }
    #expect(engine.sendChoice(for: book("AZW3", "EPUB", "PDF"))?.0.format == "AZW3")
    #expect(engine.sendChoice(for: book("AZW3", "EPUB"))?.1 == nil)
    #expect(engine.sendChoice(for: book("PDF", "EPUB"))?.0.format == "EPUB")
    #expect(engine.sendChoice(for: book("PDF", "EPUB"))?.1 == .azw3)
    #expect(engine.sendChoice(for: book("MOBI", "EPUB"))?.0.format == "EPUB")
    #expect(engine.sendChoice(for: book("MOBI"))?.0.format == "MOBI")
    #expect(engine.sendChoice(for: book("MOBI"))?.1 == nil)
    #expect(engine.sendChoice(for: book("DJVU")) == nil)
}

/// "On Kindle" for a book we sent is the send time; for calibre's copy, the file's date.
@Test func knowsWhenEachBookArrivedOnTheKindle() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-dates-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let documents = root.appending(path: "documents")

    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let source = temp.appending(path: "b.azw3")
    try makeAZW3(asin: nil, title: "Old", authors: ["A"]).write(to: source)
    let old = try store.add(fileAt: source, metadata: NewBook(title: "Old", authors: ["A"]))
    try makeAZW3(asin: nil, title: "New", authors: ["A"]).write(to: source)
    let new = try store.add(fileAt: source, metadata: NewBook(title: "New", authors: ["A"]))

    // calibre's copy of "Old", copied there a year ago.
    let oldFile = documents.appending(path: "Old - A.azw3")
    try makeAZW3(asin: old.uuid, title: "Old", authors: ["A"]).write(to: oldFile)
    let aYearAgo = Date(timeIntervalSinceNow: -365 * 86_400)
    try FileManager.default.setAttributes([.modificationDate: aYearAgo], ofItemAtPath: oldFile.path(percentEncoded: false))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    let books = try store.books()
    let before = try engine.plan(books: books, manifest: engine.reconciledManifest(books: books))
    let found = try #require(before.onDeviceSince[old.uuid])
    #expect(abs(found.timeIntervalSince(aYearAgo)) < 2)
    #expect(before.onDeviceSince[new.uuid] == nil)

    let start = Date()
    _ = try engine.execute(before, manifest: engine.reconciledManifest(books: books))
    let after = try engine.plan(books: books, manifest: engine.reconciledManifest(books: books))
    let sent = try #require(after.onDeviceSince[new.uuid])
    #expect(sent >= start.addingTimeInterval(-1))
}

// MARK: - Edited details

/// Editing a book updates the copy on the Kindle in place. The one here is calibre's MOBI of a
/// book the library only has as EPUB: it must stay that very file — name, id, text — because the
/// reading position belongs to it.
@Test func editedDetailsReachTheCopyOnTheKindle() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-details-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }

    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let epub = temp.appending(path: "b.epub")
    try Data("not really an epub".utf8).write(to: epub)
    var book = try store.add(fileAt: epub, metadata: NewBook(title: "Ubik", authors: ["Dick"]))
    let onKindle = root.appending(path: "documents/Dick - Ubik.mobi")
    try makeAZW3(asin: "old-id", title: "Ubik", authors: ["Dick"]).write(to: onKindle)

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    func plan() throws -> SyncPlan {
        let books = try store.books()
        return try engine.plan(books: books, manifest: engine.reconciledManifest(books: books))
    }
    func sync() throws {
        _ = try engine.execute(try plan(), manifest: engine.reconciledManifest(books: try store.books()))
    }
    #expect(try plan().isEmpty)
    // Records the match, as the first sync does.
    try engine.saveManifest(engine.reconciledManifest(books: try store.books()))

    book.title = "Ubik (novel)"
    book.authors = ["Philip K. Dick"]
    try store.update(book)
    let edited = try plan()
    #expect(edited.send.map(\.reason) == [.details])
    #expect(edited.send.first?.conversion == nil)
    try sync()

    let summary = try #require(MOBIReader.recordZeroSummary(of: try Data(contentsOf: onKindle)))
    #expect(summary.title == "Ubik (novel)")
    #expect(summary.authors == ["Philip K. Dick"])
    #expect(summary.asin == "old-id")
    #expect(try plan().isEmpty)

    // And once more, now that the entry has been stamped.
    Thread.sleep(forTimeInterval: 1.2)
    book.title = "Ubik again"
    try store.update(book)
    #expect(try plan().send.map(\.reason) == [.details])
}

/// A new book goes over with the library's details, not the ones its file came with.
@Test func sentBooksCarryTheLibrarysDetails() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-sent-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let file = temp.appending(path: "x.azw3")
    try makeAZW3(asin: nil, title: "scan_0042", authors: ["lcussen"]).write(to: file)
    let book = try store.add(fileAt: file, metadata: NewBook(title: "Proper Title", authors: ["Proper Author"]))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    let books = try store.books()
    let manifest = try engine.execute(engine.plan(books: books, manifest: DeviceManifest()), manifest: DeviceManifest())
    let name = try #require(manifest.entries[book.uuid]?.filename)
    let sent = Data(try engine.device.readDocument(named: name))
    let summary = try #require(MOBIReader.recordZeroSummary(of: sent))
    #expect(summary.title == "Proper Title")
    #expect(summary.authors == ["Proper Author"])
    #expect(summary.asin == book.uuid)
    #expect(try engine.plan(books: books, manifest: engine.loadManifest()).isEmpty)
}

/// A PDF on the Kindle stays put until the book is converted; then the AZW3 takes its place
/// under its own extension. One that cannot be converted goes over as it is.
@Test func convertedBookReplacesItsPDF() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-pdf-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let pdf = temp.appending(path: "s.pdf")
    try Data("%PDF-1.4 nothing in here".utf8).write(to: pdf)
    var book = try store.add(fileAt: pdf, metadata: NewBook(title: "Simulacra", authors: ["Baudrillard"]))

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    engine.conversionCache = ConversionCache(directory: temp.appending(path: "converted"))
    func plan() throws -> SyncPlan { try engine.plan(books: try store.books(), manifest: engine.loadManifest()) }

    #expect(try plan().send.first?.conversion == .azw3)
    _ = try engine.execute(try plan(), manifest: engine.loadManifest())
    #expect(engine.sentAsPDF == ["Simulacra"])
    #expect(try engine.loadManifest().entries[book.uuid]?.filename == "Simulacra - Baudrillard.pdf")
    #expect(try plan().isEmpty)

    let azw3 = temp.appending(path: "s.azw3")
    try makeAZW3(asin: book.uuid, title: "Simulacra", authors: ["Baudrillard"]).write(to: azw3)
    book = try store.addFormat(fileAt: azw3, to: book)
    let item = try #require(try plan().send.first)
    #expect(item.filename == "Simulacra - Baudrillard.azw3")
    #expect(item.replaces == "Simulacra - Baudrillard.pdf")
    _ = try engine.execute(try plan(), manifest: engine.loadManifest())
    let names = try engine.documentsChildren().map(\.filename).filter { $0.hasPrefix("Simulacra") }
    #expect(names == ["Simulacra - Baudrillard.azw3"])
    #expect(try plan().isEmpty)
}

/// Deleting the AZW3 of a book that is on the Kindle must not make the next sync convert the
/// EPUB again and send that over the copy being read.
@Test func deletingAFileTypeLeavesTheKindleAlone() throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: "bookshelf-format-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    let root = try makeKindleVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CalibreLibraryStore.create(at: temp.appending(path: "Library"))
    let azw3 = temp.appending(path: "b.azw3")
    let epub = temp.appending(path: "b.epub")
    try makeAZW3(asin: nil, title: "Stoner", authors: ["John Williams"]).write(to: azw3)
    try Data("an epub".utf8).write(to: epub)
    let book = try store.add(fileAt: azw3, metadata: NewBook(title: "Stoner", authors: ["John Williams"]))
    _ = try store.addFormat(fileAt: epub, to: book)

    let engine = SyncEngine(library: store, device: try VolumeKindleStorage(root: root))
    engine.writesThumbnails = false
    _ = try engine.execute(
        engine.plan(books: try store.books(), manifest: DeviceManifest()), manifest: DeviceManifest()
    )

    let both = try #require(try store.books().first)
    let file = both.url(of: try #require(both.format("AZW3")), in: store.root)
    try store.removeFormat("AZW3", from: both)
    let left = try #require(try store.books().first)
    #expect(left.formats.map(\.format) == ["EPUB"])
    #expect(left.lastModified == both.lastModified)
    #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    #expect(try engine.plan(books: [left], manifest: engine.loadManifest()).isEmpty)

    // The last one stays.
    try store.removeFormat("EPUB", from: left)
    #expect(try store.books().first?.formats.count == 1)
}
