import AVFoundation
import CoreAudio
import Foundation

private struct TimelineReport: Encodable {
    let schemaVersion = 1
    let sessionID: UUID
    let startedAt: Date
    let stoppedAt: Date
    let hostClock = "mach_absolute_time (Core Audio host ticks)"
    let hostClockOrigin: UInt64
    let elapsedSeconds: Double
    let stopReason: String
    let issues: [String]
    let system: TrackReport?
    let microphone: TrackReport?
    let microphoneMinusSystemStartSeconds: Double?
    let microphoneMinusSystemDurationSeconds: Double?
    let microphoneMinusSystemDriftSeconds: Double?
}

struct RecordingResult {
    let directory: URL
    let status: String
    let issues: [String]
}

final class RecordingSession: @unchecked Sendable {
    let directory: URL
    private let id = UUID()
    private var startedAt = Date()
    private var origin = mach_absolute_time()
    private var system: SystemCapture?
    private var microphone: MicrophoneCapture?
    private(set) var systemWriter: TrackWriter?
    private(set) var microphoneWriter: TrackWriter?

    private var directoryLock: SessionDirectoryLock?

    static func recordingsRoot(createSupport: Bool = false) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: createSupport)
        return base.appendingPathComponent("InterviewRecord Spike/Recordings", isDirectory: true)
    }

    init() throws {
        directory = try Self.recordingsRoot(createSupport: true).appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        directoryLock = try SessionDirectoryLock(directory, exclusive: true)
    }

    func start() throws {
        let system = try SystemCapture()
        self.system = system
        let microphone = try MicrophoneCapture()
        self.microphone = microphone
        // Keep one origin across startup setup and both first-buffer timestamps.
        startedAt = Date()
        origin = mach_absolute_time()
        let systemWriter = try TrackWriter(url: directory.appendingPathComponent("system.wav"), format: system.format, origin: origin)
        self.systemWriter = systemWriter
        let microphoneWriter = try TrackWriter(url: directory.appendingPathComponent("microphone.wav"),
                                               format: microphone.format.streamDescription.pointee, origin: origin)
        self.microphoneWriter = microphoneWriter
        try system.start(writingTo: systemWriter)
        try microphone.start(writingTo: microphoneWriter)
    }

    var microphoneRunning: Bool { microphone?.engine.isRunning == true }
    var elapsedSeconds: Double { hostSeconds(mach_absolute_time(), from: origin) }

    func finish(reason: String, issues initialIssues: [String]) -> RecordingResult {
        defer { directoryLock = nil }
        let stoppedAt = Date()
        let elapsed = elapsedSeconds
        microphone?.stop()
        var sessionIssues = initialIssues + (system?.stop() ?? [])
        let systemTrack = systemWriter?.close()
        let micTrack = microphoneWriter?.close()
        let firstSystem = systemTrack?.firstTimedBuffer?.hostSecondsFromSessionStart
        let firstMic = micTrack?.firstTimedBuffer?.hostSecondsFromSessionStart
        let startDifference = difference(firstMic, firstSystem)
        let driftDifference = difference(drift(micTrack), drift(systemTrack))
        let report = TimelineReport(
            sessionID: id, startedAt: startedAt, stoppedAt: stoppedAt, hostClockOrigin: origin,
            elapsedSeconds: elapsed, stopReason: reason, issues: sessionIssues,
            system: systemTrack, microphone: micTrack,
            microphoneMinusSystemStartSeconds: startDifference,
            microphoneMinusSystemDurationSeconds: difference(micTrack?.durationSeconds, systemTrack?.durationSeconds),
            microphoneMinusSystemDriftSeconds: driftDifference
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(report).write(to: directory.appendingPathComponent("timeline.json"), options: .atomic)
        } catch {
            sessionIssues.append("Save timeline.json failed: \(error.localizedDescription)")
        }
        let issues = sessionIssues + (systemTrack?.issues.map { "System: \($0)" } ?? [])
            + (micTrack?.issues.map { "Microphone: \($0)" } ?? [])
        let status: String
        if reason == "start-failed" { status = "启动失败" }
        else if issues.isEmpty { status = "录音已保存，两路均收到信号" }
        else { status = "录音已结束，请查看采集诊断" }
        return RecordingResult(directory: directory, status: status, issues: issues)
    }
}

private func difference(_ lhs: Double?, _ rhs: Double?) -> Double? {
    guard let lhs, let rhs else { return nil }
    return lhs - rhs
}

private func drift(_ track: TrackReport?) -> Double? {
    guard let track, let first = track.firstTimedBuffer, let last = track.lastTimedBuffer,
          let start = first.hostSecondsFromSessionStart, let end = last.hostSecondsFromSessionStart,
          last.fileFrame > first.fileFrame, track.hostGapCount == 0, track.hostNonIncreasingCount == 0,
          track.deviceDiscontinuityCount == 0, track.issues.isEmpty else { return nil }
    return end - start - Double(last.fileFrame - first.fileFrame) / track.sampleRateHz
}

// Lock the directory inode so recording and Library operations can coordinate across app processes.
final class SessionDirectoryLock {
    private let descriptor: Int32

    init(_ directory: URL, exclusive: Bool) throws {
        descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CaptureError("无法打开录音目录。") }
        if flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            close(descriptor)
            throw CaptureError("录音目录正在使用或无法锁定。")
        }
    }

    func matches(_ directory: URL) -> Bool {
        var original = stat()
        var current = stat()
        return fstat(descriptor, &original) == 0 && lstat(directory.path, &current) == 0
            && original.st_ino == current.st_ino && original.st_dev == current.st_dev
    }

    deinit { close(descriptor) }
}
