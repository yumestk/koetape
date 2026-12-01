import AppKit
import AVFoundation
import CoreAudio

@main
final class SpikeApp: NSObject, NSApplicationDelegate {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = SpikeApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    private enum State { case idle, starting, recording, stopping }
    private let work = DispatchQueue(label: "dev.interviewrecord.spike.session", qos: .userInitiated)
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 355),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let title = NSTextField(labelWithString: "等待开始")
    private let details = NSTextField(wrappingLabelWithString: "")
    private lazy var startButton = NSButton(title: "Start Recording", target: self, action: #selector(start))
    private lazy var stopButton = NSButton(title: "Stop Recording", target: self, action: #selector(stop))
    private lazy var revealButton = NSButton(title: "打开本次录音目录", target: self, action: #selector(reveal))
    private var state = State.idle
    private var session: RecordingSession?
    private var lastDirectory: URL?
    private var timer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var pendingRouteIssues: [String] = []
    private var quitPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let appName = "InterviewRecord Spike"
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu

        window.title = appName
        window.isReleasedWhenClosed = false
        let notice = NSTextField(wrappingLabelWithString: "录音会同时采集系统声音和默认麦克风，文件仅保存在本机。请先取得必要的录音同意。")
        title.font = .boldSystemFont(ofSize: 19)
        details.isSelectable = true
        let buttons = NSStackView(views: [startButton, stopButton, revealButton])
        let stack = NSStackView(views: [notice, buttons, title, details])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 13
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
                notice.widthAnchor.constraint(equalTo: stack.widthAnchor),
                details.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
        updateButtons()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.finish(reason: "system-sleep", issues: ["macOS reported that the system was entering sleep."])
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if state == .idle { return .terminateNow }
        quitPending = true
        finish(reason: "app-quit")
        return .terminateLater
    }

    @objc private func start() {
        guard state == .idle else { return }
        state = .starting
        lastDirectory = nil
        title.stringValue = "正在检查麦克风权限"
        details.stringValue = ""
        updateButtons()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startAuthorized()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted { self.startAuthorized() }
                    else { self.showMicrophoneDenied() }
                }
            }
        case .denied, .restricted:
            showMicrophoneDenied()
        @unknown default:
            settle(status: "无法确认麦克风权限", issues: ["检查系统设置中的麦克风权限。"])
        }
    }

    private func showMicrophoneDenied() {
        settle(status: "麦克风访问未获授权", issues: ["打开系统设置 → 隐私与安全性 → 麦克风，检查本应用的权限。"])
    }

    private func startAuthorized() {
        if quitPending {
            settle(status: "已取消启动", issues: [])
            return
        }
        title.stringValue = "正在启动采集"
        details.stringValue = "如系统弹出系统音频录制授权，请在提示中选择。"
        work.async { [weak self] in
            do {
                let session = try RecordingSession()
                do {
                    try session.start()
                    DispatchQueue.main.async { self?.started(session) }
                } catch {
                    let result = session.finish(reason: "start-failed", issues: [error.localizedDescription])
                    DispatchQueue.main.async { self?.show(result) }
                }
            } catch {
                let issue = error.localizedDescription
                DispatchQueue.main.async { self?.settle(status: "无法创建录音目录", issues: [issue]) }
            }
        }
    }

    private func started(_ session: RecordingSession) {
        self.session = session
        state = .recording
        if quitPending {
            finish(reason: "app-quit")
            return
        }
        watchOutputChanges(for: session)
        updateButtons()
        refreshRecordingStatus()
        timer = Timer.scheduledTimer(timeInterval: 0.25, target: self,
                                     selector: #selector(refreshRecordingStatus), userInfo: nil, repeats: true)
    }

    private var outputRouteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func watchOutputChanges(for session: RecordingSession) {
        var address = outputRouteAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self, weak session] _, _ in
            MainActor.assumeIsolated {
                guard let self, let session, self.session === session else { return }
                self.finish(reason: "output-route-changed", issues: ["macOS reported a default output device change."])
            }
        }
        let result = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        if result == noErr { routeListener = listener }
        else { pendingRouteIssues.append(CaptureError("Watch default output device", result).message) }
    }

    @objc private func refreshRecordingStatus() {
        guard state == .recording, let session else { return }
        let system = session.systemWriter?.liveStatus()
        let mic = session.microphoneWriter?.liveStatus()
        if system?.hasError == true || mic?.hasError == true {
            finish(reason: "capture-error")
            return
        }
        if !session.microphoneRunning {
            finish(reason: "microphone-interrupted", issues: ["AVAudioEngine reported that microphone capture had stopped."])
            return
        }
        title.stringValue = String(format: "录音中 · %.1f 秒", session.elapsedSeconds)
        details.stringValue = "系统声音　\(system?.display ?? "等待样本")\n麦克风　　\(mic?.display ?? "等待样本")"
    }

    @objc private func stop() { finish(reason: "user-stop") }

    private func finish(reason: String, issues: [String] = []) {
        guard state == .recording, let session else { return }
        state = .stopping
        timer?.invalidate()
        timer = nil
        if let listener = routeListener {
            var address = outputRouteAddress
            let result = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            if result != noErr { pendingRouteIssues.append(CaptureError("Remove default output observer", result).message) }
            routeListener = nil
        }
        let allIssues = issues + pendingRouteIssues
        pendingRouteIssues.removeAll()
        self.session = nil
        title.stringValue = "正在停止并保存录音"
        updateButtons()
        work.async { [weak self] in
            let result = session.finish(reason: reason, issues: allIssues)
            DispatchQueue.main.async { self?.show(result) }
        }
    }

    private func show(_ result: RecordingResult) {
        lastDirectory = result.directory
        settle(status: result.status, issues: result.issues)
    }

    private func settle(status: String, issues: [String]) {
        state = .idle
        title.stringValue = status
        details.stringValue = issues.prefix(4).joined(separator: "\n")
        updateButtons()
        if !issues.isEmpty { NSLog("%@: %@", status, issues.joined(separator: " | ")) }
        if quitPending { NSApp.reply(toApplicationShouldTerminate: true) }
    }

    private func updateButtons() {
        startButton.isEnabled = state == .idle
        stopButton.isEnabled = state == .recording
        revealButton.isEnabled = state == .idle && lastDirectory != nil
    }

    @objc private func reveal() {
        if let lastDirectory { NSWorkspace.shared.open(lastDirectory) }
    }
}
