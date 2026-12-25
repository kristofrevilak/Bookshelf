import Foundation

/// Writes title, authors and the other details into an existing AZW3 or MOBI without touching
/// its text.
///
/// The Kindle shows what the file says about itself, not what the library says, so an edit in
/// the library is invisible until it is in here. Only record 0 is rebuilt — and the second
/// header of a file that carries both MOBI 6 and KF8 — and every other record is copied
/// verbatim. That is the point: reading positions, highlights and notes are offsets into the
/// text, and the text does not move.
public enum MOBIMetadataPatcher {
    /// `nil` when the file is not one this can safely rewrite: not a MOBI container, no EXTH
    /// block, or DRM-protected. A field the metadata lacks leaves the file's own value alone.
    public static func patched(_ data: Data, with metadata: EbookMetadata) -> Data? {
        let data = Data(data)  // rebased, so offsets count from 0 even for a slice
        guard let offsets = try? MOBIReader.recordOffsets(data), offsets.count > 1,
              zip(offsets, offsets.dropFirst()).allSatisfy({ $0 <= $1 }),
              offsets[offsets.count - 1] <= data.count,
              offsets[0] >= PalmDatabase.headerSize + offsets.count * PalmDatabase.recordEntrySize
        else { return nil }
        func record(_ index: Int) -> Data {
            let end = index + 1 < offsets.count ? offsets[index + 1] : data.count
            return data.subdata(in: offsets[index]..<end)
        }

        guard let first = rebuilt(record(0), with: metadata) else { return nil }
        var replaced = [0: first.record]
        if let boundary = first.boundary, boundary > 0, boundary < offsets.count,
           let second = rebuilt(record(boundary), with: metadata) {
            replaced[boundary] = second.record
        }

        // Everything up to record 0 is kept: name, timestamps, the attributes and unique ids in
        // the record table. Only the offsets change, by however much the headers grew.
        var output = data.subdata(in: 0..<offsets[0])
        var position = offsets[0]
        for index in offsets.indices {
            let length = replaced[index]?.count
                ?? (index + 1 < offsets.count ? offsets[index + 1] : data.count) - offsets[index]
            let entry = PalmDatabase.headerSize + index * PalmDatabase.recordEntrySize
            output.storeBE32(UInt32(position), at: entry)
            position += length
        }
        for index in offsets.indices { output.append(replaced[index] ?? record(index)) }
        return output
    }

    private static func rebuilt(_ record: Data, with metadata: EbookMetadata) -> (record: Data, boundary: Int?)? {
        let start = 16
        guard record.count > start + MOBIHeader.exthFlags + 4,
              record.subdata(in: start..<start + 4) == Data("MOBI".utf8),
              record.loadBE16(12) == 0,  // encryption
              record.loadBE32(start + MOBIHeader.exthFlags) & 0x40 != 0
        else { return nil }

        let exthStart = start + Int(record.loadBE32(start + MOBIHeader.headerLength))
        guard exthStart + 12 <= record.count,
              record.subdata(in: exthStart..<exthStart + 4) == Data("EXTH".utf8)
        else { return nil }

        // Anything but UTF-8 would need the old codepage's bytes; those files are 20 years old.
        guard record.loadBE32(start + MOBIHeader.codepage) == 65001 else { return nil }

        var entries: [(type: UInt32, payload: Data)] = []
        var cursor = exthStart + 12
        for _ in 0..<Int(record.loadBE32(exthStart + 8)) {
            guard cursor + 8 <= record.count else { return nil }
            let length = Int(record.loadBE32(cursor + 4))
            guard length >= 8, cursor + length <= record.count else { return nil }
            entries.append((record.loadBE32(cursor), record.subdata(in: cursor + 8..<cursor + length)))
            cursor += length
        }

        func set(_ type: UInt32, _ values: [String]) {
            let values = values.filter { !$0.isEmpty }
            guard !values.isEmpty else { return }
            let index = entries.firstIndex { $0.type == type } ?? entries.count
            entries.removeAll { $0.type == type }
            entries.insert(contentsOf: values.map { (type, Data($0.utf8)) }, at: min(index, entries.count))
        }
        set(100, metadata.authors)
        set(101, [metadata.publisher ?? ""])
        set(103, [metadata.comments ?? ""])
        set(104, [metadata.isbn ?? ""])
        set(105, metadata.tags)
        if let published = metadata.published { set(106, [ISO8601DateFormatter().string(from: published)]) }
        set(503, [metadata.title])
        // The id the Kindle files the book and its cover under. Never changed once there is
        // one — the reading position may hang on it.
        if let asin = metadata.asin, !entries.contains(where: { $0.type == 113 || $0.type == 504 }) {
            set(113, [asin])
            set(504, [asin])
            if !entries.contains(where: { $0.type == 501 }) { set(501, ["EBOK"]) }
        }

        var body = Data()
        for entry in entries {
            body.appendBE32(entry.type)
            body.appendBE32(UInt32(entry.payload.count + 8))
            body.append(entry.payload)
        }
        var exth = Data("EXTH".utf8)
        exth.appendBE32(UInt32(12 + body.count))
        exth.appendBE32(UInt32(entries.count))
        exth.append(body)
        exth.pad(to: 4)

        let title = Data(metadata.title.utf8)
        var output = record.subdata(in: 0..<exthStart)
        output.storeBE32(UInt32(exthStart + exth.count), at: start + MOBIHeader.fullNameOffset)
        output.storeBE32(UInt32(title.count), at: start + MOBIHeader.fullNameLength)
        output.append(exth)
        output.append(title)
        output.append(contentsOf: [0, 0])
        output.pad(to: 4)
        // calibre leaves slack here for exactly this kind of edit; keep what is left of it.
        if output.count < record.count { output.append(Data(count: record.count - output.count)) }

        let boundary = entries.first { $0.type == 121 && $0.payload.count == 4 }.map { Int($0.payload.loadBE32(0)) }
        return (output, boundary)
    }
}

extension Data {
    mutating func storeBE32(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { self[startIndex + offset + index] = UInt8(value >> UInt32(24 - 8 * index) & 0xFF) }
    }
}
