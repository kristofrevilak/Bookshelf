import AppKit
import CalibreLibrary
import Foundation
import KindleFormat
import MTPKit
import Observation
import SyncEngine

@MainActor
@Observable
final class AppModel {
    enum Filter: Hashable {
        case all
        case onDevice
        case notOnDevice
        case needsConversion
        case author(String)
        case series(String)
        case tag(String)

        var title: String {
            switch self {
            case .all: return "All books"
            case .onDevice: return "On device"
            case .notOnDevice: return "Not on device"
            case .needsConversion: return "Converted"
            case .author(let name), .series(let name), .tag(let name): return name
            }
        }

        /// Round-trips through `Preferences.lastFilter` so "remember the last filter" survives
        /// a relaunch. Facet filters are prefixed by kind since the name alone is ambiguous.
        var storageKey: String {
            switch self {
            case .all: return "all"
            case .onDevice: return "onDevice"
            case .notOnDevice: return "notOnDevice"
            case .needsConversion: return "needsConversion"
            case .author(let name): return "author:\(name)"
            case .series(let name): return "series:\(name)"
            case .tag(let name): return "tag:\(name)"
            }
        }

        init?(storageKey: String) {
            switch storageKey {
            case "all": self = .all
            case "onDevice": self = .onDevice
            case "notOnDevice": self = .notOnDevice
            case "needsConversion": self = .needsConversion
            default:
                guard let separator = storageKey.firstIndex(of: ":") else { return nil }
                let kind = storageKey[..<separator]
                let name = String(storageKey[storageKey.index(after: separator)...])
                switch kind {
                case "author": self = .author(name)
                case "series": self = .series(name)
                case "tag": self = .tag(name)
                default: return nil
                }
            }
        }
    }

    /// `needsSetup` is what tells "no library chosen yet" apart from "the library is broken":
    /// the first wants an offer to create one, the second an error and a retry.
    enum LibraryState {
        case needsSetup
        case loaded
        case failed(String)
    }

    struct SyncProgress: Sendable {
        var current: String
        var index: Int
        var total: Int
    }

    /// A sidebar facet row: a name (author/series/tag) plus how many books carry it.
    struct Facet: Identifiable, Hashable {
        let name: String
        let count: Int
        var id: String { name }
    }

    /// Device-derived counts for the sidebar's smart filters. `nil` (rather than all-zero) is
    /// what lets the sidebar tell "no Kindle connected" apart from "Kindle connected, 0 books".
    struct PlanCounts: Equatable {
        var onDevice: Int
        var notOnDevice: Int
        var needsConversion: Int
    }

    private(set) var books: [Book] = []
    private(set) var libraryState: LibraryState = .needsSetup
    private(set) var deviceState: DeviceController.State = .disconnected
    private(set) var plan: SyncPlan?
    /// Precomputed from `plan`. The table asks for a status once per row per redraw, which
    /// was three linear scans over the plan before this existed.
    private(set) var statuses: [Book.ID: BookStatus] = [:]
    /// Precomputed from `plan`, alongside `statuses`. `nil` while there is no plan, so the
    /// sidebar can show "unknown" rather than a false zero.
    private(set) var planCounts: PlanCounts?
    private(set) var syncProgress: SyncProgress?
    private(set) var isCancellingSync = false
    var lastSyncSummary: String?
    var importSummary: ImportSummary?
    /// A library the user picked that turned out not to be one. Transient, because the library
    /// they already had is untouched — the pick simply did not happen.
    var libraryAlert: String?
    /// Why the last Eject did not happen. An alert rather than `.failed`: the Kindle is still
    /// connected and usable, it just could not be unmounted yet.
    var ejectAlert: String?
    private(set) var isEjecting = false

    /// The book being edited in `MetadataEditor`. Lives here rather than as view-local `@State`
    /// so both the table's context menu and Library ▸ Edit Metadata… drive the same sheet.
    var editingBook: Book?
    /// Books queued for the device-removal confirmation dialog; empty means the dialog is
    /// dismissed. Set directly by `requestRemoval` when confirmation is off.
    var pendingRemoval: [Book] = []
    /// A file type queued for the "delete from library" confirmation.
    var pendingFormatDeletion: FormatDeletion?

    struct FormatDeletion: Sendable {
        var format: String
        var books: [Book]
    }
    /// Device files (paths in documents/) queued for the delete confirmation in "On device".
    var pendingOrphanDeletion: [String] = []
    /// Selection in the "Not in your library" list under "On device".
    var orphanSelection: Set<String> = []
    /// Drives `ContentView`'s `.fileImporter`, from both the toolbar's Add button and
    /// File ▸ Add Books….
    var isImportingFiles = false
    /// Bumped to ask the search field to take focus (Edit ▸ Find). A counter rather than a
    /// bool so two Finds in a row without an intervening blur still refocus.
    var searchFocusRequests = 0

