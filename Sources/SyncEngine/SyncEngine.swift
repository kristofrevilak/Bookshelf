import CalibreLibrary
import Foundation
import KindleFormat
import MTPKit

/// Formats the stock Kindle firmware can open from a sideloaded file, best first.
public let kindleReadableFormats = ["KFX", "AZW3", "AZW", "MOBI", "PRC", "PDF", "TXT"]

/// Sent as they are, ahead of converting anything: the Kindle's own modern formats.
public let preferredKindleFormats = ["KFX", "AZW3", "AZW"]

/// Sent as they are only when there is nothing to convert to AZW3: MOBI 6 drops every
/// stylesheet, and a PDF or TXT does not reflow — an EPUB alongside makes a better Kindle book.
public let fallbackKindleFormats = ["MOBI", "PRC", "PDF", "TXT"]

/// Formats Bookshelf can turn into one the Kindle opens, best first.
/// PDF is last: it is reflowed by guesswork, so any real ebook source beats it.
public let convertibleFormats = ["EPUB", "FB2", "CBZ", "PDF"]

public struct SendItem: Sendable {
    public let book: Book
    /// The library format being sent — the source format when `conversion` is set.
    public let format: BookFormat
    public let filename: String
    public let reason: Reason
    /// Set when the Kindle cannot read `format`: what it is converted to before sending.
    public var conversion: ConversionTarget?
    /// A device file this send replaces under a different name. Set when the target format
    /// changed, so the old copy is deleted rather than left behind as an orphan.
    public var replaces: String?

    /// When the copy being updated first arrived, so a details update does not reset it.
    public var arrived: Date?

    public var needsConversion: Bool { conversion != nil }

    public enum Reason: String, Sendable {
        case new = "new"
        case changed = "changed"
        case missingOnDevice = "gone from device"
        /// Only the title, authors or other details changed: they are written into the copy
        /// already on the Kindle, whose text — and so the reading position — stays as it is.
        case details = "details edited"
    }
}

public struct SyncPlan: Sendable {
    public var send: [SendItem] = []
    public var upToDate: [Book] = []
    /// Books whose only formats the Kindle cannot open (EPUB, CBZ, FB2…).
    public var unsupported: [Book] = []
    /// Files in documents/ that no library book claims.
    public var orphans: [DeviceFile] = []
    /// What the orphans say about themselves (title, authors), keyed by `DeviceFile.filename`.
    /// Filled where reading a file's start is cheap (USB drive); empty otherwise.
    public var orphanDetails: [String: OrphanDetail] = [:]
    /// When each book's current copy arrived on the device, keyed by book uuid. Ours: when we
    /// sent it. calibre's or matched ones: the file's modification date, which is when calibre
    /// copied it there.
    public var onDeviceSince: [String: Date] = [:]
    /// Filled in after a sync: titles that could not be converted and were left out, and PDFs
    /// that could not be converted (scans) and went over as they are.
    public var skipped: [String] = []
    public var sentAsPDF: [String] = []

    public struct OrphanDetail: Sendable, Hashable {
        public var title: String?
        public var authors: [String]
    }

    public var totalBytes: Int64 { send.reduce(0) { $0 + $1.format.size } }
    public var isEmpty: Bool { send.isEmpty }
}

public enum SyncError: Error, LocalizedError {
    case noStorage
    case noDocumentsFolder
    case fileMissing(URL)
    case missingOnDevice(String)
    case unsafeTarget(String)

    public var errorDescription: String? {
        switch self {
        case .noStorage: return "The device has no available storage"
        case .noDocumentsFolder: return "The device has no documents/ folder"
        case .fileMissing(let url): return "Book file not found: \(url.path(percentEncoded: false))"
        case .missingOnDevice(let name): return "Not on the device: \(name)"
        case .unsafeTarget(let name): return "Write refused: \(name)"
        }
    }
}

