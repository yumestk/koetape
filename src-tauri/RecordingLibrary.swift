import AVFoundation
import Foundation

struct LibraryTrack {
    let url: URL
    let sampleRate: Double
    let channels: UInt32
    let frames: AVAudioFramePosition
    var offset = 0.0
    var duration: Double { Double(frames) / sampleRate }

    init(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        sampleRate = file.fileFormat.sampleRate
        channels = file.fileFormat.channelCount
        frames = file.length
        guard sampleRate.isFinite, (1...384_000).contains(sampleRate), (1...2).contains(channels),
              file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              frames > 0, frames <= Int64(UInt32.max) else {
            throw CaptureError("WAV 格式或帧数不受支持。")
        }
        self.url = url
    }

    func segment(at position: Double) -> (frame: AVAudioFramePosition, count: AVAudioFrameCount, delay: Double)? {
        let frame = AVAudioFramePosition((max(0, position - offset) * sampleRate).rounded(.down))
        guard frame < frames else { return nil }
        return (frame, AVAudioFrameCount(frames - frame), max(0, offset - position))
    }
}

struct LibraryEntry: Encodable {
    let id: String
    let name: String
    let date: Double
    let duration: Double
    let system: Bool
    let microphone: Bool
    let alignment: String
    let issues: [String]
}

struct LibrarySession {
    let entry: LibraryEntry
    let system: LibraryTrack?
    let microphone: LibraryTrack?
}

private struct LibraryName: Codable { let name: String }

private struct LibraryTimeline: Decodable {
    struct Track: Decodable {
        struct Anchor: Decodable {
            let fileFrame: Int64
            let hostTimeTicks: UInt64
            let hostSecondsFromSessionStart: Double
        }
        let file: String
        let sampleRateHz: Double
        let channels: UInt32
        let fileFrames: Int64?
        let firstTimedBuffer: Anchor?
        let hostGapCount: Int
        let hostNonIncreasingCount: Int
        let deviceDiscontinuityCount: Int
        let issues: [String]?

        func zero(for audio: LibraryTrack, origin: UInt64) -> Double? {
            guard file == audio.url.lastPathComponent, sampleRateHz == audio.sampleRate, channels == audio.channels,
                  fileFrames == audio.frames, hostGapCount == 0, hostNonIncreasingCount == 0,
                  deviceDiscontinuityCount == 0,
                  let anchor = firstTimedBuffer, (0..<audio.frames).contains(anchor.fileFrame),
                  anchor.hostTimeTicks > 0, anchor.hostSecondsFromSessionStart.isFinite,
                  abs(hostSeconds(anchor.hostTimeTicks, from: origin) - anchor.hostSecondsFromSessionStart) < 0.001
            else { return nil }
            return anchor.hostSecondsFromSessionStart - Double(anchor.fileFrame) / audio.sampleRate
        }
    }
    let schemaVersion: Int
    let sessionID: UUID
    let hostClock: String
    let hostClockOrigin: UInt64
    let startedAt: Date
    let elapsedSeconds: Double
    let issues: [String]?
    let stopReason: String?
    let system: Track?
    let microphone: Track?
}

struct RecordingLibrary {
    let root: URL
    private let fm = FileManager.default