    var filter: Filter = .all {
        didSet {
            guard Preferences.shared.rememberLastFilter else { return }
            Preferences.shared.lastFilter = filter.storageKey
        }
    }
    var search: String = ""
    var selection: Set<Book.ID> = []
    var sortOrder: [KeyPathComparator<Book>] = [KeyPathComparator(\.sort)]

    /// Precomputed from `books` by `rebuildFacets()`, rather than recomputed on every access —
    /// `authors`/`series`/`tags` used to rebuild a `Set` and sort it once per redraw.
    private(set) var authorFacets: [Facet] = []
    private(set) var seriesFacets: [Facet] = []
    private(set) var tagFacets: [Facet] = []

    /// The library currently open, or the one that would be created while `needsSetup` — never
    /// read by the book views in that state, because there are no books to draw.
    private(set) var libraryRoot: URL
    private let device: DeviceController
    var store: CalibreLibraryStore?

    /// The device half needs the library too — it diffs against it — so connecting without one
    /// would report a *library* error in the device toolbar, where `.failed` is supposed to mean
    /// something the user can act on about the Kindle. Remember the Kindle is there instead, and
    /// connect once a library exists.
    private var deviceAttached = false
    /// A Kindle mounted as a USB drive. Set from the mount notification, so the MTP deadline
    /// knows not to report "not in MTP mode" for a Kindle that never offers MTP at all.
    private var mountedKindle: URL?
    private var hasLibrary: Bool { store != nil }

    /// Bumped on every detach. Async work started before a detach compares against it and
    /// bows out rather than overwriting the disconnected state with a stale error.
    private var deviceEpoch = 0
    private var connectTask: Task<Void, Never>?
    private var mtpDeadline: Task<Void, Never>?
    private var syncCancellation: CancellationFlag?
    /// Identifies the current sync so progress callbacks from an abandoned one cannot
    /// resurrect the progress overlay after it has been cleared.
    private var syncRun = 0
    /// Set once a backup has run for the current connection, so "back up before first sync"
    /// backs up once per plug-in rather than before every sync. Reset on detach.
    private var hasBackedUpThisSession = false

    /// `nil` means "resolve it": the remembered library, else calibre's own if it happens to be
    /// there, else nothing at all — which is the welcome screen, and writes nothing until the
    /// user chooses.
    init(libraryRoot: URL? = nil) {
        let resolved = libraryRoot ?? LibraryLocation.resolve()
        let root = resolved ?? LibraryLocation.suggested
        self.libraryRoot = root
        self.device = DeviceController(libraryRoot: root)
        if Preferences.shared.rememberLastFilter, let restored = Filter(storageKey: Preferences.shared.lastFilter) {
            filter = restored
        }
        if resolved != nil { loadLibrary() }
    }

    // MARK: - Library

    func loadLibrary() {
        do {
            let store = try CalibreLibraryStore(root: libraryRoot)
            self.store = store
            books = try store.books()
            libraryState = .loaded
        } catch {
            store = nil
            libraryState = .failed(error.localizedDescription)
            books = []
        }
        rebuildFacets()
    }

    /// Lays down a fresh calibre-format library — the path for someone who has never run calibre.
    func createLibrary(at url: URL) {
        do {
            // An existing library at the chosen spot is opened rather than refused: the user
            // asked to end up with a library there, and they now have one.
            if !CalibreLibraryStore.isLibrary(at: url) {
                try CalibreLibraryStore.create(at: url)
            }
            switchLibrary(to: url)
        } catch {
            // An alert, not `.failed`: a library that is already open stays open and usable.
            libraryAlert = error.localizedDescription
        }
    }

    func openLibrary(at url: URL) {
        guard CalibreLibraryStore.isLibrary(at: url) else {
            libraryAlert = """
                \(CalibreError.libraryNotFound(url).localizedDescription).
                A library is the folder holding metadata.db.
                """
            return
        }
        switchLibrary(to: url)
    }

    /// Everything derived from the old library has to go before the new one loads — the plan and
    /// the covers are keyed by book, and books do not survive the switch.
    private func switchLibrary(to url: URL) {
        libraryRoot = url
        LibraryLocation.remember(url)
        selection = []
        filter = .all
        setPlan(nil)
        CoverCache.shared.removeAll()
        loadLibrary()

        Task {
            await device.setLibraryRoot(url)
            // The session went with the old library. Reconnecting here is also what picks up a
            // Kindle that was plugged in while there was no library to diff it against.
            if deviceAttached { await connect() }
        }
    }