public final class SyncEngine {
    public let library: CalibreLibraryStore
    /// The Kindle, over MTP or as a mounted USB drive. Every book write goes into its
    /// `documents/`; see `KindleStorage` for the boundary.
    public let device: KindleStorage
    public var conversionCache = ConversionCache.default
    public var thumbnailCache = ThumbnailCache.default
    /// What EPUB, FB2 and CBZ are converted to. Set by the caller from the user's preference —
    /// `plan` and `pruneConversionCache` read it, but `execute` reads `SendItem.conversion`
    /// instead, so a plan stays coherent even if the setting changes while it runs.
    public var conversionTarget = ConversionTarget.default
    /// Settings ▸ Sync ▸ Fix cover thumbnails. Only has an effect on USB-drive Kindles.
    public var writesThumbnails = true
    /// Settings ▸ Conversion ▸ Convert PDFs.
    public var convertsPDFs = true
    /// What the last `execute` could not convert; see `SyncPlan.skipped` and `.sentAsPDF`.
    public private(set) var skipped: [String] = []
    public private(set) var sentAsPDF: [String] = []

    /// Where `bookshelf-sync --apply` and the app's "back up before first sync" setting both pull
    /// documents/ to, by default — one constant so the two agree without either hardcoding it.
    public static let defaultBackupDirectory = URL.homeDirectory
        .appending(path: "Library/Application Support/Bookshelf/device-backup")

    public init(library: CalibreLibraryStore, device: KindleStorage) {
        self.library = library
        self.device = device
    }

    /// The MTP path, as Bookshelf always had it.
    public convenience init(library: CalibreLibraryStore, session: MTPSession) throws {
        self.init(library: library, device: try MTPKindleStorage(session: session))
    }

    // MARK: - Manifest

    /// Reads our manifest, falling back to calibre's on the first run.
    public func loadManifest() throws -> DeviceManifest {
        if try documentsChildren().contains(where: { $0.filename == DeviceManifest.filename && !$0.isFolder }),
           let manifest = try? DeviceManifest.decode(device.readDocument(named: DeviceManifest.filename)) {
            return manifest
        }
        if let bytes = try? device.readRootFile("metadata.calibre") {
            return DeviceManifest.adoptingCalibreManifest(bytes)
        }
        return DeviceManifest()
    }

    public func saveManifest(_ manifest: DeviceManifest) throws {
        var updated = manifest
        updated.adoptedFromCalibre = false
        try device.writeDocument(try updated.encoded(), named: DeviceManifest.filename, modified: Date())
    }

    public func documentsChildren() throws -> [DeviceFile] {
        try device.documentsChildren()
    }

