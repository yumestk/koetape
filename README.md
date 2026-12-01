# InterviewRecord

InterviewRecord 是 macOS 本地双轨录音工具。它通过 Core Audio Process Tap 采集系统声音，通过 AVAudioEngine 采集默认麦克风，并分别保存为 WAV。录制由用户启动，开始前请取得必要的录音同意。

## Tauri 桌面应用

构建需要 macOS 14.2+、包含相关 macOS SDK 的 Xcode Command Line Tools 或 Xcode、Rust stable 和 Node.js 20.19+ 或 22.12+。已构建验证的宿主为 Apple Silicon，macOS 26.4、Swift 6.3.1、Rust 1.99.1、Node 22.22.2。

```sh
npm ci
npm run tauri -- build --bundles app
open 'src-tauri/target/release/bundle/macos/InterviewRecord.app'
```

请通过 Finder 或 `open` 启动上述 Bundle 测试实际权限。`npm run tauri -- dev` 可用于修改界面。Bundle ID 为 `dev.interviewrecord.desktop`，系统可能为这个身份单独申请录音权限。首次点击 **Start Recording** 时先确认麦克风权限，系统音频权限在启动 Core Audio 时由系统处理。临时签名重建后可能需要重新核对授权。

### 真机验收

1. 退出 Spike，打开 Tauri 应用，点击 **Start Recording**。依据提示允许麦克风和系统音频，播放一段系统音频并同时对麦克风说话。录制 1–3 分钟，核对计时和两路输入状态。
2. 点击 **Stop Recording**，待保存完成后点击 **Open Recording Folder**。分别播放 `system.wav` 和 `microphone.wav`，核对内容并用 `afinfo system.wav microphone.wav` 检查文件。将会话目录传给 `tools/diagnose-sync`。验证实际偏移或漂移时，按下文流程播放共同标记。
3. 再开始一轮并快速重复点击，确认只产生一个新目录。分别在录音中关闭窗口、按 ⌘Q，确认保存完成后应用退出，目录内 WAV 可播放。若系统授权弹窗还在等待选择，请先处理弹窗。
4. 用系统设置分别撤销麦克风和系统音频权限并重新打开应用。核对提示和文件结果。未收到系统样本或只有静音时，逐项检查播放源和系统权限。

### 实现与接口

- `desktop/` 负责界面与状态展示，Rust 暴露 `start_recording`、`stop_recording`、`recorder_status` 和 `open_recording_folder`。状态包含 `phase`、`elapsedSeconds`、两路输入、会话目录与错误。
- `src-tauri/build.rs` 将现有 Swift 采集、写盘、会话源码与 `RecorderBridge.swift` 编成静态库并链接进主进程。Swift 控制器串行管理会话，在后台启动、停止和写盘。关闭窗口与应用退出共享收尾路径。⌘Q 和 Dock 退出经 AppKit 的终止委托等待保存。升级 Tauri/tao 后应回归这条路径。进程异常终止时，正在写入的 WAV 可能来不及完成文件头。
- 两个应用入口使用同一录音根目录 `~/Library/Application Support/InterviewRecord Spike/Recordings/`，每次录音有自己的 UUID 子目录。后续资料库可以读取 `system.wav`、`microphone.wav` 和 `timeline.json` 的 schema v1。录音目录和诊断格式可独立于前端使用。

### 自动化回归

```sh
python3 tools/test_diagnose_sync.py -v
mkdir -p build/swift-cache
xcrun swiftc -target "$(uname -m)-apple-macosx14.2" -module-cache-path build/swift-cache \
  -swift-version 5 -warnings-as-errors -O -o build/test-recorder \
  Sources/Capture.swift Sources/TrackWriter.swift Sources/RecordingSession.swift \
  src-tauri/RecorderBridge.swift tools/test-recorder.swift
build/test-recorder
```