    /// Single pass over `books` feeding all three sidebar facet lists, sorted with
    /// `localizedStandardCompare` so Cyrillic and Latin names interleave sensibly rather than
    /// by raw codepoint.
    private func rebuildFacets() {
        func tally<S: Sequence>(_ keys: (Book) -> S) -> [Facet] where S.Element == String {
            var counts: [String: Int] = [:]
            for book in books {
                for key in keys(book) { counts[key, default: 0] += 1 }
            }
            return counts.map { Facet(name: $0.key, count: $0.value) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        authorFacets = tally(\.authors)
        seriesFacets = tally { $0.series.map { [$0] } ?? [] }
        tagFacets = tally(\.tags)
    }

    var filteredBooks: [Book] {
        let sentFilenames = Set((plan?.upToDate ?? []).map(\.id))
        let converting = Set((plan?.send ?? []).filter(\.needsConversion).map(\.book.id))

        let matches = books.filter { book in
            switch filter {
            case .all: break
            case .onDevice: guard sentFilenames.contains(book.id) else { return false }
            case .notOnDevice: guard !sentFilenames.contains(book.id) else { return false }
            case .needsConversion: guard converting.contains(book.id) else { return false }
            case .author(let name): guard book.authors.contains(name) else { return false }
            case .series(let name): guard book.series == name else { return false }
            case .tag(let name): guard book.tags.contains(name) else { return false }
            }

            guard !search.isEmpty else { return true }
            let needle = search.lowercased()
            return book.title.lowercased().contains(needle)
                || book.authorDisplay.lowercased().contains(needle)
                || (book.series?.lowercased().contains(needle) ?? false)
                || book.tags.contains { $0.lowercased().contains(needle) }
        }
        return sortOrder.isEmpty ? matches : matches.sorted(using: sortOrder)
    }

    func status(of book: Book) -> BookStatus {
        statuses[book.id] ?? .unknown
    }

    /// Single source of truth for `plan` so the status lookup table never drifts from it.
    private func setPlan(_ newPlan: SyncPlan?) {
        plan = newPlan
        guard let newPlan else {
            statuses = [:]
            planCounts = nil
            return
        }
        var table: [Book.ID: BookStatus] = [:]
        for book in newPlan.upToDate { table[book.id] = .synced }
        for item in newPlan.send { table[item.book.id] = item.needsConversion ? .willConvert : .pending }
        for book in newPlan.unsupported { table[book.id] = .unsupported }
        statuses = table
        planCounts = PlanCounts(
            onDevice: newPlan.upToDate.count,
            notOnDevice: newPlan.send.count,
            needsConversion: newPlan.send.filter(\.needsConversion).count
        )
    }

    func save(_ book: Book) {
        guard let store else { return }
        do {
            try store.update(book)
            loadLibrary()
            // The edit makes the copy on the Kindle out of date; without a new plan the Send
            // button would not know.
            Task { await refreshPlan() }
        } catch {
            libraryState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Device

    /// Consumes IOKit hotplug notifications and volume mounts for as long as the caller's
    /// task lives. Both watchers report what is already there first, so this is also what
    /// connects on launch — there is no separate startup path.
    func watchDevice() async {
        // An unstructured task rather than a task group: both loops are main-actor work, and
        // the region checker cannot follow `self` into group children. It is cancelled with
        // the USB loop, which ends when the view's `.task` is cancelled.
        let volumes = Task { [weak self] in await self?.watchVolumes() }
        defer { volumes.cancel() }
        await watchUSB()
    }

    private func watchUSB() async {
        for await event in USBWatcher.events() {
            switch event {
            case .deviceAttached: deviceAppeared()
            case .mtpReady: mtpBecameReady()
            case .detached:
                mountedKindle = nil
                await handleDetach()
            }
        }
    }

    private func watchVolumes() async {
        for await event in VolumeWatcher.events() {
            switch event {
            case .mounted(let url): volumeMounted(url)
            case .unmounted(let url): await volumeUnmounted(url)
            }
        }
    }

    /// A Kindle mounted as a drive is ready the moment it mounts — nothing to wait for.
    private func volumeMounted(_ url: URL) {
        guard KindleVolume.isKindle(url) else { return }
        mountedKindle = url
        deviceAttached = true
        mtpDeadline?.cancel()
        mtpDeadline = nil
        guard hasLibrary, !isConnected else { return }
        deviceState = .connecting
        connectTask?.cancel()
        connectTask = Task { [weak self] in await self?.attemptConnect() }
    }

    private func volumeUnmounted(_ url: URL) async {
        guard let mounted = mountedKindle,
              mounted.standardizedFileURL.path(percentEncoded: false) == url.standardizedFileURL.path(percentEncoded: false)
        else { return }
        mountedKindle = nil
        await handleDetach()
    }

    private func deviceAppeared() {
        deviceAttached = true
        // Mounted already: the drive path is connecting or connected, and the MTP deadline
        // below would only end in a misleading "not in MTP mode".
        guard hasLibrary, !isConnected, mountedKindle == nil else { return }
        deviceState = .connecting
        // A Kindle that is charge-only or locked publishes no MTP interface at all, so
        // .mtpReady may never arrive. Fall back rather than spin forever on "Connecting…".
        mtpDeadline?.cancel()
        mtpDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.mtpDeadlineExpired()
        }
    }

    private func mtpDeadlineExpired() {
        guard case .connecting = deviceState else { return }
        // One last look, in case the interface appeared without a notification reaching us.
        let hasMTP = USBDiscovery.devices()
            .filter(\.isKindle)
            .contains { $0.interfaces.contains(where: \.looksLikeMTP) }
        if hasMTP {
            mtpBecameReady()
        } else {
            deviceState = .waitingForMTP
        }
    }

    private func mtpBecameReady() {
        deviceAttached = true
        mtpDeadline?.cancel()
        mtpDeadline = nil
        guard hasLibrary, !isConnected else { return }
        deviceState = .connecting

        // Cancel-and-replace rather than a debounce timer: kIOMatchedNotification can
        // legitimately fire more than once, and a duplicate then costs one cheap snapshot.
        connectTask?.cancel()
        connectTask = Task { [weak self] in await self?.attemptConnect() }
    }

    /// "Matched" means the drivers started, not that the responder answers yet, so the
    /// first attempt waits a beat and a couple of retries cover a slow device.
    private func attemptConnect() async {
        let epoch = deviceEpoch
        let delays: [Duration] = [.milliseconds(250), .milliseconds(750), .milliseconds(1500)]

        for (attempt, delay) in delays.enumerated() {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, epoch == deviceEpoch else { return }

            do {
                let snapshot = try await device.connect()
                guard epoch == deviceEpoch else { return }
                deviceState = .connected(snapshot)
                await refreshPlan()
                await restoreThumbnails(epoch: epoch)
                await autoSyncIfEnabled(epoch: epoch)
                return
            } catch {
                guard epoch == deviceEpoch else { return }
                // Another process holds the interface. Retrying cannot help and the message
                // names the culprit, so surface it at once.
                if case MTPError.interfaceBusy = error {
                    deviceState = .failed(error.localizedDescription)
                    return
                }
                if attempt == delays.count - 1 {
                    deviceState = Self.meansMTPNotUp(error)
                        ? .waitingForMTP
                        : .failed(error.localizedDescription)
                }
            }
        }
    }

    /// Errors that mean "the Kindle simply is not offering MTP yet" rather than a fault.
    private static func meansMTPNotUp(_ error: Error) -> Bool {
        switch error {
        case MTPError.deviceNotFound, MTPError.noMTPInterface, MTPError.endpointsNotFound: return true
        default: return false
        }
    }

    private func handleDetach() async {
        deviceAttached = false
        deviceEpoch += 1
        hasBackedUpThisSession = false
        mtpDeadline?.cancel()
        mtpDeadline = nil
        connectTask?.cancel()
        connectTask = nil
        syncCancellation?.cancel()

        // Written before the await: the actor can be blocked inside a synchronous execute()
        // for tens of seconds, and the toolbar must not keep claiming to be connected.
        let wasSyncing = syncProgress != nil
        deviceState = .disconnected
        setPlan(nil)
        syncProgress = nil
        isCancellingSync = false
        if wasSyncing { lastSyncSummary = "Sync interrupted — Kindle disconnected" }

        await device.disconnect()
    }

    var isConnected: Bool {
        if case .connected = deviceState { return true }
        return false
    }

    /// Connected to a Kindle mounted as a disk — the case that has an Eject.
    var isUSBDrive: Bool { deviceState.snapshot?.connection == .usbDrive }

    /// Unmounts a USB-drive Kindle, which is what makes it leave USB mode and index the books
    /// it was just sent. The session goes first so nothing of ours holds the volume open.
    ///
    /// Bookshelf holds nothing open on the volume between operations, so the session is left
    /// in place: on success the unmount notification detaches it, and on failure the Kindle
    /// simply stays connected while the alert says who is holding it.
    func eject() async {
        guard isUSBDrive, syncProgress == nil, !isEjecting, let url = await device.volumeURL else { return }
        isEjecting = true
        defer { isEjecting = false }
        lastSyncSummary = "Ejecting the Kindle…"
        do {
            try await VolumeEjector.eject(url)
            lastSyncSummary = "Kindle ejected — safe to unplug"
        } catch {
            lastSyncSummary = nil
            ejectAlert = error.localizedDescription
        }
    }

    /// Refresh (a Kindle already connected) or connect (one that isn't) — one action for the
    /// toolbar button and the status popover's retry, which both mean "the user asked, so a
    /// failure here is a real error" rather than the watcher's quieter `.waitingForMTP`.
    func refreshOrConnect() async {
        loadLibrary()
        if isConnected {
            await refreshPlan()
        } else {
            await connect()
        }
    }

    /// A connect the user asked for. Unlike the watcher path this reports a real error when
    /// it fails, because someone is waiting on an answer.
    func connect() async {
        guard hasLibrary else { return }
        let epoch = deviceEpoch
        deviceState = .connecting
        do {
            let snapshot = try await device.connect()
            guard epoch == deviceEpoch else { return }
            deviceState = .connected(snapshot)
            await refreshPlan()
            await restoreThumbnails(epoch: epoch)
            await autoSyncIfEnabled(epoch: epoch)
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }

    /// Puts back the cover thumbnails the Kindle deleted since the last connect. Quiet unless
    /// it actually did something; a failure here is not worth an error state.
    private func restoreThumbnails(epoch: Int) async {
        guard epoch == deviceEpoch, Preferences.shared.fixCoverThumbnails,
              deviceState.snapshot?.connection == .usbDrive
        else { return }
        let restored = (try? await device.restoreThumbnails(books: books)) ?? 0
        guard epoch == deviceEpoch, restored > 0 else { return }
        lastSyncSummary = "Covers restored on the Kindle: \(restored)"
    }

    /// Fires a sync right after a connect, when the user has asked for that in Settings ▸ Sync
    /// and there is actually something to send — an empty plan would just flash the overlay.
    private func autoSyncIfEnabled(epoch: Int) async {
        guard epoch == deviceEpoch, Preferences.shared.autoSyncOnConnect else { return }
        guard let plan, !plan.isEmpty else { return }
        await sync()
    }

    func disconnect() async {
        await handleDetach()
    }

    func refreshPlan() async {
        guard isConnected else { return }
        let epoch = deviceEpoch
        do {
            let fresh = try await device.plan(
                books: books,
                target: Preferences.shared.conversionTarget,
                convertPDFs: Preferences.shared.convertPDFs
            )
            guard epoch == deviceEpoch else { return }
            setPlan(fresh)
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }

    func cancelSync() {
        guard syncProgress != nil else { return }
        syncCancellation?.cancel()
        isCancellingSync = true
    }

    /// `only` limits the run to those books; `nil` syncs the whole library.
    func sync(only: Set<Book.ID>? = nil) async {
        guard isConnected, syncProgress == nil else { return }
        let epoch = deviceEpoch
        syncRun += 1
        let run = syncRun
        let flag = CancellationFlag()
        syncCancellation = flag
        isCancellingSync = false

        let planned = only.map { ids in pendingSends(in: ids).count } ?? plan?.send.count ?? 0
        syncProgress = SyncProgress(current: "Preparing…", index: 0, total: planned)
        defer {
            syncProgress = nil
            syncCancellation = nil
            isCancellingSync = false
        }

        // Books about to be converted on the way out get their AZW3 saved into the library
        // first, the way calibre does, so the library keeps it and the sync sends it as-is.
        // Only books in this run, and only AZW3 — a MOBI target stays a cache-only conversion.
        if Preferences.shared.saveConversionsToLibrary, Preferences.shared.conversionTarget == .azw3,
           let store {
            let ids = only ?? Set((plan?.send ?? []).map(\.book.id))
            let toConvert = (plan?.send ?? [])
                .filter { ids.contains($0.book.id) && $0.conversion == .azw3 }
                .map(\.book)
            if !toConvert.isEmpty {
                // Failures are reported by the sync itself, which meets the same books again.
                _ = await convertIntoLibrary(toConvert, store: store, flag: flag)
                guard epoch == deviceEpoch, !flag.isCancelled else {
                    loadLibrary()
                    if flag.isCancelled { lastSyncSummary = "Sync cancelled" }
                    return
                }
                loadLibrary()
                await refreshPlan()
            }
        }
        let books = self.books

        if Preferences.shared.backupBeforeFirstSync, !hasBackedUpThisSession {
            do {
                try await device.backupDocuments(to: Preferences.shared.backupDirectory) { [weak self] name, index, total in
                    Task { @MainActor in
                        guard let self, self.syncRun == run else { return }
                        self.syncProgress = SyncProgress(current: "Backing up \(name)", index: index, total: total)
                    }
                }
                guard epoch == deviceEpoch else { return }
                hasBackedUpThisSession = true
            } catch {
                // The whole point of a backup is to have one before writing anything, so a
                // failure here ends the sync rather than proceeding without it.
                guard epoch == deviceEpoch else { return }
                deviceState = .failed(error.localizedDescription)
                return
            }
        }

        do {
            let done = try await device.sync(
                books: books,
                only: only,
                target: Preferences.shared.conversionTarget,
                convertPDFs: Preferences.shared.convertPDFs,
                pruneCache: Preferences.shared.pruneCacheAfterSync,
                fixThumbnails: Preferences.shared.fixCoverThumbnails,
                shouldStop: { flag.isCancelled }
            ) { [weak self] progress in
                Task { @MainActor in
                    // Progress hops are enqueued, not awaited, so one can land after this
                    // run has already finished and strand the overlay. Drop those.
                    guard let self, self.syncRun == run else { return }
                    self.syncProgress = SyncProgress(
                        current: progress.item.filename,
                        index: progress.index,
                        total: progress.total
                    )
                }
            }
            guard epoch == deviceEpoch else { return }
            // A USB-drive Kindle only picks new books up once it is ejected.
            let ejectHint = isUSBDrive && !done.send.isEmpty ? " — eject the Kindle to see them" : ""
            let sent = done.send.count - done.skipped.count
            var notes = ""
            if !done.sentAsPDF.isEmpty { notes += " — \(done.sentAsPDF.count) stayed PDF (no text to convert)" }
            if !done.skipped.isEmpty { notes += " — could not convert: \(done.skipped.joined(separator: ", "))" }
            lastSyncSummary = flag.isCancelled
                ? "Sync cancelled"
                : (done.send.isEmpty ? "Everything was up to date" : "Books sent: \(sent)\(ejectHint)") + notes
            deviceState = .connected(try await device.snapshot())
            await refreshPlan()
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }

    /// Removes a book's file from the device. `.sdr` folders — reading progress, highlights —
    /// are never touched.
    func removeFromDevice(_ books: [Book]) async {
        guard isConnected, !books.isEmpty else { return }
        let epoch = deviceEpoch
        do {
            let removed = try await device.remove(books: books)
            guard epoch == deviceEpoch else { return }
            lastSyncSummary = removed > 0
                ? "Removed from device: \(removed)"
                : "Those books were not on the device"
            await refreshPlan()
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }

    /// When this book's copy arrived on the Kindle; `nil` when it is not there or no Kindle is
    /// connected.
    func onDeviceSince(_ book: Book) -> Date? {
        plan?.onDeviceSince[book.uuid]
    }

    /// Files on the Kindle no library book claims, best known name first. Empty without a plan.
    var orphans: [DeviceFile] {
        (plan?.orphans ?? []).sorted {
            orphanTitle($0).localizedStandardCompare(orphanTitle($1)) == .orderedAscending
        }
    }

    func orphanTitle(_ file: DeviceFile) -> String {
        plan?.orphanDetails[file.filename]?.title
            ?? ((file.filename as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    func orphanAuthors(_ file: DeviceFile) -> String? {
        let authors = plan?.orphanDetails[file.filename]?.authors ?? []
        return authors.isEmpty ? nil : authors.joined(separator: ", ")
    }

    func requestOrphanDeletion(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        if Preferences.shared.confirmDeviceRemoval {
            pendingOrphanDeletion = paths
        } else {
            Task { await deleteOrphans(paths) }
        }
    }

    /// Deletes files from the Kindle that are not in the library. `.sdr` folders stay.
    func deleteOrphans(_ paths: [String]) async {
        guard isConnected, syncProgress == nil, !paths.isEmpty else { return }
        let epoch = deviceEpoch
        do {
            let deleted = try await device.deleteOrphans(paths, books: books)
            guard epoch == deviceEpoch else { return }
            orphanSelection.subtract(paths)
            lastSyncSummary = "Deleted from the Kindle: \(deleted)"
            deviceState = .connected(try await device.snapshot())
            await refreshPlan()
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }

    /// Finder can show files on a USB-drive Kindle; over MTP there is nothing to reveal.
    func revealOnKindle(_ paths: [String]) async {
        guard isUSBDrive, let volume = await device.volumeURL else { return }
        let documents = volume.appending(path: "documents")
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { documents.appending(path: $0) })
    }

    /// Queues the device-removal confirmation, or skips straight to it when the user has
    /// turned that dialog off in Settings ▸ General.
    func requestRemoval(_ books: [Book]) {
        guard !books.isEmpty else { return }
        if Preferences.shared.confirmDeviceRemoval {
            pendingRemoval = books
        } else {
            Task { await removeFromDevice(books) }
        }
    }

    /// What the current plan would send for `ids` — books already on the device or unsupported
    /// drop out, so this is empty when there is nothing to send among them.
    func pendingSends(in ids: Set<Book.ID>) -> [SendItem] {
        guard !ids.isEmpty else { return [] }
        return (plan?.send ?? []).filter { ids.contains($0.book.id) }
    }

    /// The selection's share of the plan. Non-empty is what switches the toolbar's Send
    /// button from the whole library to the selection.
    var selectedSends: [SendItem] { pendingSends(in: selection) }

    /// Sends just these books; the table's context menu and Device ▸ Send Selected use it.
    func send(_ books: [Book]) {
        Task { await sync(only: Set(books.map(\.id))) }
    }

    /// The current table selection resolved against `books` — what the Library and Device
    /// menus act on, same as the table's own context menu.
    var selectedBooks: [Book] {
        books.filter { selection.contains($0.id) }
    }

    // MARK: - Conversion

    /// The format Convert to AZW3 reads from — the same order the sync's own conversion uses.
    static func conversionSource(for book: Book) -> BookFormat? {
        for name in convertibleFormats {
            if let format = book.format(name) { return format }
        }
        return nil
    }

    /// Books Convert to AZW3 would act on: something convertible, and no AZW3 yet.
    func convertible(_ books: [Book]) -> [Book] {
        books.filter { $0.format("AZW3") == nil && Self.conversionSource(for: $0) != nil }
    }

    /// calibre's Convert, for AZW3 only: the result is stored in the book's own folder and
    /// listed in metadata.db as a format of the book, so it shows up in calibre too and the
    /// sync sends it as-is rather than converting on the fly. The book's uuid goes in as its
    /// ASIN, same as the sync's conversion, so the cover fix works for it.
    func convertToAZW3(_ chosen: [Book]) async {
        guard let store, syncProgress == nil else { return }
        let candidates = convertible(chosen)
        guard !candidates.isEmpty else {
            lastSyncSummary = "Nothing to convert — already AZW3, or no EPUB, PDF, FB2 or CBZ"
            return
        }

        let flag = CancellationFlag()
        syncCancellation = flag
        isCancellingSync = false
        defer {
            syncProgress = nil
            syncCancellation = nil
            isCancellingSync = false
        }

        let (converted, failures) = await convertIntoLibrary(candidates, store: store, flag: flag)
        loadLibrary()
        var summary = flag.isCancelled ? "Conversion cancelled — " : ""
        summary += "Converted to AZW3: \(converted)"
        if !failures.isEmpty { summary += ", failed: \(failures.count) (\(failures[0]))" }
        lastSyncSummary = summary
        await refreshPlan()
    }

    /// Converts each book's EPUB/FB2/CBZ to AZW3 and adds it to the library as a format of the
    /// book, reporting through the sync overlay. Shared by Convert to AZW3 and by a sync with
    /// Settings ▸ Conversion ▸ "Save converted books to the library" on. The caller owns the
    /// overlay's lifecycle and reloads the library afterwards.
    private func convertIntoLibrary(
        _ candidates: [Book],
        store: CalibreLibraryStore,
        flag: CancellationFlag
    ) async -> (converted: Int, failures: [String]) {
        let root = libraryRoot
        var converted = 0
        var failures: [String] = []
        for (index, book) in candidates.enumerated() {
            guard !flag.isCancelled, let source = Self.conversionSource(for: book) else { break }
            syncProgress = SyncProgress(current: "Converting \(book.title)", index: index, total: candidates.count)

            let input = book.url(of: source, in: root)
            let asin = book.uuid
            do {
                // The writers are pure and CPU-bound: off the main actor, one book at a time.
                let details = EbookMetadata(book: book)
                let output = try await Task.detached(priority: .userInitiated) {
                    let directory = FileManager.default.temporaryDirectory
                        .appending(path: "bookshelf-convert-\(UUID().uuidString)")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let converted = try Converter.convert(
                        input, to: directory.appending(path: "book.azw3"), target: .azw3, asin: asin
                    )
                    // The source knows its own title; the library may know a better one.
                    if let patched = MOBIMetadataPatcher.patched(try Data(contentsOf: converted), with: details) {
                        try patched.write(to: converted, options: .atomic)
                    }
                    return converted
                }.value
                defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
                _ = try store.addFormat(fileAt: output, to: book)
                converted += 1
            } catch {
                failures.append("\(book.title): \(error.localizedDescription)")
            }
        }
        return (converted, failures)
    }

    /// File types that can be deleted from these books, with the books each applies to. A
    /// book's only file is never offered.
    func deletableFormats(of books: [Book]) -> [FormatDeletion] {
        let candidates = books.filter { $0.formats.count > 1 }
        return Set(candidates.flatMap { $0.formats.map(\.format) }).sorted().map { name in
            FormatDeletion(format: name, books: candidates.filter { $0.format(name) != nil })
        }
    }

    func deleteFormat(_ deletion: FormatDeletion) async {
        guard let store, syncProgress == nil else { return }
        var deleted = 0
        var failure: String?
        for book in deletion.books {
            do {
                try store.removeFormat(deletion.format, from: book)
                deleted += 1
            } catch {
                failure = "\(book.title): \(error.localizedDescription)"
            }
        }
        loadLibrary()
        lastSyncSummary = failure.map { "Could not delete \(deletion.format) — \($0)" }
            ?? "\(deletion.format) moved to the Trash: \(Plural.books(deleted))"
        await refreshPlan()
    }

    func revealInFinder(_ books: [Book]) {
        let urls = books.map { libraryRoot.appending(path: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// Pulls documents/ down to `Preferences.shared.backupDirectory`, reported through the same
    /// overlay a sync uses. Device ▸ Back Up Device… — separate from the "back up before first
    /// sync" setting, which runs the same call from inside `sync()` instead.
    func backUpDevice() async {
        guard isConnected, syncProgress == nil else { return }
        let epoch = deviceEpoch
        syncRun += 1
        let run = syncRun
        let directory = Preferences.shared.backupDirectory
        syncProgress = SyncProgress(current: "Preparing…", index: 0, total: 0)
        defer { syncProgress = nil }

        do {
            try await device.backupDocuments(to: directory) { [weak self] name, index, total in
                Task { @MainActor in
                    guard let self, self.syncRun == run else { return }
                    self.syncProgress = SyncProgress(current: name, index: index, total: total)
                }
            }
            guard epoch == deviceEpoch else { return }
            hasBackedUpThisSession = true
            lastSyncSummary = "Backed up to \(directory.path(percentEncoded: false))"
        } catch {
            guard epoch == deviceEpoch else { return }
            deviceState = .failed(error.localizedDescription)
        }
    }
}

enum BookStatus {
    case synced
    case pending
    case willConvert
    case unsupported
    case unknown

    var symbol: String {
        switch self {
        case .synced: return "checkmark.circle.fill"
        case .pending: return "arrow.up.circle"
        case .willConvert: return "wand.and.sparkles"
        case .unsupported: return "exclamationmark.triangle"
        case .unknown: return "circle.dotted"
        }
    }

    var help: String {
        switch self {
        case .synced: return "On device"
        case .pending: return "Will be sent"
        case .willConvert: return "Will be converted and sent"
        case .unsupported: return "The Kindle cannot open this format and it cannot be converted"
        case .unknown: return "Device not connected"
        }
    }
}

// MARK: - Import

extension AppModel {
    struct ImportSummary: Sendable {
        var added: [String] = []
        var formatsAdded: [String] = []
        var duplicates: [String] = []
        var failures: [String] = []

        var isEmpty: Bool {
            added.isEmpty && formatsAdded.isEmpty && duplicates.isEmpty && failures.isEmpty
        }

        var message: String {
            var lines: [String] = []
            if !added.isEmpty { lines.append("Added: \(added.count)") }
            if !formatsAdded.isEmpty { lines.append("Formats added to existing books: \(formatsAdded.count)") }
            if !duplicates.isEmpty {
                lines.append("Already in the library: \(duplicates.count)\n  " + duplicates.prefix(5).joined(separator: "\n  "))
            }
            if !failures.isEmpty {
                lines.append("Failed: \(failures.count)\n  " + failures.prefix(5).joined(separator: "\n  "))
            }
            return lines.joined(separator: "\n")
        }
    }

    static let importableExtensions = ["epub", "azw3", "azw", "mobi", "prc", "pdf", "cbz", "fb2", "txt"]

    /// Reads metadata out of each file, then files it into the calibre library.
    /// A book that is already there gains the new format instead of a second entry.
    func importFiles(_ urls: [URL]) {
        guard let store else { return }
        var summary = ImportSummary()
        var imported: Set<Book.ID> = []

        for url in urls where Self.importableExtensions.contains(url.pathExtension.lowercased()) {
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

            let metadata = EbookReader.metadata(of: url)
            let newBook = NewBook(
                title: metadata.title,
                authors: metadata.authors,
                publisher: metadata.publisher,
                published: metadata.published,
                comments: metadata.comments,
                isbn: metadata.isbn,
                tags: metadata.tags,
                series: metadata.series,
                seriesIndex: metadata.seriesIndex ?? 1,
                cover: metadata.cover
            )

            do {
                let format = url.pathExtension.uppercased()
                if let existing = try store.duplicate(ofTitle: newBook.title, authors: newBook.authors) {
                    if existing.format(format) == nil {
                        _ = try store.addFormat(fileAt: url, to: existing)
                        imported.insert(existing.id)
                        summary.formatsAdded.append("\(existing.title) (+\(format))")
                    } else {
                        summary.duplicates.append(existing.title)
                    }
                } else {
                    let book = try store.add(fileAt: url, metadata: newBook)
                    imported.insert(book.id)
                    summary.added.append(book.title)
                }
            } catch {
                summary.failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        importSummary = summary
        loadLibrary()
        Task { await convertImported(imported) }
    }

    /// Gives newly added books their AZW3 right away, under the same settings a sync follows.
    /// While a sync is running they are left for the next one, which converts what it sends.
    private func convertImported(_ ids: Set<Book.ID>) async {
        let preferences = Preferences.shared
        let candidates = convertible(books.filter { ids.contains($0.id) }).filter {
            preferences.convertPDFs || Self.conversionSource(for: $0)?.format.uppercased() != "PDF"
        }
        if preferences.saveConversionsToLibrary, preferences.conversionTarget == .azw3,
           syncProgress == nil, !candidates.isEmpty {
            await convertToAZW3(candidates)
        } else {
            await refreshPlan()
        }
    }
}
