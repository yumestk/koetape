import Accelerate
import AudioToolbox
import AVFoundation
import Foundation
import os

struct TrackStatus: Encodable, Sendable {
    var queuedFrames: Int64 = 0
    var peak: Float = 0
    var invalidBuffers = 0
    var writeError: OSStatus?

    var hasError: Bool { writeError != nil || invalidBuffers > 0 }
    var hasSignal: Bool { peak >= 0.0001 }

    var display: String {
        if hasError { return "采集或写盘出错" }
        if queuedFrames == 0 { return "等待样本" }
        if !hasSignal { return "已收到样本，暂未检测到明显信号" }
        return "已检测到信号"
    }
}

struct TimelineAnchor: Encodable {
    let fileFrame: Int64
    let bufferFrames: UInt32
    let hostTimeTicks: UInt64?
    let hostSecondsFromSessionStart: Double?
    let deviceSampleTime: Double?
}

struct TrackReport: Encodable {
    let file: String
    let sampleRateHz: Double
    let channels: UInt32
    let sourceInterleaved: Bool
    let capture: TrackStatus
    let fileFrames: Int64?
    let durationSeconds: Double?
    let firstBuffer: TimelineAnchor?
    let firstTimedBuffer: TimelineAnchor?
    let lastBuffer: TimelineAnchor?
    let lastTimedBuffer: TimelineAnchor?
    let invalidHostTimestampBuffers: Int
    let hostGapCount: Int
    let hostNonIncreasingCount: Int
    let deviceDiscontinuityCount: Int
    let anchorsOmittedAtCapacity: Int
    let anchors: [TimelineAnchor]
    let issues: [String]
}

func hostSeconds(_ time: UInt64, from baseline: UInt64) -> Double {
    if time >= baseline { return AVAudioTime.seconds(forHostTime: time - baseline) }
    return -AVAudioTime.seconds(forHostTime: baseline - time)
}

final class TrackWriter: @unchecked Sendable {
    let url: URL
    let sampleRate: Double
    let channels: UInt32
    let interleaved: Bool
    private let origin: UInt64
    private let snapshot = OSAllocatedUnfairLock(initialState: TrackStatus())
    // Only close() contends with the producer. UI reads a separate snapshot.
    private let open = OSAllocatedUnfairLock(initialState: true)
    private var file: ExtAudioFileRef?
    private var status = TrackStatus()
    private var first: TimelineAnchor?
    private var firstTimed: TimelineAnchor?
    private var last: TimelineAnchor?
    private var lastTimed: TimelineAnchor?
    private var invalidHostTimestamps = 0
    private var hostGaps = 0
    private var hostNonIncreasing = 0
    private var deviceDiscontinuities = 0
    private var nextAnchorFrame: Int64 = 0
    private var anchors: [TimelineAnchor] = []
    private var omittedAnchors = 0
    private let anchorCapacity = 14_400

