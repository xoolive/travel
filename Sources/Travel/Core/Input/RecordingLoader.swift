import Foundation
import libzstd

/// Reads jet1090 and ship162 decoded output: one JSON object per line,
/// plain or compressed (`.jsonl`, `.jsonl.zst`, `.jsonl.7z`); jet1090's
/// Parquet files and Delta tables (`Parquet`).
enum RecordingLoader {
    enum LoadError: LocalizedError {
        case unreadable(String)
        case corrupt(String)
        case empty

        var errorDescription: String? {
            switch self {
            case let .unreadable(name): "Cannot read \(name): the file is missing or not readable."
            case let .corrupt(name): "\(name) is not a valid archive."
            case .empty: "No aircraft or ship messages found."
            }
        }
    }

    private static let blockSize = 4 << 20
    private static let suffixes = [".jsonl", ".jsonl.zst", ".json.zst", ".jsonl.7z", ".json.7z"]
    /// The system tar (libarchive) reads 7z archives.
    private static let tar = "/usr/bin/tar"

    static func isSupported(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return suffixes.contains { name.hasSuffix($0) } || Flightradar24.isExport(url) || Strava.isExport(url)
            || Parquet.isSupported(url)
    }

    /// Blocking; call off the main thread. `progress` receives 0...1.
    /// `fill`: false keeps the other sources' data apart (`combine` fills
    /// the gaps once the files are together).
    /// `light`: of Parquet files, what the map needs (`Parquet.mapRows`);
    /// `filter`: else the rows kept (an SQL condition).
    static func load(_ urls: [URL], fill: Bool = true, light: Bool = false, filter: String? = nil,
                     progress: @escaping @Sendable (Double) -> Void) throws -> [Series] {
        let pipeline = Pipeline(workers: max(2, ProcessInfo.processInfo.activeProcessorCount))
        // Whatever happens, no block is still being parsed when this returns.
        defer { pipeline.finish() }

        // A Flightradar24 flight saved live (CSV: a position every 2 s, few
        // values) and downloaded afterwards (JSON: a point every 3 to 30 s,
        // all values and EMS) is merged: the JSON first, then the CSV's
        // points at the seconds the JSON does not have.
        let isJSON: (URL) -> Bool = { Flightradar24.isExport($0) && $0.pathExtension.lowercased() == "json" }
        let urls = urls.filter(isJSON) + urls.filter { !isJSON($0) }
        var downloaded: [String: Set<Int>] = [:]

        for (fileIndex, url) in urls.enumerated() {
            let name = url.lastPathComponent
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw LoadError.unreadable(name) }
            let report: (Double) -> Void = { fraction in
                progress((Double(fileIndex) + min(1, fraction)) / Double(urls.count))
            }

            if Flightradar24.isExport(url) || Strava.isExport(url) {
                var messages = Strava.isExport(url) ? try Strava.read(url) : try Flightradar24.read(url).messages
                if Flightradar24.isExport(url), let id = Flightradar24.identifier(url)?.lowercased() {
                    let second: (NSDictionary) -> Int? = { ($0["timestamp"] as? Double).map { Int($0.rounded()) } }
                    if isJSON(url) {
                        downloaded[id, default: []].formUnion(messages.compactMap(second))
                    } else if let seconds = downloaded[id] {
                        messages.removeAll { second($0).map(seconds.contains) ?? false }
                    }
                }
                pipeline.finish()
                for message in messages { pipeline.master.ingest(message: message) }
                report(1)
                continue
            }

            // Text accumulates in `carry` and is cut into blocks at line ends,
            // parsed on other cores while reading goes on.
            var carry: [UInt8] = []
            func consume(_ bytes: UnsafeRawBufferPointer) {
                carry.append(contentsOf: bytes.bindMemory(to: UInt8.self))
                guard carry.count >= blockSize, let newline = carry.lastIndex(of: 0x0A) else { return }
                pipeline.submit(Array(carry[...newline]))
                carry.removeSubrange(...newline)
            }
            if Parquet.isSupported(url) {
                try Parquet.read(url, filter: light ? Parquet.mapRows : filter, light: light, parallel: light || filter != nil, consume: { batch in
                    pipeline.submit { builder in builder.ingest(batch: batch) }
                }, report: report)
            } else if name.lowercased().hasSuffix(".7z") {
                try readArchive(url, consume: consume, report: report)
            } else {
                try readFile(url, consume: consume, report: report)
            }
            if !carry.isEmpty { pipeline.submit(carry) }
        }
        pipeline.finish()
        let master = pipeline.master
        var series = master.take()
        guard !series.isEmpty else { throw LoadError.empty }
        for i in series.indices {
            series[i].sortIfNeeded()
            if fill { series[i].fillGaps() }
        }
        return series
    }

    /// Files loaded apart (`fill` false) put together, as `load` would have:
    /// a series per target, the other sources' points at the same second
    /// once (a Flightradar24 flight saved live and downloaded afterwards),
    /// then their gaps filled.
    static func combine(_ parts: [[Series]]) -> [Series] {
        var order: [String] = []
        var byID: [String: Series] = [:]
        for part in parts {
            for item in part {
                if byID[item.id] == nil {
                    order.append(item.id)
                    byID[item.id] = item
                } else {
                    byID[item.id]!.append(item)
                }
            }
        }
        return order.map { id in
            var item = byID[id]!
            item.sortIfNeeded()
            if parts.count > 1, !item.external.isEmpty {
                var seen = Set<Int>()
                item.external = item.external.filter { seen.insert(Int($0.t.rounded())).inserted }
                for (c, samples) in item.externalChannels {
                    var seen = Set<Int>()
                    item.externalChannels[c] = samples.filter { seen.insert(Int($0.t.rounded())).inserted }
                }
            }
            item.fillGaps()
            return item
        }
    }

    /// Plain or zstd-compressed text.
    static func readFile(
        _ url: URL,
        consume: (UnsafeRawBufferPointer) -> Void,
        report: (Double) -> Void
    ) throws {
        let name = url.lastPathComponent
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw LoadError.unreadable(name) }
        defer { try? handle.close() }
        let total = Double(max(1, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1))
        let stream = name.lowercased().hasSuffix(".zst") ? ZSTD_createDCtx() : nil
        defer { if let stream { ZSTD_freeDCtx(stream) } }
        var output = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
        var done = 0.0

        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            try chunk.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                guard let stream else {
                    consume(source)
                    return
                }
                var input = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: 0)
                while input.pos < input.size {
                    try output.withUnsafeMutableBytes { destination in
                        var out = ZSTD_outBuffer(dst: destination.baseAddress, size: destination.count, pos: 0)
                        let code = ZSTD_decompressStream(stream, &out, &input)
                        if ZSTD_isError(code) != 0 { throw LoadError.corrupt(name) }
                        consume(UnsafeRawBufferPointer(rebasing: destination[0..<out.pos]))
                    }
                }
            }
            done += Double(chunk.count)
            report(done / total)
        }
    }

    /// A 7z archive, extracted to a pipe by the system tar.
    private static func readArchive(
        _ url: URL,
        consume: (UnsafeRawBufferPointer) -> Void,
        report: (Double) -> Void
    ) throws {
        let name = url.lastPathComponent
        let total = Double(max(1, archiveSize(url)))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tar)
        process.arguments = ["-xOf", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw LoadError.unreadable(name) }
        defer { if process.isRunning { process.terminate() } }

        var done = 0.0
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            chunk.withUnsafeBytes { consume($0) }
            done += Double(chunk.count)
            report(done / total)
        }
        process.waitUntilExit()
        if process.terminationStatus != 0, done == 0 { throw LoadError.corrupt(name) }
    }

    /// Total uncompressed size listed in the archive, for the progress bar.
    private static func archiveSize(_ url: URL) -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tar)
        process.arguments = ["-tvf", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return 0 }
        let listing = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        // Lines look like: -rw-r--r--  0 0  0  250697504 May  7  2026 name
        return listing.split(separator: "\n").reduce(0) { sum, line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            return sum + (fields.count > 4 ? Int(fields[4]) ?? 0 : 0)
        }
    }
}

