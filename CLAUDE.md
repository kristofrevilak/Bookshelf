# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Bookshelf is a fork of Octavo (github.com/artemnovichkov/Octavo, MIT) that adds USB-drive Kindles,
the cover-thumbnail fix and Convert to AZW3. Two things keep Octavo's name on purpose: the on-device
manifest `documents/.octavo.json`, so either app can sync the same Kindle, and the legacy
`org.octavo.Octavo` defaults suite, read once as a fallback for the remembered library.

Bookshelf — a native macOS replacement for calibre (1 GB) whose job is syncing an ebook library to a
Kindle Paperwhite 12 and editing metadata. SwiftPM package, no external dependencies: MTP is written
directly on IOUSBHost, SQLite and zlib come from the SDK. The built `.app` is ~3.8 MB: 1.7 MB of it is
the original binary, then `Bookshelf.icns`, then the AZW3/KF8 writer.

Two icons exist side by side, drawn by sibling scripts from the same sheet/dog-ear geometry:
`Resources/Bookshelf.icns` (`make-icon.swift`), which `make-app.sh`'s release build embeds, and
`Resources/Bookshelf.icon` (`make-liquid-icon.swift`), a Liquid Glass `.icon` bundle — icon.json plus
a transparent-background glyph PNG in `Assets/`, editable in Icon Composer.app (ships inside
Xcode 26) — which only the Tuist-generated `Bookshelf.xcworkspace` target consumes, via
`ASSETCATALOG_COMPILER_APPICON_NAME` in `Project.swift`. The plate is not rasterized for the
`.icon`: its gradient is `fill`/`fill-specializations` in icon.json, and the system renders the
rounded-square mask, glass material and specular sheen around the one foreground glyph layer.

It operates **in place on the user's real calibre library** at `~/Calibre Library` (42 books) — same
`metadata.db`, same folder layout, so calibre keeps working alongside it.

**calibre the application is not required.** `CalibreLibraryStore.create(at:)` lays down calibre's
own schema (`CalibreSchema.sql`, copied verbatim from `metadata_sqlite.sql`, `user_version=26`), so
a library Bookshelf made opens in calibre later with no migration. Which library is open is resolved by
`LibraryLocation`: the path remembered under `LibraryRoot` in the `com.kristofrevilak.Bookshelf` defaults suite
(a suite, not `.standard`, so the CLIs see what the app sees), else `~/Calibre Library` if it exists,
else nothing — and *nothing* is the welcome screen (`AppModel.LibraryState.needsSetup`), which is
deliberately distinct from `.failed`: one offers to create a library, the other reports a broken one.

## Commands

```sh
swift build                              # libraries + CLIs
swift test                               # whole suite, offline: the catalogue tests are skipped
BOOKSHELF_NETWORK_TESTS=1 swift test        # …including the three tests that hit the live catalogues
swift test --filter convertsEPUB         # one test (regex on the test function name, not a shell glob)
./Scripts/make-app.sh                    # build/Bookshelf.app (release build + bundle + ad-hoc sign)
BOOKSHELF_VERSION=1.2 BOOKSHELF_BUILD=7 ./Scripts/make-app.sh   # what the release workflow does
open build/Bookshelf.app
swift Scripts/make-icon.swift            # redraws Resources/Bookshelf.icns; only after changing artwork
swift Scripts/make-liquid-icon.swift     # redraws Resources/Bookshelf.icon (Liquid Glass); only after changing artwork
open Package.swift                       # opens the package in Xcode; the Bookshelf scheme runs, but without a bundle
tuist generate                           # builds Bookshelf.xcworkspace from Project.swift: Bookshelf runs as a real .app (bundle id, Info.plist, Resources/Bookshelf.icon) + one scheme per test target; gitignored, rerun after Project.swift/Package.swift changes
```

CLIs, all of which talk to a connected Kindle:

```sh
.build/debug/mtpprobe                    # USB descriptors, MTP session, device contents — read-only
.build/debug/mtpprobe --ls system        # list a folder;  --cat path  dumps a file to stdout
.build/debug/mtpprobe --push f  --rm n   # write/delete a single file in documents/
.build/debug/bookshelf-sync                 # dry run: what a sync would do, writes nothing
.build/debug/bookshelf-sync --apply         # real sync (pulls a documents/ backup first unless --no-backup)
.build/debug/bookshelf-sync --library PATH  # a library other than the resolved one
.build/debug/bookshelf-sync --format mobi   # override Settings ▸ Conversion for one run
.build/debug/bookshelf-convert book.epub    # conversion alone (--format azw3|mobi; default is the app's setting)
```