    init(url: URL, format: AudioStreamBasicDescription, origin: UInt64) throws {
        self.url = url
        self.sampleRate = format.mSampleRate
        self.channels = format.mChannelsPerFrame
        self.interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        self.origin = origin
        let expectedBytes = interleaved ? channels * 4 : 4
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= 384_000, channels > 0,
              format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBytesPerFrame == expectedBytes, format.mFramesPerPacket == 1 else {
            throw CaptureError("\(url.lastPathComponent) has unsupported input format (expected native Float32 PCM): \(format).")
        }
        anchors.reserveCapacity(anchorCapacity)
        var output = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 2,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var client = format
        try check(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileWAVEType, &output, nil, 0, &file), "Create \(url.lastPathComponent)")
        guard let file else { throw CaptureError("AudioToolbox did not return a file for \(url.lastPathComponent).") }
        do {
            try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                             UInt32(MemoryLayout.size(ofValue: client)), &client), "Set source PCM format")
            // Prime the AudioToolbox ring on the setup queue, before the realtime callback.
            try check(ExtAudioFileWriteAsync(file, 0, nil), "Prime asynchronous WAV writer")
        } catch {
            let closeStatus = ExtAudioFileDispose(file)
            self.file = nil
            if closeStatus != noErr {
                throw CaptureError("\(error.localizedDescription) \(CaptureError("Close WAV", closeStatus).message)")
            }
            throw error
        }
    }

    func liveStatus() -> TrackStatus { snapshot.withLock { $0 } }

    func enqueue(_ list: UnsafePointer<AudioBufferList>, frameCount: UInt32?, hostTime: UInt64?, sampleTime: Double?) {
        open.withLockIfAvailableUnchecked { accepting in
            guard accepting, let file, !status.hasError else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            if buffers.isEmpty || buffers.allSatisfy({ $0.mDataByteSize == 0 || $0.mData == nil }) { return }
            let bytesPerFrame = interleaved ? channels * 4 : 4
            let frames = frameCount ?? buffers[0].mDataByteSize / bytesPerFrame
            guard frames > 0 else { return }
            let bytes = Int(frames) * Int(bytesPerFrame)
            let channelCountPerBuffer = interleaved ? channels : 1
            guard buffers.count == (interleaved ? 1 : Int(channels)), buffers.allSatisfy({ buffer in
                buffer.mData != nil && buffer.mNumberChannels == channelCountPerBuffer && Int(buffer.mDataByteSize) == bytes
            }) else {
                status.invalidBuffers += 1
                publishStatus()
                return
            }

            let writeStatus = ExtAudioFileWriteAsync(file, frames, list)
            guard writeStatus == noErr else {
                status.writeError = writeStatus
                publishStatus()
                return
            }
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                var peak: Float = 0
                vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &peak, vDSP_Length(bytes / 4))
                if peak.isFinite { status.peak = max(status.peak, peak) }
            }
            let validHost = hostTime.flatMap { $0 == 0 ? nil : $0 }
            let anchor = TimelineAnchor(
                fileFrame: status.queuedFrames,
                bufferFrames: frames,
                hostTimeTicks: validHost,
                hostSecondsFromSessionStart: validHost.map { hostSeconds($0, from: origin) },
                deviceSampleTime: sampleTime.flatMap { $0.isFinite ? $0 : nil }
            )
            record(anchor)
            status.queuedFrames += Int64(frames)
            publishStatus()
        }
    }

    private func publishStatus() {
        // A busy UI read can skip a status refresh. It never stalls or drops audio.
        snapshot.withLockIfAvailableUnchecked { $0 = status }
    }

    private func record(_ anchor: TimelineAnchor) {
        var discontinuity = false
        if let host = anchor.hostSecondsFromSessionStart {
            if firstTimed == nil { firstTimed = anchor }
            if let previous = lastTimed, let previousHost = previous.hostSecondsFromSessionStart {
                let expectedDelta = Double(anchor.fileFrame - previous.fileFrame) / sampleRate
                if host <= previousHost {
                    hostNonIncreasing += 1
                    discontinuity = true
                } else if abs(host - previousHost - expectedDelta) > 0.050 {
                    hostGaps += 1
                    discontinuity = true
                }
            }
            lastTimed = anchor
        } else {
            invalidHostTimestamps += 1
        }
        if let sample = anchor.deviceSampleTime, let previous = last, let previousSample = previous.deviceSampleTime,
           abs(sample - previousSample - Double(previous.bufferFrames)) > 1 {
            deviceDiscontinuities += 1
            discontinuity = true
        }
        if first == nil { first = anchor }
        last = anchor
        if anchor.fileFrame >= nextAnchorFrame || discontinuity {
            if anchors.count < anchorCapacity { anchors.append(anchor) }
            else { omittedAnchors += 1 }
            nextAnchorFrame = anchor.fileFrame + Int64(sampleRate)
        }
    }

    func close() -> TrackReport {
        open.withLock { $0 = false }
        var issues: [String] = []
        if let status = status.writeError { issues.append(CaptureError("Queue asynchronous WAV buffer", status).message) }
        if status.invalidBuffers > 0 { issues.append("Audio buffer layout changed or did not match the starting format.") }
        if let file {
            let result = ExtAudioFileDispose(file)
            if result != noErr { issues.append(CaptureError("Flush and close WAV", result).message) }
            self.file = nil
        }
        var actualFrames: Int64?
        do {
            let reopened = try AVAudioFile(forReading: url)
            let format = reopened.fileFormat
            actualFrames = reopened.length
            if format.sampleRate != sampleRate || format.channelCount != channels {
                issues.append("WAV format differs from the expected sample rate or channel count.")
            }
            if actualFrames != status.queuedFrames {
                issues.append("WAV frame count differs from frames accepted by the writer.")
            }
        } catch {
            issues.append("Reopen WAV failed: \(error.localizedDescription)")
        }
        if status.queuedFrames == 0 { issues.append("No samples received. Check playback/input and the system’s privacy settings.") }
        else if !status.hasSignal { issues.append("Samples received with no signal above −80 dBFS. This does not establish permission status.") }
        if status.queuedFrames > 0 && firstTimed == nil { issues.append("No valid host timestamps received.") }
        if hostGaps > 0 || hostNonIncreasing > 0 || deviceDiscontinuities > 0 {
            issues.append("Timestamp discontinuities observed. Inspect anchors and discontinuity counts.")
        }
        return TrackReport(
            file: url.lastPathComponent, sampleRateHz: sampleRate, channels: channels,
            sourceInterleaved: interleaved, capture: status, fileFrames: actualFrames,
            durationSeconds: actualFrames.map { Double($0) / sampleRate },
            firstBuffer: first, firstTimedBuffer: firstTimed, lastBuffer: last, lastTimedBuffer: lastTimed,
            invalidHostTimestampBuffers: invalidHostTimestamps, hostGapCount: hostGaps,
            hostNonIncreasingCount: hostNonIncreasing, deviceDiscontinuityCount: deviceDiscontinuities,
            anchorsOmittedAtCapacity: omittedAnchors, anchors: anchors, issues: issues
        )
    }
}