    func list() throws -> [LibraryEntry] {
        guard try type(of: root) != nil else { return [] }
        try validateRoot()
        let entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return entries.compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent),
                  (try? type(of: url)) == .typeDirectory else { return nil }
            if let lock = try? SessionDirectoryLock(url, exclusive: false) {
                return withExtendedLifetime(lock) { inspect(url, id: id).entry }
            }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return LibraryEntry(id: url.lastPathComponent, name: "录音 " + id.uuidString.prefix(8),
                                date: date.timeIntervalSince1970, duration: 0, system: false, microphone: false,
                                alignment: "unavailable", issues: ["录音目录正在使用或无法打开。"])
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id < $1.id
        }
    }

    func directory(for id: String) throws -> URL {
        try validateRoot()
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id.lowercased() else {
            throw CaptureError("需要有效会话 UUID。")
        }
        let url = root.appendingPathComponent(id, isDirectory: true)
        guard try type(of: url) == .typeDirectory else { throw CaptureError("录音目录不存在或不是普通目录。") }
        return url
    }

    func session(_ id: String) throws -> LibrarySession {
        let url = try directory(for: id)
        let lock = try SessionDirectoryLock(url, exclusive: false)
        guard let uuid = UUID(uuidString: id), lock.matches(url) else { throw CaptureError("录音目录已变更。") }
        return withExtendedLifetime(lock) { inspect(url, id: uuid) }
    }

    func rename(_ id: String, to input: String) throws {
        let name = try Self.validName(input)
        let directory = try directory(for: id)
        let lock = try SessionDirectoryLock(directory, exclusive: false)
        try withExtendedLifetime(lock) {
            guard lock.matches(directory) else { throw CaptureError("录音目录已变更。") }
            let file = directory.appendingPathComponent("library.json")
            if let existing = try type(of: file), existing != .typeRegular {
                throw CaptureError("名称文件不是普通文件。")
            }
            try JSONEncoder().encode(LibraryName(name: name)).write(to: file, options: .atomic)
        }
    }

    func trash(_ id: String, move: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }) throws {
        let directory = try directory(for: id)
        let lock = try SessionDirectoryLock(directory, exclusive: true)
        try withExtendedLifetime(lock) {
            guard try lock.matches(self.directory(for: id)) else { throw CaptureError("录音目录已变更。") }
            try move(directory)
        }
    }

    private static func validName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, name.utf8.count <= 1024,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !name.contains("/"), !name.contains("\\") else {
            throw CaptureError("名称须为 1–120 个字，且不能包含控制字符、换行或路径分隔符。")
        }
        return name
    }

    private func validateRoot() throws {
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path,
              try type(of: root) == .typeDirectory else { throw CaptureError("录音根目录不可用或包含符号链接。") }
    }

    private func type(of url: URL) throws -> FileAttributeType? {
        do { return try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return nil }
    }

    private func read<T: Decodable>(_ type: T.Type, at file: URL, limit: Int) throws -> T {
        guard try self.type(of: file) == .typeRegular,
              (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= limit else {
            throw CaptureError("元数据文件缺失或不可用。")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: file))
    }

    private func inspect(_ url: URL, id: UUID) -> LibrarySession {
        var issues: [String] = []
        let dates = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let names = url.appendingPathComponent("library.json")
        var name = "录音 " + id.uuidString.prefix(8)
        do {
            if try type(of: names) != nil { name = try Self.validName(read(LibraryName.self, at: names, limit: 4096).name) }
        } catch { issues.append("自定义名称不可用。") }

        let timeline = try? read(LibraryTimeline.self, at: url.appendingPathComponent("timeline.json"), limit: 16 * 1024 * 1024)
        let meta = timeline.flatMap { $0.schemaVersion == 1 && $0.sessionID == id ? $0 : nil }
        if meta == nil { issues.append("时间轴缺失或无效。") }
        if let meta, !(meta.issues ?? []).isEmpty || !(meta.system?.issues ?? []).isEmpty
            || !(meta.microphone?.issues ?? []).isEmpty || !["user-stop", "app-quit"].contains(meta.stopReason ?? "") {
            issues.append("录音带有采集诊断，请查看 timeline.json。")
        }

        func track(_ filename: String, label: String) -> LibraryTrack? {
            let path = url.appendingPathComponent(filename)
            do {
                guard try type(of: path) == .typeRegular else {
                    issues.append("\(label)缺失或不是普通文件。")
                    return nil
                }
                return try LibraryTrack(path)
            } catch {
                issues.append("\(label)无法读取。")
                return nil
            }
        }

        var system = track("system.wav", label: "系统音轨")
        var mic = track("microphone.wav", label: "麦克风音轨")
        var alignment = "unavailable"
        if let systemAudio = system, let micAudio = mic {
            alignment = "unaligned"
            if let meta, meta.hostClock == "mach_absolute_time (Core Audio host ticks)", meta.hostClockOrigin > 0,
               meta.elapsedSeconds.isFinite, meta.elapsedSeconds > 0,
               let a = meta.system?.zero(for: systemAudio, origin: meta.hostClockOrigin),
               let b = meta.microphone?.zero(for: micAudio, origin: meta.hostClockOrigin),
               abs(a - b) <= meta.elapsedSeconds + 1 {
                let origin = min(a, b)
                system?.offset = a - origin
                mic?.offset = b - origin
                alignment = "host"
            } else { issues.append("时间轴不足以对齐双轨，将从各自文件零点播放。") }
        } else if system != nil || mic != nil { alignment = "single" }

        let audioEnd = max(system.map { $0.offset + $0.duration } ?? 0, mic.map { $0.offset + $0.duration } ?? 0)
        let recorded = meta.map { $0.elapsedSeconds.isFinite ? max(0, $0.elapsedSeconds) : 0 } ?? 0
        let date = meta?.startedAt ?? dates?.creationDate ?? dates?.contentModificationDate ?? .distantPast
        let entry = LibraryEntry(id: url.lastPathComponent, name: name, date: date.timeIntervalSince1970,
                                 duration: audioEnd > 0 ? audioEnd : recorded,
                                 system: system != nil, microphone: mic != nil, alignment: alignment, issues: issues)
        return LibrarySession(entry: entry, system: system, microphone: mic)
    }
}