**The MTP interface is claimed exclusively.** While Bookshelf.app runs, every CLI fails with "The MTP
interface is busy in another process", and vice versa. `pkill -x Bookshelf` before using the CLIs.

### Releasing

`.github/workflows/release.yml` fires on a `v*` tag, or by hand from the Actions tab (Release ▸
Run workflow, with a version — gh then creates the tag at that commit; tag pushes are blocked from
Claude's cloud sessions, so this is the route there): it stamps the tag into the bundle through
`BOOKSHELF_VERSION`, archives with `ditto -c -k --keepParent` (plain `zip` drops the xattrs an ad-hoc
signature relies on), re-verifies the unpacked copy, and publishes the zip plus a CLI tarball and
`SHA256SUMS.txt`. It is **not idempotent** — a failed run after the tag was pushed needs
`gh release delete <tag> --yes` and the tag deleted on both sides before re-tagging. Both workflows
pin `runs-on: macos-26`; an unpinned `macos-latest` would let the toolchain move between a green CI
run and a release build. Signing depends on the repo's secrets. With all five — `DEVELOPER_ID_P12_BASE64`,
`DEVELOPER_ID_P12_PASSWORD`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` — the app is signed with a
Developer ID (hardened runtime, secure timestamp), notarized, stapled and checked with
`spctl --assess`; it trusts notarytool's JSON `status`, not its exit code. Without them
(`HAS_SIGNING` false — the case for this fork) the app is ad-hoc signed and not notarized, so the
first launch needs right-click ▸ Open. `make-app.sh` signs with `BOOKSHELF_SIGN_IDENTITY` when set
and ad-hoc otherwise, so local builds need no certificate. The CLI tarball is never notarized, so
its binaries need `com.apple.quarantine` cleared.

CI turns compiler errors into GitHub annotations (`Scripts/ci-annotate.sh`) and posts the app size
as a notice, so both can be read from the run page or the API without the raw log.

## Architecture

```
MTPKit        PTP/MTP over IOUSBHost: transport, container codec, session, operations, hotplug watcher
CalibreLibrary  read/write metadata.db in calibre's schema, book import, metadata.opf
KindleFormat  zip reader, metadata parsers (EPUB/MOBI/FB2/PDF/CBZ), AZW3/KF8 + MOBI 6 writers, converters
MetadataFetch Open Library + FantLab + Google Books
SyncEngine    library↔device diff, on-device manifest, conversion cache, transfer, cover thumbnails;
              KindleStorage: MTPKindleStorage (MTP) and VolumeKindleStorage (mounted USB drive)
Bookshelf        SwiftUI app (AppModel + DeviceController actor)
```

Dependency direction is one-way: `Bookshelf → SyncEngine → {MTPKit, CalibreLibrary, KindleFormat}`.
`CalibreLibrary` deliberately knows nothing about ebook formats — the caller reads metadata with
`KindleFormat` and hands over a `NewBook`.

The toolbar carries no device text. `DeviceStatusButton` (`Views/DeviceStatusButton.swift`) renders
`DeviceController.State` as one fixed-width, state-tinted glyph; the name/space/error detail that
used to sit inline in the toolbar lives in its popover instead, so `.failed` vs `.waitingForMTP` is
now a tint difference (orange vs secondary), not a wording one — `.failed` is still reserved for
actionable errors, per the rule above.

`DeviceStatusButton`'s neighbour, the Send button, follows the selection only when the selection
has something to send (`AppModel.selectedSends`), and the whole library otherwise — so clicking an
already-synced book to read its details never takes the full sync away. A selection-only run goes
through `sync(only:)`, which still hands `DeviceController.sync` the *whole* library: cache pruning
keeps exactly what `books` would produce, so passing just the selection would delete every other
book's cached conversion.

### Two ways a Kindle attaches

`SyncEngine` never talks to MTP directly any more; it holds a `KindleStorage`. `MTPKindleStorage`
wraps the session exactly as the engine used it before. `VolumeKindleStorage` is a Kindle mounted
as a disk — the Kindle 10th generation (firmware 5.18.1) and everything before the MTP models —
and is plain file I/O on `/Volumes/Kindle`. `DeviceController.connect()` prefers a mounted Kindle
(`KindleVolume.mounted()`) and falls back to MTP; `bookshelf-sync` does the same.

Drive-mode details that matter: writes go to a hidden `.…bookshelf-part` temp file, fsync, then a
rename, so a pulled cable never leaves a truncated book under its real name; AppleDouble `._name`
files and `.DS_Store` are hidden from listings (they would otherwise show as orphans) and a book's
`._` companion is deleted with it; a volume only counts as a Kindle with `documents/` *and*
`system/` plus the name "Kindle" or `system/version.txt`. The app learns about mounts from
`VolumeWatcher` (NSWorkspace mount notifications, initial scan included, like `USBWatcher`), and
`AppModel.mountedKindle` stops the MTP deadline from reporting "not ready" for a Kindle that never
offers MTP. A drive-mode Kindle only indexes new books once ejected, hence `AppModel.eject()`.
**Subfolders.** calibre's Kindle driver files books as `documents/Author Sort/Title - Author.azw3`,
so on a USB drive `DeviceFile.filename` is a path relative to `documents/` and the listing walks two
levels down — skipping `.sdr` sidecars, hidden folders and the Kindle's own `Downloads/` and
`dictionaries/`, which are never written either (`checkDocumentPath`). calibre's `metadata.calibre`
entries keep their nested `lpath`. MTP stays flat (`supportsSubfolders` false): a nested manifest
name never matches there, and the planner sends under our own flat name instead. New books are
always written flat; a re-send of a calibre book goes back to its author folder.

**Matching by ASIN.** `SyncEngine.reconciledManifest(books:)` is what every plan, sync and removal
starts from: the manifest, plus books found by the ASIN (EXTH 113 = book uuid, written by calibre and
by us) in files no entry claims. It only reads when partial reads are cheap (`readsPartially`, USB
drive) and only unclaimed files, so a settled device reads nothing. Without it, books calibre sent
but never recorded would be sent a second time and show up twice.

**Format upgrades only for our own conversions.** `needsRetarget` fires only when the manifest
entry's `format` is a convertible source (EPUB/FB2/CBZ), i.e. Bookshelf converted that copy. A copy
calibre made or one found by matching records the device file's own format and is left alone even
if the library has only an EPUB: replacing it is a new file, and the user's reading progress is
the reason not to. (Octavo retargeted calibre's MOBIs to AZW3; Bookshelf deliberately does not.)

**What gets sent.** `SyncEngine.sendChoice`: KFX/AZW3/AZW as they are; else EPUB/FB2/CBZ converted
to the target, even when a MOBI, PDF or TXT is also there; else those as they are. With Settings ▸
Conversion ▸ "Save converted books to the library" (on by default, AZW3 target only),
`AppModel.sync` first converts the run's to-be-converted books into the library
(`convertIntoLibrary`, shared with Convert to AZW3), reloads, re-plans, then syncs — so the AZW3
is a real format and goes out as-is. Already-sent books are untouched (see retargeting above).

Books are also converted when they are added (`AppModel.convertImported`), under the same settings.
PDF ranks below MOBI and is skipped with "Convert PDFs" off. A PDF that will not convert (a scan)
goes over as a PDF (`SyncPlan.sentAsPDF`); any other failure leaves that book out (`skipped`) rather
than stopping the sync.

**Details.** The Kindle shows the file's own metadata, so library edits must be written into the file:
`MOBIMetadataPatcher` rebuilds record 0 and copies every other record verbatim. Outgoing books are
patched on send. For a copy already on the Kindle an edit plans a `.details` item, which patches the
*device's* file in place — same name, same ASIN, same text — so reading positions hold and calibre's
copies are never swapped for a new conversion. `isStale` is split into `contentChanged` (send a new
file) and `editedSince`. Entries without `detailsWritten` are compared with the file's own title and
authors. PDFs and TXTs hold no details the Kindle reads, so an edit does not re-send them.

**PDFs.** `PDFConverter` (PDFKit, Core Graphics) extracts; `PDFLayout` infers structure and is pure,
so it is tested with made-up lines. Its thresholds were tuned on 22 real PDFs with
"paragraphs starting in lower case" as the error measure. Pictures are found by scanning the page's
operators and rendered from the page, which sidesteps every PDF image codec. No OCR.

**Deleting a file type.** `CalibreLibraryStore.removeFormat` moves one format to the Trash (never a
book's last one) without touching `last_modified`. `contentChanged` then ignores a copy whose source
format is gone from the library, so the Kindle's copy is not replaced by a new conversion.

**Dates.** The library table's "Added" is calibre's `timestamp`. "On Kindle" comes from
`SyncPlan.onDeviceSince`: the manifest's `sentAt` for our sends, else the device file's
modification date (calibre's copy time). Our writes stamp the file with the send time.

**Orphans.** `SyncPlan.orphans` are device files no book claims, minus the Kindle's own
(`My Clippings.txt`) and our manifest; `orphanDetails` holds the title/authors read from each one's
record 0 (USB drive only). "On device" lists them under the library's books
(`OrphanFilesView`) for cleanup; `SyncEngine.deleteOrphans` re-plans and refuses anything that is
not an orphan any more, and never touches `.sdr` folders.

The USB-drive path is covered end to end by `USBDriveTests`, against a temp folder laid out like
the Kindle's volume — no device needed.

### Cover thumbnails

A sideloaded book with an ASIN and cdetype EBOK is filed as a store book: the firmware drops the
thumbnail it made from the embedded cover and fetches one from Amazon by ASIN, which fails, so the
cover goes grey. calibre's fix, reproduced in `Thumbnails.swift`: write
`system/thumbnails/thumbnail_<ASIN>_<cdetype>_portrait.jpg` (330 px high), keep a copy in
`~/Library/Caches/Bookshelf/thumbnails`, record the name in the manifest entry, and put it back on
every connect. The writers now stamp the book uuid as ASIN (EXTH 113 and 504), as calibre does;
`ConversionCache.revision` was bumped to 2 for it, so old cached conversions are not reused.
On connect only already-recorded thumbnails are restored (no write to `documents/`); during a sync
books without one get it too, named from the ASIN read out of the first 256 KB of the device file.
USB-drive Kindles only — `MTPKindleStorage.supportsThumbnails` is false until checked on a device.

### Concurrency

`MTPTransport`/`MTPSession`/`SyncEngine` are not Sendable and must never cross a concurrency
boundary. They are created and used exclusively inside `DeviceController` (an actor); everything the
UI receives back is a Sendable value type. `AppModel` is `@MainActor @Observable`.

### Connection lifecycle

Connection is **notification-driven, not polled and not one-shot**. `USBWatcher.events()` wraps
`IOServiceAddMatchingNotification` and yields an `AsyncStream` of `.deviceAttached` / `.mtpReady` /
`.detached`; `AppModel.watchDevice()` consumes it for the lifetime of the window. The watcher's
initial arming drain reports hardware that is already plugged in, so **launch-time connect and
hot-plug are the same code path** — there is no separate "connect on appear".

Two things here cost time to work out:

- **The vendor filter must live under `kIOPropertyMatchKey`.** `IOServiceMatching("IOUSBHostDevice")`
  with `idVendor` set at the *top* level of the dictionary matches nothing at all — silently, with
  `KERN_SUCCESS` and an empty iterator. `IOUSBHostDevice`/`IOUSBHostInterface` do not implement the
  old IOUSBFamily behaviour of honouring `idVendor` there. Verified both ways against the device.
- **An iterator from `IOServiceAddMatchingNotification` is not armed until it has been emptied once.**
  Every registration is followed by a drain, and the matched drains call the same instance methods
  the callbacks do, so the two cannot drift apart.

`.mtpReady` comes from watching the *interface*, not just the device, because
`kIOMatchedNotification` on the device fires before its interfaces are published. Interface entries
carry `idVendor` too, which is what makes that possible.

`DeviceController.State.failed` no longer means "no Kindle" — that is `.disconnected`, and a Kindle
that is present but charge-only or locked is `.waitingForMTP` (grey, informational). `.failed` is
reserved for actionable errors, chiefly `interfaceBusy`, which is reported immediately without retry
because retrying cannot help.

`AppModel.deviceEpoch` is bumped on every detach; every post-`await` mutation in `connect`/`sync`/
`refreshPlan` is fenced with `guard epoch == deviceEpoch`. This is what stops a cable pull during a
transfer from showing both a transfer error and "Kindle not connected" — detach always wins.

### Sync state

Lives on the device in `documents/.octavo.json`, keyed by calibre book uuid. On first run Bookshelf
adopts calibre's own `metadata.calibre` from the storage root so books already there are not
re-uploaded.

`SyncEngine.isStale` decides re-sends from three signals: the device file differs from what the
manifest recorded, the library file changed size, or the book's metadata was edited after sending.
**Never compare the device file size to the library file size directly** — calibre rewrites EXTH
metadata during transfer, so its copies are a few bytes larger than the library original.

## Hard-won constraints

These cost debugging time; do not rediscover them.

- **calibre's schema triggers call Python functions.** `books_insert_trg`, `books_update_trg`,
  `series_insert_trg` and `series_update_trg` call `title_sort()` and `uuid4()`. Any process writing
  to `metadata.db` must register its own implementations (`CalibreFunctions.register`) or every
  INSERT/UPDATE fails with "no such function". Avoid the `tag_browser_filtered_*` views, which also
  need `books_list_filter`/`concat`/`sortconcat` — they are *created* fine by `CalibreSchema` (SQLite
  only stores a view's text), they just cannot be queried.
- **The schema goes in through `SQLiteDatabase.execute`, never `prepare`.** `execute` is
  `sqlite3_exec`, the one multi-statement path; `prepare` passes a nil tail pointer, so it would
  silently run `CREATE TABLE authors` and drop the other 640 lines.
- **MOBI header offsets were recovered by scanning reference files**, not from documentation — see
  `MOBIHeader`. Two of them are traps: DRM offset/count at `0x98`/`0x9C` (four bytes off and the
  Kindle treats the book as encrypted, reporting "Unable to open item"), and the NCX index at `0xE4`,
  which must be `0xFFFFFFFF` when absent because `0` points at the header record. The writer
  addresses the header by offset rather than appending sequentially, precisely to prevent shifts.
- **Conversion targets AZW3/KF8 by default; MOBI 6 is a fallback**, chosen in Settings ▸ Conversion
  or with `--format` on either CLI. MOBI 6 stays because firmware 5.19.5 was verified on the device
  to open it and it has no index structures to get wrong — but it drops every stylesheet, which is
  the whole reason AZW3 is the default.
- **The KF8 format was recovered by decoding calibre's own AZW3 files**, not from documentation, and
  `Tests/KindleFormatTests/KF8File.swift` is the reader that did it. It is proved against all 30
  corpus AZW3 files (`KF8CorpusTests`) *before* it is pointed at our own output (`KF8WriterTests`);
  keep that ordering, because a validator that only agrees with the writer it validates proves
  nothing. Four things there are not what their names suggest:
  a chunk index entry's **name is an insert position biased by its skeleton's flow offset**;
  chunk tag 6's first value counts chunk bytes **within the current section**, resetting at each;
  calibre writes every skeleton tag **twice** (`[n, n]`, `[start, len, start, len]`) and we write
  it once, which the control byte makes legal; and INDX varints set the high bit on the **last**
  byte, the opposite of most varint encodings.
- **`kindle:pos:fid:XXXX:off:YYYYYYYYYY` links are patched in after chunking**, which is why
  `KF8Markup` writes a fixed-width placeholder first. Filling it in must not move a single byte or
  every offset already recorded goes wrong.
- **Text records are exactly 4096 uncompressed bytes, never fewer.** The reader locates flow
  offset N by dividing by that size, so a short record drifts every index after it. Bookshelf did
  ship records shortened to UTF-8 character boundaries once: a Cyrillic book rendered from the
  middle of a tag (`div>` visible on screen) and could not be paged, while an ASCII book looked
  fine. `RecordSizeInvariantTests` runs the same assertions over calibre's files and ours.
- **The extra-record-data flags live in the low half of the word at `0xE0`, and must agree with
  what `textRecords` actually appends.** Bit 0 is the multibyte-overlap trailer: when a character
  straddles the end of a record, that record repeats the *next* record's leading continuation
  bytes, then a count byte. Bit 1 is a trailing byte sequence, which neither writer emits — TBS
  feeds the progress machinery, not rendering. Claiming trailers that are absent eats content;
  omitting the claim for trailers that are present feeds the reader garbage.
- **MOBI 6 output changed with the AZW3 work and has not been checked on the device since.**
  It shares `MOBIRecord0`, so the record-size, extra-data-flags and FCIS fixes apply to it too.
  The new bytes are strictly better formed than what shipped before — the old writer claimed
  trailers it never wrote — but "better formed" is not "verified". Check it on the Kindle before
  relying on it as the fallback.
- **The conversion cache is keyed on the source file only** — uuid, size, mtime. Changing the
  converter itself invalidates nothing, so a re-sync silently reuses output built by the old code.
  `rm -rf ~/Library/Caches/Bookshelf/converted` after touching a writer, or you will test the last
  build. The same goes for the manifest: an unchanged library file is never re-sent, so forcing a
  re-send means deleting the file off the device first.
- **The NCX index stores entries breadth-first by depth, names them in hex, and gives a parent a
  length spanning its whole subtree** — not reading order, not decimal, not up to its first child.
  All three came off calibre's files; `NCXStructureTests` holds ours and theirs to the same rules.
- **`fcisRecord` is 52 bytes.** It was 44 for a long time — two fields short, one constant wrong
  — which no Mac-side check notices.
- The device is jailbroken with dead leftovers (`jb.sh`, `patchedUks.sqsh`, `mesquito/`) — the OTA to
  5.19.5 killed the exploit, so KOReader is not an option.

## Device safety rules

Enforced in code, not by convention — keep them that way:

- Writes go **only** under `documents/`, and every name passes `KindleStorageGuard.checkDocumentName`
  (no path separators, no `..`, never `*.bin` — a `.bin` in the storage root is what the Kindle
  treats as a firmware update). The single exception is a cover thumbnail into
  `system/thumbnails/`, whose name must match `thumbnail_<id>_<TYPE>_portrait.jpg` exactly.
- `.sdr` folders (reading progress, annotations, highlights) are never deleted; orphan detection
  skips folders entirely, and book removal is only ever an explicit user action. The app's
  "Remove from device" goes through `DeviceController.remove(bookUUIDs:)`, which resolves filenames
  from the manifest and deletes via `delete(filename:)` — and that only ever matches non-folder
  entries, which is what keeps the `.sdr` sidecars safe.
- `bookshelf-sync --apply` pulls all of `documents/` to `~/Library/Application Support/Bookshelf/device-backup`
  before its first write; `CalibreLibraryStore.backup` copies `metadata.db` before the first edit.

## Testing

Tests run against the **real calibre library and the real device corpus** rather than fixtures: 28
EPUB, 30 AZW3, 13 CBZ, one FB2 and one PDF. Read tests work on a temp copy of `metadata.db` — never
point a test at `~/Calibre Library` itself — and bail out silently (`return`) when the library is
absent, so the suite still passes on another machine.

The *writing* library tests build their own library with `CalibreLibraryStore.create` instead, which
is both the from-scratch coverage and the reason they need nothing on the machine. `add(fileAt:)`
never parses the file it imports, so a few bytes named `sample.epub` are a valid import source.
`createsLibraryFromScratch` is the test that would catch a broken embedded schema: it asserts
`user_version`, the `library_id` row, and a `sort`/`uuid` filled in by the insert trigger.

Three tests in `MetadataFetchTests` hit the network, and all three are gated on the
`.requiresNetwork` condition trait (`BOOKSHELF_NETWORK_TESTS=1`) rather than on a `--skip` regex in CI —
SwiftPM cannot filter by tag, and a name-based skip list silently lapses when a test is renamed.
Any new test that reaches a catalogue needs that trait. Assertions must be specific enough to catch real
breakage: earlier corpus tests only checked "cover is non-nil" and "title differs from the filename",
which let a wrong codepage offset (mojibake Cyrillic) and a wrong image offset (text records
returned as covers) pass unnoticed. Cover checks now require JPEG/PNG magic.

Device-facing changes ultimately need a human to look at the Kindle screen — that is the only oracle
for "does this book actually open".

## Not implemented yet

Embedded EPUB fonts (dropped, the Kindle substitutes), TBS trailing byte sequences (calibre
writes them, we do not; navigation works without them),
`filepos` internal links in MOBI 6 output (AZW3 gets `kindle:pos:` ones), `.apnx` page numbers,
cover thumbnails over MTP.
