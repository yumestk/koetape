import AVFoundation
import Foundation

// One engine owns both streams. Only file segments are scheduled, never full PCM buffers.
final class LibraryAudioGraph {
    let engine = AVAudioEngine()
    let nodes: [AVAudioPlayerNode]
    private let files: [AVAudioFile]

    init(tracks: [LibraryTrack], position: Double, volumes: [Float]) throws {
        var nodes: [AVAudioPlayerNode] = []
        var files: [AVAudioFile] = []
        for (index, track) in tracks.enumerated() {
            let file = try AVAudioFile(forReading: track.url)
            guard file.length == track.frames, file.processingFormat.sampleRate == track.sampleRate,
                  file.processingFormat.channelCount == track.channels else {
                throw CaptureError("录音文件已变更，请刷新后重试。")
            }
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
            node.volume = volumes[index]
            if let segment = track.segment(at: position) {
                let delayFrames = AVAudioFramePosition((segment.delay * track.sampleRate).rounded())
                let time = AVAudioTime(sampleTime: delayFrames, atRate: track.sampleRate)
                node.scheduleSegment(file, startingFrame: segment.frame, frameCount: segment.count,
                                     at: time, completionHandler: nil)
            }
            nodes.append(node)
            files.append(file)
        }
        self.nodes = nodes
        self.files = files
    }

    func start(at time: AVAudioTime?) { for node in nodes { node.play(at: time) } }

    func stop() {
        engine.stop()
        for node in nodes { node.stop() }
    }

    deinit { stop() }
}

private struct LibraryPlayerState: Encodable {
    let id: String?
    let position: Double
    let duration: Double
    let phase: String
    let issue: String?
    let entry: LibraryEntry?
}

@MainActor
private final class LibraryPlayer {
    static let shared = LibraryPlayer()
    private var selected: LibrarySession?
    private var graph: LibraryAudioGraph?
    private var playbackLock: SessionDirectoryLock?
    private var hostStart: UInt64 = 0
    private var cursor: Double = 0
    private var volumes: [Float] = [1, 1]
    private var issue: String?
    private var phase = "stopped"
    private var finishTimer: Timer?
    private var duration: Double { selected?.entry.duration ?? 0 }

    func select(_ session: LibrarySession) {
        stop()
        selected = session
    }

    func unload() {
        stop()
        selected = nil
    }

    private func position() -> Double {
        guard graph != nil else { return cursor }
        return min(duration, cursor + max(0, hostSeconds(mach_absolute_time(), from: hostStart)))
    }

    func snapshot() -> LibraryPlayerState {
        let current = position()
        if let graph {
            if !graph.engine.isRunning {
                pause()
                issue = "播放设备中断。请检查输出设备后继续。"
            } else if current >= duration {
                end()
            }
        }
        return LibraryPlayerState(id: selected?.entry.id, position: graph == nil ? cursor : current,
                                  duration: duration, phase: phase, issue: issue, entry: selected?.entry)
    }