[macOS Bundle 与 Info.plist](https://v2.tauri.app/distribute/macos-application-bundle/) · [Tauri 命令](https://v2.tauri.app/develop/calling-rust/)

## 原生 macOS 双轨录音 Spike

原生 macOS 应用。点击 **Start Recording** 后采集全局系统播放声音和默认麦克风。停止后，可以在 Finder 打开会话目录，分别播放两份 WAV 并查看时间轴。

### 构建与运行

需要 macOS 14.2 或更新版本、包含 macOS 14.2 或更新 SDK 的 Xcode Command Line Tools 或 Xcode。本机编译的架构与当前终端一致，首测平台为 Apple Silicon。

```sh
./build.sh
open 'build/InterviewRecord Spike.app'
```

构建脚本执行 Swift 编译、`Info.plist` 检查与临时签名校验。通过 Finder 或 `open` 启动 `.app`，使录音权限以应用 Bundle 身份申请。首次点击录音时先检查麦克风授权，Core Audio 启动时由系统处理系统音频授权。应用 ID 为 `dev.interviewrecord.macos-spike`。测试授权时保持同一构建，重新签名或重建可能改变 macOS 对临时签名身份的识别。

授权入口为 **系统设置 → 隐私与安全性 → 麦克风** 和 **屏幕与系统音频录制**，名称随系统版本与语言变化。调整权限后退出应用再打开。录音在本机处理，开始前请取得必要同意。

### 输出

每次开始采集都会建立独立会话目录 `~/Library/Application Support/InterviewRecord Spike/Recordings/<会话 ID>/`。停止后点击 **打开本次录音目录**。

| 文件 | 内容 |
| --- | --- |
| `system.wav` | Core Audio 全局立体声 Process Tap 经私有聚合设备送来的系统声 |
| `microphone.wav` | AVAudioEngine 读取的默认输入设备 |
| `timeline.json` | 会话状态、两轨实际文件参数、时间戳和诊断 |

WAV 使用 16-bit PCM，沿用每路的原始采样率及声道数。写入线程由 AudioToolbox 管理，开始时初始化其异步缓冲，停止时刷新并重新读取文件头核对帧数。启动失败或中途出错时，目录保留已写文件和可保存的诊断。没有样本或只有近静音信号的轨道会显式提示。近静音阈值为 −80 dBFS。

### 人工验收

1. **真实双轨**。先接好耳机，播放一段可以辨认的音频。点击 **Start Recording** 并按提示授权，同时对麦克风说几句。录 2–5 分钟并停止。用 QuickTime Player 或 `afplay` 分别听两个文件，确认系统轨是播放内容，麦克风轨是说话声音。应用显示检测到信号只能说明后端收到波形，仍需实际试听确认来源。
2. **时间对齐**。用内置扬声器另录一轮，开始和结束各播放一次 `afplay /System/Library/Sounds/Ping.aiff`。两轨应都出现可定位的事件，麦克风轨会包含扬声器到麦克风的物理延迟。记录相同事件在两份 WAV 中的位置，分别加上对应轨的首帧时间，再比较头尾的差值。首包无有效时间戳时，使用附近的有效锚点及其 `fileFrame` 做换算。
3. **权限、静音、重复启停**。分别测试麦克风拒绝和系统音频拒绝，记录系统提示和应用状态。用新 macOS 用户账户可复测首次弹窗。恢复授权后关闭播放、开始录音并等待几秒，再播放一段声音，观察系统轨从等待或静音到检测到信号。连续录停两次，核对目录不同、上一条音频仍可播放。主动切换系统输出可验证中断保存。
4. **长录**。保持电源和有效输入，录 30–60 分钟。查看活动监视器中的内存和磁盘写入，结束后比较文件帧数、时长与时间戳诊断。默认输出切换或系统进入睡眠时，Spike 会尝试结束并保存当前录音。

在会话目录运行以下命令读取文件参数和诊断。

```sh
afinfo system.wav microphone.wav
plutil -p timeline.json
```

`hostSecondsFromSessionStart` 来自两路的首帧宿主时钟。`deviceSampleTime` 保留各自设备的采样位置，两设备的采样值不能直接相减。文件从各自的首个录制样本起算，没有插入对齐静音。`microphoneMinusSystemStartSeconds` 是两路**首个有效宿主时间戳**之差，正值表示麦克风更晚。`microphoneMinusSystemDurationSeconds` 比较实际 WAV 时长。`microphoneMinusSystemDriftSeconds` 比较各轨首末有效时间戳跨度与对应文件采样跨度的差，存在已知缺口或数据不足时该值省略。每路保留首末包、约每秒一个锚点及观测到的时间戳断点。

[Apple Process Taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) · [Apple 麦克风授权](https://developer.apple.com/documentation/avfoundation/requesting-authorization-to-capture-and-save-media) · [Apple 异步音频写入](https://developer.apple.com/documentation/audiotoolbox/extaudiofilewriteasync(_:_:_:))

## 双轨时间对齐诊断

需要 Python 3.10+，使用标准库。录音完成后把会话目录传给工具。默认在系统轨首尾各读一个最多 8 秒的窗口，`--middle` 增加中段。若标记不在这些窗口里，重复使用 `--at` 指定它在 **系统 WAV** 中的近似秒数。每个手动窗口为该秒数前后各 0.6 秒，实际匹配位置随波形而定。

```sh
tools/diagnose-sync "$SESSION" --middle
tools/diagnose-sync "$SESSION" --at 6 --at 150 --at 293
tools/diagnose-sync "$SESSION" --middle --json
python3 tools/test_diagnose_sync.py -v
```

`--lag 0.4` 是互相关搜索默认半径，单位为秒。有匹配的元数据时用两个 WAV 的估计零点差定位麦克风搜索中心。超出默认范围时调大半径，最高 2 秒。JSON 写入标准输出。诊断只读取原始 WAV 和 `timeline.json`。

### 在 Mac 上录制约 5 分钟的校验音频

1. 选择 MacBook 内置扬声器和默认麦克风，音量设为清楚可听，避免削波。录制期间保持设备、音量和 MacBook 位置稳定。
2. 打开 Spike，点击 **Start Recording**。在开始后约 3–6 秒、中间约 150 秒、停止前约 3–6 秒，从终端分别运行一次 `tools/play-sync-marker`。播放前后保持安静，每处只播放一次。该命令通过 `afplay` 从当前系统输出播放短扫频。
3. 最后一个标记播放完再等待几秒，停止录音。将 Finder 中的录音会话目录拖入终端作为 `$SESSION`，运行诊断。如果自动窗口匹配不确定，先在系统轨试听定位，再用 `--at` 重试。
4. 查看首尾偏移、偏移变化和中段是否符合趋势。随后用同一流程做 30–60 分钟复测。

指标定义、可信度和实际验证记录见 [双轨时间对齐诊断报告](SYNC-DIAGNOSTICS.md)。
