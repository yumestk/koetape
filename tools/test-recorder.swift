import AVFoundation
import Foundation

@main
struct RecorderChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { NSLog("Test output cleanup failed: %@", error.localizedDescription) }
        }

        for (rate, interleaved) in [(48_000.0, true), (44_100.0, false)] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                       channels: 2, interleaved: interleaved)!
            let origin = mach_absolute_time()
            let url = directory.appendingPathComponent("\(rate).wav")
            let writer = try TrackWriter(url: url, format: format.streamDescription.pointee, origin: origin)
            let fixture = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            fixture.frameLength = 512
            for buffer in UnsafeMutableAudioBufferListPointer(fixture.mutableAudioBufferList) {
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(buffer.mDataByteSize / 4) { samples[i] = 0.125 }
            }
            writer.enqueue(fixture.audioBufferList, frameCount: interleaved ? nil : 512, hostTime: origin, sampleTime: 0)
            let report = writer.close()
            precondition(report.issues.isEmpty && report.fileFrames == 512 && report.capture.hasSignal)
            precondition(report.firstTimedBuffer?.hostSecondsFromSessionStart == 0)
            let audio = try AVAudioFile(forReading: url)
            let decoded = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 512)!
            try audio.read(into: decoded)
            precondition(audio.fileFormat.sampleRate == rate && audio.fileFormat.channelCount == 2)
            precondition(decoded.frameLength == 512 && abs(decoded.floatChannelData![1][511] - 0.125) < 0.001)
        }

        precondition(!irStop() && !irOpenFolder())
        precondition(tryStatus().contains("\"phase\":\"idle\""))
        precondition(irRequestExit() && irRequestExit() && !irStart())
        precondition(tryStatus().contains("\"closing\":true"))
        print("WAV readback, timeline anchor and idle/exit bridge checks passed (no audio devices opened).")
    }

    static func tryStatus() -> String {
        guard let status = irStatus() else { fatalError("Recorder status is missing") }
        defer { irFreeStatus(status) }
        return String(cString: status)
    }
}
