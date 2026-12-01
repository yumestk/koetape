import AppKit
import AVFoundation
import CoreAudio
import Foundation
import ObjectiveC

private struct RecorderStatus: Encodable {
    var phase = "idle"
    var message = "准备就绪"
    var elapsedSeconds = 0.0
    var system: String?
    var microphone: String?
    var directory: String?
    var issues: [String] = []
    var closing = false
}

@MainActor
private final class RecorderController: NSObject {
    static let shared = RecorderController()
    private let work = DispatchQueue(label: "dev.interviewrecord.desktop.recorder", qos: .userInitiated)
    private var state = RecorderStatus()
    private var waitingForMicrophone = false
    private var nativeQuitPending = false
    private var session: RecordingSession?
    private var lastDirectory: URL?
    private var timer: Timer?
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var routeIssues: [String] = []

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
    }

    var blocksPlayback: Bool { state.closing || state.phase != "idle" }

    func snapshot() -> RecorderStatus {
        if let session {
            state.elapsedSeconds = session.elapsedSeconds
            state.system = session.systemWriter?.liveStatus().display
            state.microphone = session.microphoneWriter?.liveStatus().display
        }
        return state
    }

    func start() -> Bool {
        guard !state.closing, state.phase == "idle" else { return false }
        state = RecorderStatus(phase: "starting", message: "正在检查麦克风权限")
        lastDirectory = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startCapture()
        case .notDetermined:
            waitingForMicrophone = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, self.waitingForMicrophone else { return }
                    self.waitingForMicrophone = false
                    if allowed { self.startCapture() }
                    else { self.microphoneDenied() }
                }
            }
        case .denied, .restricted:
            microphoneDenied()
        @unknown default:
            complete("无法确认麦克风权限", issues: ["请检查系统设置中的麦克风权限。"])
        }
        return true
    }

    private func microphoneDenied() {
        complete("麦克风访问未获授权", issues: ["请在系统设置 → 隐私与安全性 → 麦克风中允许 KoeTape。"])
    }

    private func startCapture() {
        state.message = "正在启动采集，请处理系统音频权限提示"
        work.async {
            do {
                let session = try RecordingSession()
                do {
                    try session.start()
                    DispatchQueue.main.async { self.didStart(session) }
                } catch {
                    let result = session.finish(reason: "start-failed", issues: [error.localizedDescription])
                    DispatchQueue.main.async { self.complete(result) }
                }
            } catch {
                let issue = error.localizedDescription
                DispatchQueue.main.async { self.complete("无法创建录音目录", issues: [issue]) }
            }
        }
    }

    private func didStart(_ session: RecordingSession) {
        self.session = session
        state.phase = "recording"
        state.message = "正在录音"
        state.directory = session.directory.path
        if state.closing {
            _ = stop(reason: "app-quit")
            return
        }
        watchOutputChanges(for: session)
        if monitorInputs() {
            let timer = Timer(timeInterval: 0.4, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop(reason: String = "user-stop", issues: [String] = []) -> Bool {
        guard state.phase == "recording", let session else { return false }
        _ = snapshot()
        state.phase = "stopping"
        state.message = state.closing ? "正在保存录音，保存完成后退出" : "正在停止并保存录音"
        self.session = nil
        timer?.invalidate()
        timer = nil
        if let routeListener {
            var address = outputAddress
            reportRouteStatus(
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, routeListener),
                "Remove default output observer"
            )
            self.routeListener = nil
        }
        let allIssues = issues + routeIssues
        routeIssues.removeAll()
        work.async {
            let result = session.finish(reason: reason, issues: allIssues)
            DispatchQueue.main.async { self.complete(result) }
        }
        return true
    }

    func requestExit() -> Bool {
        if !state.closing {
            state.closing = true
            if waitingForMicrophone {
                waitingForMicrophone = false
                complete("已取消启动")
            }
            if !stop(reason: "app-quit"), state.phase != "idle" {
                state.message = "正在收尾后退出，请处理仍显示的系统权限提示"
            }
        }
        return state.phase == "idle"
    }

    func nativeTerminationReply() -> UInt {
        if requestExit() { return NSApplication.TerminateReply.terminateNow.rawValue }
        nativeQuitPending = true
        return NSApplication.TerminateReply.terminateLater.rawValue
    }

    func openFolder() -> Bool {
        guard let lastDirectory, state.phase == "idle" else { return false }
        return NSWorkspace.shared.open(lastDirectory)
    }

    private func complete(_ result: RecordingResult) {
        lastDirectory = result.directory
        state.directory = result.directory.path
        complete(result.status, issues: result.issues)
    }

    private func complete(_ message: String, issues: [String] = []) {
        state.phase = "idle"
        state.message = message
        state.issues = issues
        if !issues.isEmpty { NSLog("%@: %@", message, issues.joined(separator: " | ")) }
        if nativeQuitPending {
            nativeQuitPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    @objc private func willSleep() {
        _ = stop(reason: "system-sleep", issues: ["macOS reported that the system was entering sleep."])
    }

    @objc private func tick() { _ = monitorInputs() }

    private func monitorInputs() -> Bool {
        guard let session else { return false }
        if session.systemWriter?.liveStatus().hasError == true || session.microphoneWriter?.liveStatus().hasError == true {
            _ = stop(reason: "capture-error")
            return false
        }
        if !session.microphoneRunning {
            _ = stop(reason: "microphone-interrupted", issues: ["AVAudioEngine reported that microphone capture had stopped."])
            return false
        }
        return true
    }

    private var outputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func watchOutputChanges(for session: RecordingSession) {
        var address = outputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self, weak session] _, _ in
            MainActor.assumeIsolated {
                guard let self, let session, self.session === session else { return }
                _ = self.stop(reason: "output-route-changed", issues: ["macOS reported a default output device change."])
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        if status == noErr { routeListener = listener }
        else { reportRouteStatus(status, "Watch default output device") }
    }

    private func reportRouteStatus(_ status: OSStatus, _ operation: String) {
        if status != noErr { routeIssues.append(CaptureError(operation, status).message) }
    }
}

// Rust may call from the event loop or a worker. Controller state is main-thread confined.
func onMain<T: Sendable>(_ action: @escaping @MainActor () -> T) -> T {
    if Thread.isMainThread { return MainActor.assumeIsolated(action) }
    return DispatchQueue.main.sync { MainActor.assumeIsolated(action) }
}

@_cdecl("ir_install_termination_handler")
func irInstallTerminationHandler() -> Bool {
    onMain {
        guard let delegate = NSApp.delegate, let delegateClass = object_getClass(delegate) else { return false }
        let selector = #selector(NSApplicationDelegate.applicationShouldTerminate(_:))
        // Tao currently implements willTerminate only. Preserve its delegate and other methods.
        let handler: @convention(block) (AnyObject, NSApplication) -> UInt = { _, _ in
            MainActor.assumeIsolated { RecorderController.shared.nativeTerminationReply() }
        }
        let implementation = imp_implementationWithBlock(handler)
        if class_addMethod(delegateClass, selector, implementation, "Q@:@") { return true }
        imp_removeBlock(implementation)
        return false
    }
}

@_cdecl("ir_start")
func irStart() -> Bool { onMain { RecorderController.shared.start() } }

@_cdecl("ir_stop")
func irStop() -> Bool { onMain { RecorderController.shared.stop() } }

@_cdecl("ir_request_exit")
func irRequestExit() -> Bool { onMain { RecorderController.shared.requestExit() } }

@_cdecl("ir_open_folder")
func irOpenFolder() -> Bool { onMain { RecorderController.shared.openFolder() } }

@_cdecl("ir_status")
func irStatus() -> UnsafeMutablePointer<CChar>? {
    let json: String? = onMain {
        guard let data = try? JSONEncoder().encode(RecorderController.shared.snapshot()) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    return json.flatMap { strdup($0) }
}

@_cdecl("ir_free_status")
func irFreeStatus(_ status: UnsafeMutablePointer<CChar>?) { free(status) }

@MainActor
func recorderBlocksPlayback() -> Bool { RecorderController.shared.blocksPlayback }