/// Blocks parsed on all cores as they are read, and merged into `master` in
/// file order (a target's samples stay in time order). At most two blocks
/// per core wait or run at once, so that memory stays bounded.
private final class Pipeline: @unchecked Sendable {
    let master = Builder()
    private let queue = DispatchQueue(label: "recording.parse", qos: .userInitiated, attributes: .concurrent)
    private let group = DispatchGroup()
    private let slots: DispatchSemaphore
    private let lock = NSLock()
    /// Parsed blocks not merged yet, by their order.
    private var parsed: [Int: [Series]] = [:]
    private var submitted = 0
    private var merged = 0

    init(workers: Int) {
        slots = DispatchSemaphore(value: 2 * workers)
    }

    /// Called by the reading thread only.
    func submit(_ block: [UInt8]) {
        submit { builder in block.withUnsafeBytes { builder.ingest(block: $0) } }
    }

    /// Work on a builder of its own, on another core; merged in order.
    func submit(_ work: @escaping @Sendable (Builder) -> Void) {
        slots.wait()
        let index = submitted
        submitted += 1
        group.enter()
        queue.async { [self] in
            let builder = Builder()
            work(builder)
            let series = builder.take()
            lock.withLock { parsed[index] = series }
            slots.signal()
            group.leave()
        }
        mergeReady()
    }

    /// Waits for every block, and merges them all.
    func finish() {
        group.wait()
        mergeReady()
    }

    /// Merges, in order, the blocks parsed so far (on the reading thread).
    private func mergeReady() {
        while let series = lock.withLock({ parsed.removeValue(forKey: merged) }) {
            master.merge(series)
            merged += 1
        }
    }
}