    /// The manifest, plus books found on the device by what the file says about itself.
    ///
    /// calibre writes the book's uuid into EXTH 113, and so does Bookshelf, so a file the
    /// manifest does not know — sent by calibre without a `metadata.calibre` entry, or after the
    /// manifest was lost — can still be matched to its library book instead of being sent again
    /// and showing up twice on the Kindle. Two passes over the files no entry claims:
    ///
    /// 1. **ASIN = book uuid.** Exact; the normal case.
    /// 2. **Title (and author).** For a book re-added to the library since it was sent: it has
    ///    a new uuid, the file still carries the old one. Title and an author must both match,
    ///    compared folded (case, accents, punctuation); a title shared by two library books with
    ///    the same author is ambiguous and left alone rather than guessed.
    ///
    /// Only where partial reads are cheap (USB drive), and only unclaimed files, so a settled
    /// device reads nothing. Matched entries carry no source size or date: the file stays as it
    /// is until the book is edited or its file changes, as calibre-adopted entries do.
    public func reconciledManifest(books: [Book]) throws -> DeviceManifest {
        var manifest = try loadManifest()
        guard device.readsPartially else { return manifest }

        var wanted = Dictionary(books.map { ($0.uuid, $0) }, uniquingKeysWith: { first, _ in first })
        for uuid in manifest.entries.keys { wanted[uuid] = nil }
        guard !wanted.isEmpty else { return manifest }

        let claimed = Set(manifest.entries.values.map { $0.filename.lowercased() })
        let candidates = try documentsChildren().filter {
            !$0.isFolder && !claimed.contains($0.filename.lowercased())
                && Self.thumbnailExtensions.contains(($0.filename as NSString).pathExtension.lowercased())
        }
        var summaries: [(DeviceFile, MOBIReader.RecordZeroSummary)] = []
        for file in candidates {
            guard let prefix = try? device.readDocumentPrefix(named: file.filename, length: Self.identityPrefixLength),
                  let summary = MOBIReader.recordZeroSummary(of: Data(prefix))
            else { continue }
            summaries.append((file, summary))
        }

        func record(_ book: Book, _ file: DeviceFile) {
            manifest.entries[book.uuid] = DeviceManifest.Entry(
                filename: file.filename,
                deviceSize: Int64(file.size),
                format: (file.filename as NSString).pathExtension.uppercased(),
                sentAt: .distantPast
            )
            wanted[book.uuid] = nil
            // Not "adopted from calibre", but the same effect: this manifest differs from the
            // one on the device, so the next sync saves it even if there is nothing to send.
            manifest.adoptedFromCalibre = true
        }

        var unmatched: [(DeviceFile, MOBIReader.RecordZeroSummary)] = []
        for (file, summary) in summaries {
            if let asin = summary.asin, let book = wanted[asin] {
                record(book, file)
            } else {
                unmatched.append((file, summary))
            }
        }

        for (file, summary) in unmatched {
            guard let title = summary.title.map(Self.matchKey), !title.isEmpty else { continue }
            let authors = Set(summary.authors.map(Self.matchKey)).subtracting(["", "unknown"])
            let chosen = wanted.values.filter { book in
                guard Self.matchKey(book.title) == title else { return false }
                let bookAuthors = Set(book.authors.map(Self.matchKey)).subtracting(["", "unknown"])
                // Both sides without an author: the title alone has to do. Otherwise they must share one.
                if authors.isEmpty && bookAuthors.isEmpty { return true }
                return !authors.isDisjoint(with: bookAuthors)
            }
            guard chosen.count == 1, let book = chosen.first else { continue }
            record(book, file)
        }
        return manifest
    }

