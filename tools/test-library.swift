import AVFoundation
import Foundation

@main
struct LibraryChecks {
    @MainActor static func main() throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let library = RecordingLibrary(root: root)
        try check(library.list().isEmpty, "empty list")

        for (index, offsets) in [(0.0, 0.0), (0, 0.2), (0.2, 0)].enumerated() {
            let id = UUID()
            let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let stereo = directory.appendingPathComponent("system.wav")
            let mono = directory.appendingPathComponent("microphone.wav")
            try makeWave(stereo, rate: 48_000, channels: 2, marker: 0.4 - offsets.0)
            try makeWave(mono, rate: 44_100, channels: 1, marker: 0.4 - offsets.1)

            let meta = directory.appendingPathComponent("timeline.json")
            try writeTimeline(meta, id: id, day: index + 1, offsets: offsets, bad: false)
            let session = try library.session(id.uuidString)
            try check(session.entry.alignment == "host" && session.entry.issues.isEmpty, "aligned timeline")
            let system = session.system!
            let mic = session.microphone!
            try check(abs(system.offset - offsets.0) < 0.00001 && abs(mic.offset - offsets.1) < 0.00001, "anchor offsets")
            try check(abs(session.entry.duration - (1 + max(offsets.0, offsets.1))) < 0.00001, "playback end")
            try check(system.segment(at: 0.95) != nil && system.segment(at: 1.21) == nil, "ended track omitted")

            // The two channels are measured separately, using exactly the production graph.
            try verifyPulse([system, mic], gains: [1, 0], cursor: 0, expected: 0.4)
            try verifyPulse([system, mic], gains: [0, 1], cursor: 0, expected: 0.4)
            try verifyPulse([system, mic], gains: [1, 0], cursor: 0.31, expected: 0.09)
            try verifyPulse([system, mic], gains: [0, 1], cursor: 0.31, expected: 0.09)

            if index == 0 {
                let original = try Data(contentsOf: meta)
                try library.rename(id.uuidString, to: "  周会  ")
                try check(RecordingLibrary(root: root).session(id.uuidString).entry.name == "周会", "rename survives reopening")
                try check(Data(contentsOf: meta) == original, "sidecar leaves timeline intact")
                try expectFailure("blank name") { try library.rename(id.uuidString, to: " \n ") }
                try expectFailure("traversal name") { try library.rename(id.uuidString, to: "../elsewhere") }
                try expectFailure("long name") { try library.rename(id.uuidString, to: String(repeating: "名", count: 121)) }
            }
            if index == 1 {
                try writeTimeline(meta, id: id, day: index + 1, offsets: offsets, bad: true)
                try check(library.session(id.uuidString).entry.alignment == "unaligned", "bad timestamps")
                try FileManager.default.removeItem(at: meta)
                try check(library.session(id.uuidString).entry.alignment == "unaligned", "missing timestamps")
                try FileManager.default.removeItem(at: mono)
                try check(library.session(id.uuidString).entry.alignment == "single", "missing track")
            }
        }
        let listed = try library.list()
        try check(listed.count == 3 && listed.map(\.date) == listed.map(\.date).sorted(by: >), "newest first")
        let first = listed[0].id
        try expectFailure("invalid path") { try library.trash("../elsewhere") }
        let link = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: temp)
        try expectFailure("symlink") { try library.trash(link.lastPathComponent) { _ in fatalError("unsafe move") } }
        let rootLink = temp.appendingPathComponent("symlink-root")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: root)
        try expectFailure("linked root") { _ = try RecordingLibrary(root: rootLink).list() }
        do {
            let active = try SessionDirectoryLock(library.directory(for: first), exclusive: false)
            try withExtendedLifetime(active) {
                try expectFailure("playing lock") { try library.trash(first) { _ in fatalError("unsafe move") } }
            }
        }
        do {
            let recording = try SessionDirectoryLock(library.directory(for: first), exclusive: true)
            try withExtendedLifetime(recording) {
                try expectFailure("recording lock") { _ = try library.session(first) }
                try expectFailure("active capture") { try library.trash(first) { _ in fatalError("unsafe move") } }
            }
        }
        try expectFailure("failed trash") { try library.trash(first) { _ in throw CaptureError("trash unavailable") } }
        try check(library.list().contains { $0.id == first }, "trash failure retains session")
        try library.trash(first) { try FileManager.default.moveItem(at: $0, to: temp.appendingPathComponent("fixture-trash")) }
        try check(library.list().count == 2, "successful trash operation")
        if CommandLine.arguments.contains("--system-trash") {
            let id = UUID().uuidString
            let fixture = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
            var destination: NSURL?
            try library.trash(id) { try FileManager.default.trashItem(at: $0, resultingItemURL: &destination) }
            guard let moved = destination as URL?, moved.lastPathComponent == id,
                  FileManager.default.fileExists(atPath: moved.path) else {
                throw CaptureError("System Trash did not return the generated fixture.")
            }
            // The returned URL belongs to the UUID fixture created by this test.
            try FileManager.default.removeItem(at: moved)
            try check(!library.list().contains { $0.id == id }, "system Trash moved the fixture")
            print("System Trash check passed (temporary fixture only).")
        }
        try verifyLargeFile(temp)
        print("Library checks passed: listing, persistence, locks, deletion, fallback, mixed-rate offline playback/seek and sparse WAV.")
    }

    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw CaptureError("Test failed: \(message)") }
    }

    static func expectFailure(_ message: String, _ run: () throws -> Void) throws {
        do { try run() } catch { return }
        throw CaptureError("Expected failure: \(message)")
    }

    static func makeWave(_ url: URL, rate: Double, channels: UInt32, marker: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<Int(channels) {
            let pcm = buffer.floatChannelData![channel]
            for i in 0..<Int(rate) { pcm[i] = 0 }
            pcm[Int(marker * rate)] = 0.8
        }
        try file.write(from: buffer)
    }

    static func writeTimeline(_ path: URL, id: UUID, day: Int, offsets: (Double, Double), bad: Bool) throws {
        let origin = AVAudioTime.hostTime(forSeconds: 100)
        func track(_ file: String, _ rate: Int, _ channels: Int, _ offset: Double) -> [String: Any] {
            // Use a nonzero anchor frame so an implementation must reconstruct file frame zero.
            let seconds = offset + Double(rate / 40) / Double(rate)
            return ["file": file, "sampleRateHz": rate, "channels": channels, "fileFrames": rate,
                    "firstTimedBuffer": ["fileFrame": rate / 40, "hostTimeTicks": origin + AVAudioTime.hostTime(forSeconds: seconds),
                                         "hostSecondsFromSessionStart": seconds],
                    "hostGapCount": bad ? 1 : 0, "hostNonIncreasingCount": 0, "deviceDiscontinuityCount": 0]
        }
        let data: [String: Any] = [
            "schemaVersion": 1, "sessionID": id.uuidString, "startedAt": "2026-01-0\(day)T00:00:00Z",
            "elapsedSeconds": 1.5, "hostClock": "mach_absolute_time (Core Audio host ticks)",
            "hostClockOrigin": origin, "stopReason": "user-stop", "issues": [],
            "system": track("system.wav", 48_000, 2, offsets.0),
            "microphone": track("microphone.wav", 44_100, 1, offsets.1),
        ]
        try JSONSerialization.data(withJSONObject: data).write(to: path)
    }

    static func verifyPulse(_ tracks: [LibraryTrack], gains: [Float], cursor: Double, expected: Double) throws {
        let graph = try LibraryAudioGraph(tracks: tracks, position: cursor, volumes: gains)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try graph.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        try graph.engine.start()
        graph.start(at: nil)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        var highest: Float = 0
        var peakFrame = -1
        var start = 0
        while start < 30_000 {
            let status = try graph.engine.renderOffline(1024, to: buffer)
            try check(status == .success && buffer.frameLength > 0, "render progress")
            let samples = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) where abs(samples[i]) > highest {
                highest = abs(samples[i])
                peakFrame = start + i
            }
            start += Int(buffer.frameLength)
        }
        try check(highest > 0.1 && abs(Double(peakFrame) / 48_000 - expected) < 0.003,
                  "pulse at \(expected), observed \(Double(peakFrame) / 48_000), peak \(highest)")
    }

    static func verifyLargeFile(_ directory: URL) throws {
        let url = directory.appendingPathComponent("sparse.wav")
        let frames: UInt32 = 48_000 * 60 * 60
        let bytes = frames * 2
        var header = Data()
        func write<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { header.append(contentsOf: $0) }
        }
        header.append(contentsOf: "RIFF".utf8); write(bytes + 36)
        header.append(contentsOf: "WAVEfmt ".utf8); write(UInt32(16))
        write(UInt16(1)); write(UInt16(1)); write(UInt32(48_000)); write(UInt32(96_000))
        write(UInt16(2)); write(UInt16(16))
        header.append(contentsOf: "data".utf8); write(bytes)
        try header.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes) + 44)
        try handle.close()
        let track = try LibraryTrack(url)
        try check(track.frames == Int64(frames) && track.duration == 3600, "sparse 60-minute header")
        let graph = try LibraryAudioGraph(tracks: [track], position: 0, volumes: [1])
        try check(graph.nodes.count == 1 && track.segment(at: 3599)?.count == 48000, "bounded tail scheduling")
    }
}
