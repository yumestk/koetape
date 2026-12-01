import AVFoundation
import CoreAudio
import Foundation

struct CaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }

    init(_ operation: String, _ status: OSStatus) {
        let bytes = (0..<4).reversed().map { UInt8(truncatingIfNeeded: UInt32(bitPattern: status) >> ($0 * 8)) }
        let printable = bytes.allSatisfy { (32...126).contains($0) }
        let code = printable ? "\(status) ('\(String(decoding: bytes, as: UTF8.self))')" : "\(status)"
        self.message = "\(operation) failed (OSStatus \(code))."
    }
}

func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw CaptureError(operation, status) }
}

final class SystemCapture {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var running = false
    private(set) var format = AudioStreamBasicDescription()

    init() throws {
        do {
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.name = "InterviewRecord Spike System Audio"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try check(AudioHardwareCreateProcessTap(description, &tap), "Create global Core Audio tap")

            var address = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Read tap format")

            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "InterviewRecord Spike Private Tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: 1,
                // AudioDeviceStart must return even when there is no playback.
                kAudioAggregateDeviceTapAutoStartKey: 0,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
            ]
            try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "Create private aggregate device")
        } catch {
            let issues = stop()
            if issues.isEmpty { throw error }
            throw CaptureError(([error.localizedDescription] + issues).joined(separator: " "))
        }
    }

    func start(writingTo writer: TrackWriter) throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, nil) { _, input, time, _, _ in
            let timestamp = time.pointee
            let host = timestamp.mFlags.contains(.hostTimeValid) ? timestamp.mHostTime : nil
            let sample = timestamp.mFlags.contains(.sampleTimeValid) ? timestamp.mSampleTime : nil
            writer.enqueue(input, frameCount: nil, hostTime: host, sampleTime: sample)
        }, "Register system audio callback")
        guard let ioProc else { throw CaptureError("Core Audio did not return an I/O callback ID.") }
        try check(AudioDeviceStart(device, ioProc), "Start system audio (check Screen & System Audio Recording permission)")
        running = true
    }

    func stop() -> [String] {
        var issues: [String] = []
        func record(_ status: OSStatus, _ operation: String) {
            if status != noErr { issues.append(CaptureError(operation, status).message) }
        }
        if let ioProc {
            if running { record(AudioDeviceStop(device, ioProc), "Stop system audio") }
            record(AudioDeviceDestroyIOProcID(device, ioProc), "Destroy system audio callback")
            running = false
            self.ioProc = nil
        }
        if device != kAudioObjectUnknown {
            record(AudioHardwareDestroyAggregateDevice(device), "Destroy private aggregate device")
            device = kAudioObjectUnknown
        }
        if tap != kAudioObjectUnknown {
            record(AudioHardwareDestroyProcessTap(tap), "Destroy global audio tap")
            tap = kAudioObjectUnknown
        }
        return issues
    }
}

final class MicrophoneCapture {
    let engine = AVAudioEngine()
    let format: AVAudioFormat
    private let input: AVAudioInputNode
    private var installed = false

    init() throws {
        input = engine.inputNode
        let hardwareFormat = input.inputFormat(forBus: 0)
        format = input.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0,
              format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError("No usable default microphone. Check Sound → Input in System Settings.")
        }
    }

    func start(writingTo writer: TrackWriter) throws {
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, time in
            writer.enqueue(
                buffer.audioBufferList,
                frameCount: buffer.frameLength,
                hostTime: time.isHostTimeValid ? time.hostTime : nil,
                sampleTime: time.isSampleTimeValid ? Double(time.sampleTime) : nil
            )
        }
        installed = true
        try engine.start()
    }

    func stop() {
        if installed {
            engine.stop()
            input.removeTap(onBus: 0)
            installed = false
        }
    }
}