    /// Lowercased, accents folded, everything but letters and digits dropped: "The Perfectionist's
    /// Guide…" and "the perfectionists guide" compare equal, "Jeseň" and "Jesen" too.
    static func matchKey(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }))
    }

    // MARK: - Planning

    public func plan(books: [Book], manifest: DeviceManifest) throws -> SyncPlan {
        let onDevice = try documentsChildren().filter { !$0.isFolder }
        // calibre's manifest lowercases lpath, the filesystem does not.
        var byName: [String: DeviceFile] = [:]
        for file in onDevice { byName[file.filename.lowercased()] = file }

        var plan = SyncPlan()
        var claimed = Set<String>()

        for book in books {
            guard let (format, target) = sendChoice(for: book) else {
                if !book.formats.isEmpty { plan.unsupported.append(book) }
                continue
            }

            let entry = manifest.entries[book.uuid]
            let existing = entry.flatMap { byName[$0.filename.lowercased()] }
            if let existing { claimed.insert(existing.filename.lowercased()) }

            // The manifest's name normally wins, so the books calibre put on the device stay
            // matched. The exception is a converted book whose target format changed: none of
            // the staleness signals notice that, so it would keep its old extension forever.
            //
            // A retarget swaps the extension and *keeps the stem*. It must not re-derive the
            // name: calibre transliterates differently than we do ("Zapovednik - Sergej
            // Dovlatov" against our "Zapoviednik - Sierghiei Dovlatov"), and the .sdr sidecar
            // holding reading progress and highlights is named after the stem. Renaming it
            // would strand the user's place in the book.
            let retarget = entry.map { Self.needsRetarget(entry: $0, target: target) } ?? false
            // A nested name (calibre's author folders) only means something on a storage that
            // has subfolders; on a flat one the book is re-sent under our own flat name.
            let usableEntryName = entry.map(\.filename).flatMap {
                device.supportsSubfolders || !$0.contains("/") ? $0 : nil
            }
            let filename = usableEntryName.map { name in
                retarget ? Self.retargeted(name, to: target) : name
            } ?? Self.targetFilename(for: book, format: format, convertedTo: target)

            if let entry, let existing {
                plan.onDeviceSince[book.uuid] = entry.sentAt > .distantPast.addingTimeInterval(1)
                    ? entry.sentAt : existing.modified
            }

            // What goes over may be another format than what was there — a PDF since converted
            // to AZW3 — and must not go out under the old extension.
            let wanted = target?.fileExtension ?? format.format.lowercased()
            let renames = (filename as NSString).pathExtension.lowercased() != wanted
            let sendName = renames ? "\((filename as NSString).deletingPathExtension).\(wanted)" : filename

            guard let entry, let existing else {
                plan.send.append(SendItem(
                    book: book, format: format, filename: sendName,
                    reason: entry == nil ? .new : .missingOnDevice,
                    conversion: target
                ))
                continue
            }

            if retarget || Self.contentChanged(entry: entry, deviceFile: existing, book: book, format: format) {
                plan.send.append(SendItem(
                    book: book, format: format, filename: sendName,
                    reason: .changed, conversion: target,
                    replaces: retarget || renames ? entry.filename : nil
                ))
            } else if detailsChanged(entry: entry, deviceFile: existing, book: book) {
                plan.send.append(SendItem(
                    book: book, format: format, filename: filename,
                    reason: .details, arrived: plan.onDeviceSince[book.uuid]
                ))
            } else {
                plan.upToDate.append(book)
            }
        }

        plan.orphans = onDevice.filter {
            !claimed.contains($0.filename.lowercased()) && !Self.isKindleOwned($0.filename)
        }
        if device.readsPartially {
            for file in plan.orphans
            where Self.thumbnailExtensions.contains((file.filename as NSString).pathExtension.lowercased()) {
                guard let prefix = try? device.readDocumentPrefix(named: file.filename, length: Self.identityPrefixLength),
                      let summary = MOBIReader.recordZeroSummary(of: Data(prefix))
                else { continue }
                plan.orphanDetails[file.filename] = SyncPlan.OrphanDetail(title: summary.title, authors: summary.authors)
            }
        }
        return plan
    }

    /// Files in `documents/` that belong to the Kindle or to us rather than to a book: never
    /// offered as orphans, so never offered for deletion. "My Clippings.txt" holds every
    /// highlight and note made on the device.
    static func isKindleOwned(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return name == DeviceManifest.filename || name == "my clippings.txt"
    }

    /// Deletes files the plan listed as orphans. Re-checked against a fresh plan, so a file that
    /// has since been claimed by a book — or anything that was never an orphan — is refused.
    /// `.sdr` reading-progress folders are not touched.
    @discardableResult
    public func deleteOrphans(_ paths: [String], books: [Book]) throws -> Int {
        let current = try plan(books: books, manifest: reconciledManifest(books: books))
        let orphans = Set(current.orphans.map { $0.filename.lowercased() })
        var deleted = 0
        for path in paths where orphans.contains(path.lowercased()) {
            try device.deleteDocument(named: path)
            deleted += 1
        }
        return deleted
    }

    /// Writes the library's details into the copy already on the Kindle. The file keeps its
    /// name, its id and every byte of its text, which is what the reading position depends on —
    /// so this works on calibre's copies too, which are never replaced by a new conversion.
    private func updateDetails(_ item: SendItem, in manifest: inout DeviceManifest) throws {
        guard var entry = manifest.entries[item.book.uuid] else { return }
        let current = Data(try device.readDocument(named: item.filename))
        let patched = MOBIMetadataPatcher.patched(current, with: EbookMetadata(book: item.book)) ?? current
        if patched != current {
            try device.writeDocument(Array(patched), named: item.filename, modified: Date())
        }
        // The cover may be what was edited; it is shown from the thumbnail.
        if let thumbnail = try? writeThumbnail(for: item.book, bookBytes: patched) { entry.thumbnail = thumbnail }
        entry.deviceSize = Int64(patched.count)
        entry.sourceModified = item.book.lastModified
        entry.detailsWritten = true
        if entry.sentAt <= .distantPast.addingTimeInterval(1), let arrived = item.arrived { entry.sentAt = arrived }
        manifest.entries[item.book.uuid] = entry
    }

    /// A device copy is stale when the file on the device is not the one we recorded,
    /// when the library file changed size, or when the book's metadata was edited after
    /// the copy was sent. Byte size alone is not enough: calibre rewrites EXTH metadata
    /// during transfer, so its copies differ from the library file by a few bytes.
    static func isStale(entry: DeviceManifest.Entry, deviceFile: DeviceFile, book: Book, format: BookFormat) -> Bool {
        contentChanged(entry: entry, deviceFile: deviceFile, book: book, format: format) || editedSince(entry, book: book)
    }

    /// The book itself is different: a new file has to go over.
    static func contentChanged(
        entry: DeviceManifest.Entry, deviceFile: DeviceFile, book: Book, format: BookFormat
    ) -> Bool {
        if entry.deviceSize > 0, entry.deviceSize != Int64(deviceFile.size) { return true }
        // The file this copy came from was deleted from the library. That is tidying up, not a
        // new version: the Kindle keeps its copy, and the reading position with it.
        let ext = (deviceFile.filename as NSString).pathExtension.lowercased()
        if book.format(entry.format) == nil, thumbnailExtensions.contains(ext) { return false }
        if let sourceSize = entry.sourceSize, sourceSize != format.size { return true }
        return false
    }

    static func editedSince(_ entry: DeviceManifest.Entry, book: Book) -> Bool {
        entry.sourceModified.map { book.lastModified > $0.addingTimeInterval(1) } ?? false
    }

    /// Only the details differ. Asked of formats that can hold them: a PDF or TXT on the device
    /// has nowhere the Kindle reads them from, so an edit is no reason to send it again.
    ///
    /// A copy from before details were written into files is compared by what it says about
    /// itself, which also covers books matched on the device, whose send date is unknown.
    private func detailsChanged(entry: DeviceManifest.Entry, deviceFile: DeviceFile, book: Book) -> Bool {
        let ext = (deviceFile.filename as NSString).pathExtension.lowercased()
        guard Self.thumbnailExtensions.contains(ext) else { return false }
        if Self.editedSince(entry, book: book) { return true }
        guard entry.detailsWritten != true, device.readsPartially,
              let prefix = try? device.readDocumentPrefix(named: deviceFile.filename, length: Self.identityPrefixLength),
              let summary = MOBIReader.recordZeroSummary(of: Data(prefix)), let title = summary.title
        else { return false }
        let details = EbookMetadata(book: book)
        return title != details.title || (!details.authors.isEmpty && summary.authors != details.authors)
    }

    /// True when the device copy was converted to a different format than the one now wanted.
    /// Separate from `isStale` because it needs the desired target rather than the recorded
    /// past, and separate from `plan` so it can be tested without a device.
    ///
    /// Only for copies Bookshelf converted itself — the entry's `format` is then the library
    /// source (EPUB/FB2/CBZ). A copy calibre made, or one found on the device by matching, records
    /// the device file's own format: it is a finished Kindle book and is left alone, because
    /// replacing it is a new file the Kindle may not tie back to its reading progress.
    static func needsRetarget(entry: DeviceManifest.Entry, target: ConversionTarget?) -> Bool {
        guard let target, convertibleFormats.contains(entry.format.uppercased()) else { return false }
        let ext = (entry.filename as NSString).pathExtension.lowercased()
        // A PDF that went over as a PDF is a book being read, not a conversion to redo.
        guard ext != "pdf" else { return false }
        return ext != target.fileExtension
    }

    /// The same name under a different extension. Only the extension changes, so the `.sdr`
    /// sidecar keyed to the stem keeps matching.
    static func retargeted(_ filename: String, to target: ConversionTarget?) -> String {
        guard let target else { return filename }
        return "\((filename as NSString).deletingPathExtension).\(target.fileExtension)"
    }

    /// What to send for a book, and what to convert it to on the way: the Kindle's own formats
    /// as they are; else an EPUB/FB2/CBZ converted to `conversionTarget`; else a MOBI as it is;
    /// else a PDF converted, unless that is switched off; else PDF or TXT as they are. `nil` when the Kindle can do nothing with any of the book's formats.
    public func sendChoice(for book: Book) -> (BookFormat, ConversionTarget?)? {
        if let format = Self.first(of: preferredKindleFormats, in: book) { return (format, nil) }
        if let format = convertibleFormat(for: book), format.format.uppercased() != "PDF" {
            return (format, conversionTarget)
        }
        if let format = Self.first(of: ["MOBI", "PRC"], in: book) { return (format, nil) }
        if convertsPDFs, let format = book.format("PDF") { return (format, conversionTarget) }
        if let format = Self.first(of: fallbackKindleFormats, in: book) { return (format, nil) }
        return nil
    }

    static func first(of names: [String], in book: Book) -> BookFormat? {
        for name in names {
            if let format = book.format(name) { return format }
        }
        return nil
    }

    /// Any format the Kindle opens as it is. Kept for callers that only ask "is it readable".
    public func bestFormat(for book: Book) -> BookFormat? {
        Self.first(of: kindleReadableFormats, in: book)
    }

    /// The best source to convert when nothing on the book is directly readable.
    public func convertibleFormat(for book: Book) -> BookFormat? {
        for name in convertibleFormats {
            if let format = book.format(name) { return format }
        }
        return nil
    }

    /// calibre's naming, kept so the 31 books already on the device stay matched:
    /// "Title - Author.ext", ASCII-transliterated.
    public static func targetFilename(
        for book: Book,
        format: BookFormat,
        convertedTo target: ConversionTarget? = nil
    ) -> String {
        let title = Self.asciiSanitized(book.title)
        let author = Self.asciiSanitized(book.authorDisplay)
        let stem = "\(title) - \(author)".prefix(180)
        return "\(stem).\(target?.fileExtension ?? format.format.lowercased())"
    }

    /// Kept as a thin alias so the sync engine and the library agree on naming.
    static func asciiSanitized(_ text: String) -> String {
        CalibreFunctions.filenameSafe(text)
    }

    // MARK: - Execution

    public struct Progress: Sendable {
        public let item: SendItem
        public let index: Int
        public let total: Int
    }

    /// Uploads everything in the plan. Only files inside documents/ are ever written.
    ///
    /// `shouldStop` is polled between files; returning true ends the run early and still
    /// saves the manifest, so everything already sent stays recorded. It is declared *after*
    /// `onProgress` because a trailing closure binds by forward scan — put it first and
    /// `bookshelf-sync`'s `execute(plan, manifest:) { progress in … }` would silently try to
    /// bind its progress closure to `shouldStop`.
    @discardableResult
    public func execute(
        _ plan: SyncPlan,
        manifest: DeviceManifest,
        onProgress: ((Progress) -> Void)? = nil,
        shouldStop: (() -> Bool)? = nil
    ) throws -> DeviceManifest {
        var updated = manifest
        skipped = []
        sentAsPDF = []

        for (index, item) in plan.send.enumerated() {
            if shouldStop?() == true { break }
            if device.supportsSubfolders {
                try KindleStorageGuard.checkDocumentPath(item.filename)
            } else {
                try KindleStorageGuard.checkDocumentName(item.filename)
            }
            onProgress?(Progress(item: item, index: index, total: plan.send.count))

            if item.reason == .details {
                try updateDetails(item, in: &updated)
                continue
            }

            // EPUB, FB2, CBZ and PDF become an AZW3 or a MOBI first; the result is cached on
            // disk. One book that will not convert must not stop the rest: a PDF goes over as
            // it is, anything else is left out and reported.
            var filename = item.filename
            var source = item.book.url(of: item.format, in: library.root)
            if let target = item.conversion {
                do {
                    source = try conversionCache.converted(
                        for: item.book, source: item.format, target: target, in: library.root
                    )
                } catch where item.format.format.uppercased() == "PDF" {
                    filename = "\((item.filename as NSString).deletingPathExtension).pdf"
                    sentAsPDF.append(item.book.title)
                } catch {
                    skipped.append(item.book.title)
                    continue
                }
            }
            guard let original = FileManager.default.contents(atPath: source.path(percentEncoded: false)) else {
                throw SyncError.fileMissing(source)
            }
            // The Kindle shows what the file says about itself, so the library's title, authors
            // and the rest go into the outgoing copy. The library's own file is left alone.
            let withDetails = MOBIMetadataPatcher.patched(original, with: EbookMetadata(book: item.book))
            let data = withDetails ?? original

            // Conversion is the slow non-USB step; checking again here means cancelling
            // during it does not still cost a full upload.
            if shouldStop?() == true { break }

            // Replacing a book means removing the old file first — including the copy under a
            // previous extension when the target format changed, which would otherwise become
            // an orphan. .sdr sidecars are named after the stem, not the extension, so reading
            // progress and annotations survive the rename untouched. writeDocument replaces a
            // file of the same name by itself.
            if let replaced = item.replaces, replaced.caseInsensitiveCompare(filename) != .orderedSame {
                try device.deleteDocument(named: replaced)
            }
            // Stamped with the send time: the file date is what "On Kindle" shows for a copy
            // the manifest has no send date for.
            try device.writeDocument(Array(data), named: filename, modified: Date())

            // Best effort: a missing cover must not fail the book it belongs to.
            let thumbnail = try? writeThumbnail(for: item.book, bookBytes: data)

            updated.entries[item.book.uuid] = DeviceManifest.Entry(
                filename: filename,
                deviceSize: Int64(data.count),
                sourceSize: item.format.size,
                sourceModified: item.book.lastModified,
                format: item.format.format,
                sentAt: Date(),
                thumbnail: thumbnail,
                detailsWritten: withDetails != nil
            )
        }

        // Reached after a `break` too, so a cancelled run keeps what it managed to send.
        // When the cancel was caused by the cable being pulled this write itself fails —
        // harmless, because the next plan() re-reads the device and at worst re-sends a
        // handful of files, which is idempotent.
        try saveManifest(updated)
        return updated
    }

    /// Drops cached conversions no current book would produce — a book removed from the
    /// library, or one re-converted after its source file changed leaves its old cache entry
    /// behind otherwise, since `ConversionCache`'s key folds in size and modification date.
    public func pruneConversionCache(books: [Book]) {
        var wanted: Set<String> = []
        for book in books {
            guard let (source, target) = sendChoice(for: book), target != nil else { continue }
            wanted.insert(
                conversionCache.cachedURL(for: book, source: source, target: conversionTarget)
                    .lastPathComponent
            )
        }
        conversionCache.prune(keeping: wanted)
    }

    /// Pulls every file in documents/ to disk. Run before the first write.
    public func backupDocuments(to directory: URL, onFile: ((String, Int, Int) -> Void)? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try documentsChildren().filter { !$0.isFolder }
        for (index, file) in files.enumerated() {
            onFile?(file.filename, index, files.count)
            let destination = directory.appending(path: file.filename)
            guard !FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) else { continue }
            let bytes = try device.readDocument(named: file.filename)
            try Data(bytes).write(to: destination)
        }
    }
}