    func play(in library: RecordingLibrary) throws {
        guard graph == nil else { return }
        guard !recorderBlocksPlayback() else { throw CaptureError("请先结束当前录音。") }
        guard let selected, selected.system != nil || selected.microphone != nil else {
            throw CaptureError("所选录音没有可播放的音轨。")
        }
        let directory = try library.directory(for: selected.entry.id)
        let lock = try SessionDirectoryLock(directory, exclusive: false)
        // Revalidate after acquiring the lock. This catches replaced WAVs or symlinks.
        let verified = try library.session(selected.entry.id)
        guard lock.matches(directory) else { throw CaptureError("录音目录已变更。") }
        self.selected = verified
        if cursor >= duration { cursor = 0 }
        let sources = [verified.system, verified.microphone]
        let tracks = sources.compactMap { $0 }
        guard !tracks.isEmpty else { throw CaptureError("所选录音没有可播放的音轨。") }
        let gains = zip(sources, volumes).compactMap { $0.0 == nil ? nil : $0.1 }
        let audio = try LibraryAudioGraph(tracks: tracks, position: cursor, volumes: gains)
        try audio.engine.start()
        hostStart = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.15)
        audio.start(at: AVAudioTime(hostTime: hostStart))
        graph = audio
        playbackLock = lock
        phase = "playing"
        issue = nil
        let timer = Timer(timeInterval: duration - cursor + 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.snapshot() }
        }
        finishTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func end() {
        releaseGraph()
        cursor = duration
        phase = "stopped"
    }

    func pause() {
        guard graph != nil else { return }
        cursor = position()
        releaseGraph()
        phase = "paused"
    }

    func stop() {
        releaseGraph()
        cursor = 0
        issue = nil
        phase = "stopped"
    }

    private func releaseGraph() {
        finishTimer?.invalidate()
        finishTimer = nil
        graph = nil
        playbackLock = nil
    }

    func seek(_ seconds: Double, in library: RecordingLibrary) throws {
        guard seconds.isFinite, selected != nil else { throw CaptureError("播放位置无效。") }
        let wasPlaying = graph != nil
        if wasPlaying { pause() }
        cursor = min(duration, max(0, seconds))
        if cursor == duration { end() }
        else if wasPlaying { try play(in: library) }
    }

    func volume(system: Float, microphone: Float) throws {
        guard (0...1).contains(system), (0...1).contains(microphone) else {
            throw CaptureError("音量必须在 0–100% 之间。")
        }
        volumes = [system, microphone]
        let tracks = [selected?.system, selected?.microphone]
        let gains = zip(tracks, volumes).compactMap { $0.0 == nil ? nil : $0.1 }
        if let graph {
            for (node, gain) in zip(graph.nodes, gains) { node.volume = gain }
        }
    }

    func remove(_ id: String, from library: RecordingLibrary) throws {
        if selected?.entry.id == id && graph != nil {
            throw CaptureError("请先暂停或停止播放，再移到废纸篓。")
        }
        try library.trash(id)
        if selected?.entry.id == id { unload() }
    }
}

private struct LibraryRequest: Decodable {
    let action: String
    var id: String?
    var name: String?
    var position: Double?
    var system: Float?
    var microphone: Float?
}

private struct LibraryReply<T: Encodable>: Encodable {
    let value: T?
    let error: String?
}

private func libraryReply<T: Encodable>(_ result: () throws -> T) -> String {
    let reply: LibraryReply<T>
    do { reply = LibraryReply(value: try result(), error: nil) }
    catch { reply = LibraryReply(value: nil, error: error.localizedDescription) }
    guard let data = try? JSONEncoder().encode(reply) else { return "{\"error\":\"无法编码资料库响应\"}" }
    return String(decoding: data, as: UTF8.self)
}

@_cdecl("kt_library_list")
func ktLibraryList() -> UnsafeMutablePointer<CChar>? {
    strdup(libraryReply { try RecordingLibrary(root: RecordingSession.recordingsRoot()).list() })
}

@_cdecl("kt_library_action")
func ktLibraryAction(_ input: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    let data = Data(String(cString: input).utf8)
    let response = onMain {
        libraryReply {
            let request = try JSONDecoder().decode(LibraryRequest.self, from: data)
            let player = LibraryPlayer.shared
            switch request.action {
            case "status": break
            case "pause": player.pause()
            case "stop": player.stop()
            case "unload": player.unload()
            default:
                let library = try RecordingLibrary(root: RecordingSession.recordingsRoot())
                switch request.action {
                case "select":
                    guard let id = request.id else { throw CaptureError("需要有效会话 UUID。") }
                    player.select(try library.session(id))
                case "rename":
                    guard let id = request.id, let name = request.name else { throw CaptureError("需要录音 UUID 和名称。") }
                    try library.rename(id, to: name)
                case "trash":
                    guard let id = request.id else { throw CaptureError("需要有效会话 UUID。") }
                    try player.remove(id, from: library)
                case "play": try player.play(in: library)
                case "seek":
                    guard let position = request.position else { throw CaptureError("需要播放位置。") }
                    try player.seek(position, in: library)
                case "volume":
                    guard let system = request.system, let mic = request.microphone else { throw CaptureError("需要两路音量。") }
                    try player.volume(system: system, microphone: mic)
                default: throw CaptureError("未知的资料库操作。")
                }
            }
            return player.snapshot()
        }
    }
    return strdup(response)
}

@_cdecl("kt_library_unload")
func ktLibraryUnload() {
    onMain { LibraryPlayer.shared.unload() }
}
