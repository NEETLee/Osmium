import AVFoundation
import ApplicationServices
import Cocoa
import CFNetwork
import CoreGraphics
import CoreHID
import FlutterMacOS
import GameController
import ImageIO
import IOKit.pwr_mgt
import ServiceManagement
import SystemConfiguration
import UniformTypeIdentifiers
import UserNotifications

@available(macOS 15.0, *)
private final class HostGamepadDelegate: HIDVirtualDeviceDelegate {
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType,
      id: HIDReportID?, data: Data) async throws {}

  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType,
      id: HIDReportID?, maxSize: Int) async throws -> Data { Data() }
}

@available(macOS 15.0, *)
@MainActor private final class HostGamepads {
  private static let descriptor = Data([
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x05, 0x09, 0x19, 0x01, 0x29, 0x0b,
    0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0b, 0x81, 0x02, 0x95, 0x05,
    0x81, 0x03, 0x05, 0x01, 0x09, 0x39, 0x15, 0x00, 0x25, 0x07, 0x75, 0x04,
    0x95, 0x01, 0x81, 0x42, 0x81, 0x03, 0x09, 0x30, 0x09, 0x31, 0x09, 0x33,
    0x09, 0x34, 0x16, 0x00, 0x80, 0x26, 0xff, 0x7f, 0x75, 0x10, 0x95, 0x04,
    0x81, 0x02, 0x09, 0x32, 0x09, 0x35, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75,
    0x08, 0x95, 0x02, 0x81, 0x02, 0xc0,
  ])
  private let delegate = HostGamepadDelegate()
  private var devices: [UInt8: HIDVirtualDevice] = [:]
  private var pending: [UInt8: Data] = [:]
  private var tasks: [UInt8: Task<Void, Never>] = [:]

  func update(_ bytes: Data) {
    guard let index = bytes.first, index < 4 else { return }
    if bytes.count == 1 {
      tasks.removeValue(forKey: index)?.cancel()
      pending[index] = nil
      devices[index] = nil
      return
    }
    guard bytes.count == 14 else { return }
    pending[index] = Data(bytes.dropFirst())
    guard tasks[index] == nil else { return }
    tasks[index] = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      if devices[index] == nil {
        let properties = HIDVirtualDevice.Properties(descriptor: Self.descriptor, vendorID: 0,
          productID: UInt32(index) + 1, product: "Osmium Gamepad")
        if let device = HIDVirtualDevice(properties: properties) {
          await device.activate(delegate: delegate)
          if Task.isCancelled { return }
          devices[index] = device
        }
      }
      while let report = pending.removeValue(forKey: index), let device = devices[index] {
        try? await device.dispatchInputReport(data: report, timestamp: SuspendingClock.now)
        if Task.isCancelled { return }
      }
      tasks[index] = nil
    }
  }

  func reset() {
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    pending.removeAll()
    devices.removeAll()
  }
}

private final class VideoTexture: NSObject, FlutterTexture {
  private typealias Create = @convention(c) (UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?) -> Void) -> Int64
  private typealias Destroy = @convention(c) (Int64) -> Void
  private typealias Copy = @convention(c) (Int64) -> UnsafeMutableRawPointer?

  private let registry: FlutterTextureRegistry
  private let engine: UnsafeMutableRawPointer
  private let destroy: Destroy
  private let copy: Copy
  private let frameLock = NSLock()
  private var framePending = false
  private(set) var textureId: Int64 = 0
  private(set) var surfaceId: Int64 = 0

  init?(registry: FlutterTextureRegistry) {
    guard let url = Bundle.main.privateFrameworksURL?.appendingPathComponent("libosmium_mac_engine.dylib"),
          let engine = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { return nil }
    guard let make = dlsym(engine, "OsmiumMac_CreateFrameSink"),
          let drop = dlsym(engine, "OsmiumMac_DestroyFrameSink"),
          let read = dlsym(engine, "OsmiumMac_CopyPixelBuffer") else {
      dlclose(engine)
      return nil
    }
    self.registry = registry
    self.engine = engine
    destroy = unsafeBitCast(drop, to: Destroy.self)
    copy = unsafeBitCast(read, to: Copy.self)
    super.init()
    surfaceId = unsafeBitCast(make, to: Create.self)(Unmanaged.passUnretained(self).toOpaque()) { ctx in
      if let ctx { Unmanaged<VideoTexture>.fromOpaque(ctx).takeUnretainedValue().frameReady() }
    }
    textureId = registry.register(self)
    if textureId == 0 { close(); return nil }
  }

  private func frameReady() {
    frameLock.lock()
    if framePending { frameLock.unlock(); return }
    framePending = true
    frameLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.frameLock.lock()
      self.framePending = false
      self.frameLock.unlock()
      if self.textureId != 0 { self.registry.textureFrameAvailable(self.textureId) }
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    // The registry may make one last raster-thread call during unregister.
    // The native mailbox lookup is synchronized and returns nil once removed.
    guard let pixelBuffer = copy(surfaceId) else { return nil }
    return Unmanaged<CVPixelBuffer>.fromOpaque(pixelBuffer)
  }

  func close() {
    if textureId != 0 { registry.unregisterTexture(textureId); textureId = 0 }
    destroy(surfaceId)
  }

  deinit { dlclose(engine) }
}

private final class InputEvents: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?
  var onChange: (() -> Void)?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    onChange?()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    onChange?()
    return nil
  }
}

private final class AnnouncementWindowController: NSObject, NSWindowDelegate {
  private var window: NSWindow?
  private var closeButton: NSButton?
  private var hintLabel: NSTextField?
  private var timer: Timer?
  private var remainingSeconds: Int
  private var completion: ((Bool) -> Void)?
  private var closedByUser = false

  init(title: String, content: String, important: Bool, closeDelaySec: Int, completion: @escaping (Bool) -> Void) {
    let clamped = important ? max(1, min(60, closeDelaySec)) : 0
    self.remainingSeconds = clamped
    self.completion = completion
    super.init()

    let style: NSWindow.StyleMask = [.titled, .closable]
    let win = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 390),
      styleMask: style,
      backing: .buffered,
      defer: false
    )
    win.title = important ? "Osmium · 重要公告" : "Osmium · 系统公告"
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.standardWindowButton(.closeButton)?.isEnabled = clamped <= 0
    if important {
      win.level = .floating
    }
    win.center()

    // Keep contentView's autoresizing mask enabled so NSWindow sizes it cleanly.
    let root = NSView(frame: win.contentLayoutRect)
    win.contentView = root

    let badge = NSTextField(labelWithString: important ? "  重要公告  " : "  系统公告  ")
    badge.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    badge.textColor = important ? NSColor.systemRed : NSColor.controlAccentColor
    badge.wantsLayer = true
    badge.layer?.cornerRadius = 9
    badge.layer?.backgroundColor = (important ? NSColor.systemRed : NSColor.controlAccentColor)
      .withAlphaComponent(0.14).cgColor
    badge.translatesAutoresizingMaskIntoConstraints = false

    let titleLabel = NSTextField(wrappingLabelWithString: title)
    titleLabel.font = NSFont.systemFont(ofSize: 19, weight: .semibold)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    scroll.drawsBackground = true
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 456, height: 220))
    textView.isEditable = false
    textView.isSelectable = true
    textView.drawsBackground = false
    textView.font = NSFont.systemFont(ofSize: 13.5)
    textView.textColor = NSColor.labelColor
    textView.textContainerInset = NSSize(width: 8, height: 8)
    textView.minSize = NSSize(width: 0, height: 0)
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.containerSize = NSSize(width: 456, height: CGFloat.greatestFiniteMagnitude)
    textView.textContainer?.widthTracksTextView = true
    textView.string = content
    scroll.documentView = textView

    let hint = NSTextField(labelWithString: clamped > 0 ? "请先阅读此重要公告，\(clamped) 秒后可关闭" : "")
    hint.font = NSFont.systemFont(ofSize: 12)
    hint.textColor = NSColor.secondaryLabelColor
    hint.isHidden = clamped <= 0
    hint.translatesAutoresizingMaskIntoConstraints = false
    self.hintLabel = hint

    let btn = NSButton(
      title: clamped > 0 ? "关闭 (\(clamped)s)" : "我知道了",
      target: self,
      action: #selector(handleClosePressed)
    )
    btn.bezelStyle = .rounded
    btn.keyEquivalent = "\r"
    btn.isEnabled = clamped <= 0
    btn.translatesAutoresizingMaskIntoConstraints = false
    self.closeButton = btn

    root.addSubview(badge)
    root.addSubview(titleLabel)
    root.addSubview(scroll)
    root.addSubview(hint)
    root.addSubview(btn)

    NSLayoutConstraint.activate([
      badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
      badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

      titleLabel.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 8),
      titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
      titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

      scroll.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
      scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
      scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
      scroll.bottomAnchor.constraint(equalTo: btn.topAnchor, constant: -16),

      hint.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
      hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
      hint.trailingAnchor.constraint(lessThanOrEqualTo: btn.leadingAnchor, constant: -12),

      btn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
      btn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
      btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),
    ])

    self.window = win
    if clamped > 0 {
      timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
        guard let self else { t.invalidate(); return }
        self.remainingSeconds = max(0, self.remainingSeconds - 1)
        if self.remainingSeconds <= 0 {
          t.invalidate()
          self.timer = nil
          self.closeButton?.title = "我知道了"
          self.closeButton?.isEnabled = true
          self.window?.standardWindowButton(.closeButton)?.isEnabled = true
          self.hintLabel?.stringValue = "阅读倒计时已结束，现在可以关闭公告"
        } else {
          self.closeButton?.title = "关闭 (\(self.remainingSeconds)s)"
          self.hintLabel?.stringValue = "请先阅读此重要公告，\(self.remainingSeconds) 秒后可关闭"
        }
      }
    }
  }

  func show() {
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func handleClosePressed() {
    guard remainingSeconds <= 0 else { return }
    closedByUser = true
    window?.close()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if remainingSeconds > 0 { return false }
    closedByUser = true
    return true
  }

  func windowWillClose(_ notification: Notification) {
    timer?.invalidate()
    timer = nil
    let done = completion
    completion = nil
    window = nil
    done?(closedByUser)
  }
}

private final class ChatVoiceAudioBridge {
  private static let sampleRate: Double = 16_000
  private static let channels: UInt16 = 1
  private static let bitsPerSample: UInt16 = 16
  private static let maxDurationMs: Int = 60_000
  private static let maxPcmBytes: Int = 16_000 * 2 * 60

  private let lock = NSLock()
  private var engine: AVAudioEngine?
  private var pcmData = Data()
  private var currentLevel: Double = 0.0
  private var startTime: Date?
  private var isRecording = false
  private var player: AVAudioPlayer?

  func startRecording(completion: @escaping (Bool) -> Void) {
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    switch status {
    case .authorized:
      completion(startEngineLocked())
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
        DispatchQueue.main.async {
          guard let self, granted else { completion(false); return }
          completion(self.startEngineLocked())
        }
      }
    default:
      completion(false)
    }
  }

  private func startEngineLocked() -> Bool {
    cancelRecording()

    let audioEngine = AVAudioEngine()
    let inputNode = audioEngine.inputNode
    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
          let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.sampleRate,
            channels: AVAudioChannelCount(Self.channels),
            interleaved: true
          ),
          let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
      return false
    }

    lock.lock()
    pcmData = Data(capacity: 64 * 1024)
    currentLevel = 0.0
    startTime = Date()
    isRecording = true
    engine = audioEngine
    lock.unlock()

    let ratio = Self.sampleRate / inputFormat.sampleRate
    inputNode.installTap(onBus: 0, bufferSize: 1600, format: inputFormat) { [weak self] buffer, _ in
      guard let self else { return }
      let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
      guard outFrames > 0,
            let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
        return
      }
      var provided = false
      var error: NSError?
      let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
        if provided {
          outStatus.pointee = .noDataNow
          return nil
        }
        provided = true
        outStatus.pointee = .haveData
        return buffer
      }
      if status == .error || error != nil { return }
      let count = Int(outBuffer.frameLength)
      guard count > 0, let samples = outBuffer.int16ChannelData?[0] else { return }

      var sumSq = 0.0
      var chunk = Data(capacity: count * 2)
      for i in 0..<count {
        let s = samples[i]
        let norm = Double(s) / 32768.0
        sumSq += norm * norm
        var le = s.littleEndian
        withUnsafeBytes(of: &le) { chunk.append(contentsOf: $0) }
      }
      let rms = sqrt(sumSq / Double(count))
      let level = min(1.0, max(0.0, rms * 3.5))

      self.lock.lock()
      if self.isRecording {
        let remaining = Self.maxPcmBytes - self.pcmData.count
        if remaining > 0 {
          if chunk.count <= remaining {
            self.pcmData.append(chunk)
          } else {
            self.pcmData.append(chunk.prefix(remaining))
          }
        }
        self.currentLevel = level
      }
      self.lock.unlock()
    }

    do {
      audioEngine.prepare()
      try audioEngine.start()
      return true
    } catch {
      cancelRecording()
      return false
    }
  }

  func getRecordLevel() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    guard isRecording, let start = startTime else {
      return ["level": 0.0, "durationMs": 0]
    }
    let elapsedMs = min(Self.maxDurationMs, max(0, Int(Date().timeIntervalSince(start) * 1000.0)))
    return ["level": currentLevel, "durationMs": elapsedMs]
  }

  func stopRecording() -> [String: Any]? {
    let audioEngine: AVAudioEngine?
    let pcm: Data
    let elapsedMs: Int
    lock.lock()
    audioEngine = engine
    engine = nil
    let wasRecording = isRecording
    isRecording = false
    pcm = pcmData
    pcmData = Data()
    currentLevel = 0.0
    elapsedMs = startTime.map { max(0, Int(Date().timeIntervalSince($0) * 1000.0)) } ?? 0
    startTime = nil
    lock.unlock()

    if let audioEngine {
      audioEngine.inputNode.removeTap(onBus: 0)
      audioEngine.stop()
    }

    guard wasRecording, pcm.count >= 1600 else { return nil }
    let wav = Self.buildWavFromPcm16Mono(pcm)
    let exactDurationMs = max(500, Int((Double(pcm.count) / (Self.sampleRate * 2.0) * 1000.0).rounded()))
    let durationMs = min(Self.maxDurationMs, max(500, max(elapsedMs, exactDurationMs)))
    return [
      "bytes": FlutterStandardTypedData(bytes: wav),
      "durationMs": durationMs,
    ]
  }

  func cancelRecording() {
    let audioEngine: AVAudioEngine?
    lock.lock()
    audioEngine = engine
    engine = nil
    isRecording = false
    pcmData = Data()
    currentLevel = 0.0
    startTime = nil
    lock.unlock()

    if let audioEngine {
      audioEngine.inputNode.removeTap(onBus: 0)
      audioEngine.stop()
    }
  }

  func playWavBytes(_ data: Data) -> Bool {
    stopWavPlayback()
    guard !data.isEmpty else { return false }
    do {
      let audioPlayer = try AVAudioPlayer(data: data)
      audioPlayer.prepareToPlay()
      guard audioPlayer.play() else { return false }
      player = audioPlayer
      return true
    } catch {
      return false
    }
  }

  func stopWavPlayback() {
    player?.stop()
    player = nil
  }

  func isWavPlaying() -> Bool {
    return player?.isPlaying == true
  }

  private static func buildWavFromPcm16Mono(_ pcm: Data) -> Data {
    var wav = Data(capacity: 44 + pcm.count)
    func appendLE(_ value: UInt32) {
      var v = value.littleEndian
      withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
    }
    func appendLE(_ value: UInt16) {
      var v = value.littleEndian
      withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
    }
    let sampleRateU32 = UInt32(sampleRate)
    let blockAlign = channels * (bitsPerSample / 8)
    let byteRate = sampleRateU32 * UInt32(blockAlign)
    let dataSize = UInt32(pcm.count)

    wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
    appendLE(36 + dataSize)
    wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
    wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
    appendLE(UInt32(16))
    appendLE(UInt16(1)) // PCM
    appendLE(channels)
    appendLE(sampleRateU32)
    appendLE(byteRate)
    appendLE(blockAlign)
    appendLE(bitsPerSample)
    wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
    appendLE(dataSize)
    wav.append(pcm)
    return wav
  }
}

final class OsmiumNativePlugin: NSObject, FlutterPlugin {
  private let registry: FlutterTextureRegistry
  private let events = InputEvents()
  private let chatAudio = ChatVoiceAudioBridge()
  private var video: VideoTexture?
  private var mouseMonitor: Any?
  private var systemKeyTap: CFMachPort?
  private var systemKeySource: CFRunLoopSource?
  private var interceptedKeys: [Int64: Int] = [:]
  private var sleepAssertion: IOPMAssertionID = 0
  private var gamepadTimer: Timer?
  private var hostGamepads: AnyObject?
  private var remoteClipboardRevision: Int?
  private var pads: [GCController] = []
  private var lastStates: [Int: [String: Int]] = [:]
  private var swapFaceButtons = false
  private var backgroundGamepad = false
  private var hostAttention = 0
  private var hostNotification: UUID?
  private var announcementWindow: AnnouncementWindowController?

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = OsmiumNativePlugin(registry: registrar.textures)
    registrar.addMethodCallDelegate(plugin, channel: FlutterMethodChannel(
      name: "com.osmium.mac/native", binaryMessenger: registrar.messenger))
    FlutterEventChannel(name: "com.osmium.mac/input_events", binaryMessenger: registrar.messenger)
      .setStreamHandler(plugin.events)
  }

  private init(registry: FlutterTextureRegistry) {
    self.registry = registry
    super.init()
    events.onChange = { [weak self] in self?.updateGamepadTimer() }
    NotificationCenter.default.addObserver(self, selector: #selector(lostFocus),
      name: NSWindow.didResignKeyNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(clearHostAttention),
      name: NSApplication.didBecomeActiveNotification, object: NSApp)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let enabled = args["enabled"] as? Bool ?? false
    switch call.method {
    case "createSurface":
      video?.close()
      video = VideoTexture(registry: registry)
      result(video.map { ["textureId": $0.textureId, "surfaceHandleId": $0.surfaceId] })
    case "rebindSurface": result(video?.surfaceId ?? 0)
    case "destroySurface":
      video?.close()
      video = nil
      result(nil)
    case "setPointerCapture": result(setPointerCapture(enabled))
    case "setSystemKeyCapture": result(setSystemKeyCapture(enabled))
    case "isAccessibilityTrusted":
      if args["prompt"] as? Bool == true {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        result(AXIsProcessTrustedWithOptions(options as CFDictionary))
      } else { result(AXIsProcessTrusted()) }
    case "isFullScreen": result(NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false)
    case "setFullScreen":
      if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.styleMask.contains(.fullScreen) != enabled {
        window.toggleFullScreen(nil)
      }
      result(nil)
    case "setPreventSleep": setPreventSleep(enabled); result(nil)
    case "getComputerName": result(Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
    case "showMainWindow":
      (NSApp.delegate as? AppDelegate)?.showWindow()
      result(nil)
    case "showAnnouncementWindow":
      let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = (args["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let important = args["important"] as? Bool == true
      let closeDelaySec = args["closeDelaySec"] as? Int ?? 0
      guard !title.isEmpty, announcementWindow == nil else {
        result(false)
        return
      }
      let controller = AnnouncementWindowController(
        title: title,
        content: content,
        important: important,
        closeDelaySec: closeDelaySec
      ) { [weak self] completed in
        self?.announcementWindow = nil
        result(completed)
      }
      announcementWindow = controller
      controller.show()
    case "hostSessionStarted":
      (NSApp.delegate as? AppDelegate)?.setHostWindowLocked(args["lockWindow"] as? Bool == true)
      if args["dockAttention"] as? Bool == true && !NSApp.isActive {
        hostAttention = NSApp.requestUserAttention(.criticalRequest)
      }
      if args["notify"] as? Bool == true {
        postHostNotification(args["controllerName"] as? String ?? "")
      }
      result(nil)
    case "hostSessionEnded":
      clearHostAttention()
      hostNotification = nil
      (NSApp.delegate as? AppDelegate)?.setHostWindowLocked(false)
      result(nil)
    case "choosePrivacyWallpaper":
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.jpeg, .png, .bmp]
      panel.canChooseDirectories = false
      panel.begin { response in
        guard response == .OK, let url = panel.url else { result(nil); return }
        DispatchQueue.global(qos: .userInitiated).async {
          let imported = Self.importPrivacyWallpaper(url)
          DispatchQueue.main.async { result(imported) }
        }
      }
    case "privacyWallpaperPath":
      let url = Self.privacyWallpaperURL()
      result(url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil })
    case "desktopWallpaperPath":
      result(NSScreen.main.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }?.path)
    case "systemProxyForUrl":
      guard let raw = args["url"] as? String, let url = URL(string: raw),
            let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
            let choices = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]]
      else { result(nil); return }
      for choice in choices {
        let type = choice[kCFProxyTypeKey as String] as? String
        if type == kCFProxyTypeNone as String { break }
        guard type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
              let host = choice[kCFProxyHostNameKey as String] as? String,
              let port = choice[kCFProxyPortNumberKey as String] as? Int,
              !host.isEmpty, (1...65535).contains(port) else { continue }
        result("PROXY \(host):\(port)")
        return
      }
      result(nil)
    case "hostGamepadReports":
      if #available(macOS 15.0, *), let reports = args["reports"] as? [FlutterStandardTypedData] {
        Task { @MainActor in
          let gamepads = self.hostGamepads as? HostGamepads ?? HostGamepads()
          self.hostGamepads = gamepads
          if reports.isEmpty { gamepads.reset() }
          for report in reports { gamepads.update(report.data) }
          result(nil)
        }
      } else { result(nil) }
    case "supportsHostAudio":
      if #available(macOS 13.0, *) { result(true) } else { result(false) }
    case "readSessionClipboard":
      let board = NSPasteboard.general
      let revision = board.changeCount
      var snapshot: [String: Any] = ["revision": revision]
      let manual = args["manual"] as? Bool == true
      guard manual || ((args["previousRevision"] as? Int).map {
        $0 != revision && remoteClipboardRevision != revision
      } ?? false) else { result(snapshot); return }
      if args["includeFiles"] as? Bool == true,
         let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
         !urls.isEmpty {
        snapshot["paths"] = urls.map(\.path)
      } else if args["includeTextAndImage"] as? Bool == true {
        if let text = board.string(forType: .string), !text.isEmpty {
          if text.utf8.count <= 16 * 1024 * 1024 { snapshot["text"] = text }
        } else if let image = NSImage(pasteboard: board),
                  let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let bmp = bitmap.representation(using: .bmp, properties: [:]), bmp.count <= 64 * 1024 * 1024 {
          snapshot["bmp"] = FlutterStandardTypedData(bytes: bmp)
        }
      }
      result(board.changeCount == revision ? snapshot : ["revision": revision])
    case "writeSessionClipboard":
      let objects: [NSPasteboardWriting]
      switch args["value"] {
      case let text as String:
        objects = [text as NSString]
      case let bmp as FlutterStandardTypedData:
        guard bmp.data.count <= 64 * 1024 * 1024,
              let image = NSImage(data: bmp.data) else { result(false); return }
        objects = [image]
      case let paths as [String] where !paths.isEmpty:
        objects = paths.map { NSURL(fileURLWithPath: $0) }
      default:
        result(false)
        return
      }
      let board = NSPasteboard.general
      board.clearContents()
      let written = board.writeObjects(objects)
      remoteClipboardRevision = board.changeCount
      result(written)
    case "launchApplication":
      guard let path = args["path"] as? String, path.hasPrefix("/"),
            path.lowercased().hasSuffix(".app") else { result(nil); return }
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) { app, _ in
        DispatchQueue.main.async { result(app?.processIdentifier) }
      }
    case "ethernetWakeAddresses":
      guard let store = SCDynamicStoreCreate(nil, "Osmium" as CFString, nil, nil) else {
        result(nil)
        return
      }
      var macs: [String] = []
      var broadcasts: [String] = []
      for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
        guard SCNetworkInterfaceGetInterfaceType(interface) as String? == kSCNetworkInterfaceTypeEthernet as String,
              let name = SCNetworkInterfaceGetBSDName(interface) as String?,
              let mac = SCNetworkInterfaceGetHardwareAddressString(interface) as String?,
              let ipv4 = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString)
                as? [String: Any],
              let addresses = ipv4["Addresses"] as? [String], !addresses.isEmpty else { continue }
        macs.append(mac)
        for (address, mask) in zip(addresses, ipv4["SubnetMasks"] as? [String] ?? []) {
          var ip = in_addr(), subnet = in_addr()
          guard inet_pton(AF_INET, address, &ip) == 1, inet_pton(AF_INET, mask, &subnet) == 1,
                subnet.s_addr != 0, (~UInt32(bigEndian: subnet.s_addr)) > 1 else { continue }
          var broadcast = in_addr(s_addr: ip.s_addr | ~subnet.s_addr)
          var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
          if inet_ntop(AF_INET, &broadcast, &bytes, socklen_t(INET_ADDRSTRLEN)) != nil {
            broadcasts.append(String(cString: bytes))
          }
        }
      }
      result(["macs": macs, "broadcasts": broadcasts])
    case "desktopOptions":
      var options = ["menuBar": (NSApp.delegate as? AppDelegate)?.keepsMenuBarItem == true]
      if #available(macOS 13.0, *) {
        let status = SMAppService.mainApp.status
        options["login"] = status == .enabled || status == .requiresApproval
        options["loginRequiresApproval"] = status == .requiresApproval
      }
      result(options)
    case "setMenuBarEnabled":
      guard let delegate = NSApp.delegate as? AppDelegate else { result(false); return }
      delegate.setMenuBarEnabled(enabled)
      result(true)
    case "setLaunchAtLogin":
      guard #available(macOS 13.0, *) else { result(false); return }
      do {
        let service = SMAppService.mainApp
        if enabled {
          try service.register()
        } else {
          try service.unregister()
        }
        result(true)
      } catch { result(false) }
    case "openLoginItemsSettings":
      if #available(macOS 13.0, *) { SMAppService.openSystemSettingsLoginItems() }
      result(nil)
    case "requestPowerAuthorization":
      result(runSystemEvents("get name"))
    case "performPowerAction":
      switch args["action"] as? String {
      case "restart": _ = runSystemEvents("restart")
      case "shutdown": _ = runSystemEvents("shut down")
      default: break
      }
      result(nil)
    case "hostDisplays":
      let displayKey = NSDeviceDescriptionKey("NSScreenNumber")
      let primary = CGMainDisplayID()
      let displays = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
        guard let id = screen.deviceDescription[displayKey] as? NSNumber else { return nil }
        return (id.uint32Value, screen.localizedName)
      }.sorted { lhs, rhs in
        if lhs.0 == rhs.0 { return false }
        if lhs.0 == primary || rhs.0 == primary { return lhs.0 == primary }
        let a = CGDisplayBounds(lhs.0).origin, b = CGDisplayBounds(rhs.0).origin
        if a.x != b.x { return a.x < b.x }
        if a.y != b.y { return a.y < b.y }
        return lhs.0 < rhs.0
      }
      result(displays.map { $0.1 })
    case "hostPermissionStatus":
      result([
        "screen": hasHostScreenAccess(request: false),
        "input": hasHostInputAccess(request: false),
        "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      ])
    case "openHostPermissionSettings":
      let panes = [
        "screen": "Privacy_ScreenCapture",
        "input": "Privacy_Accessibility",
        "microphone": "Privacy_Microphone",
      ]
      if let key = args["permission"] as? String, let pane = panes[key],
         let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        result(NSWorkspace.shared.open(url))
      } else { result(false) }
    case "hostPermissions":
      guard #available(macOS 12.3, *) else { result("unsupported"); return }
      let request = args["request"] as? Bool ?? false
      if !hasHostScreenAccess(request: request) {
        result("screen")
      } else if !hasHostInputAccess(request: request) {
        result("input")
      } else { result("ready") }
    case "requestMicrophonePermission":
      AVCaptureDevice.requestAccess(for: .audio) { granted in DispatchQueue.main.async { result(granted) } }
    case "getAppVersion": result(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString"))
    case "openExternalUrl":
      guard let text = args["url"] as? String, let url = URL(string: text),
            url.scheme == "https", url.host != nil, url.user == nil else { result(false); return }
      result(NSWorkspace.shared.open(url))
    case "revealInFinder":
      if let path = args["path"] as? String { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
      result(nil)
    case "compressAvatar":
      guard let data = (args["bytes"] as? FlutterStandardTypedData)?.data else { result(nil); return }
      DispatchQueue.global(qos: .userInitiated).async {
        let avatar = Self.compressAvatar(data)
        DispatchQueue.main.async { result(avatar) }
      }
    case "listGamepads":
      syncControllers()
      result(pads.enumerated().map { ["index": $0.offset, "name": $0.element.vendorName ?? $0.element.productCategory,
                                      "vendor": $0.element.productCategory, "profile": gamepadProfile($0.element)] })
    case "openDisplaySettings":
      let modern = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")
      let legacy = URL(string: "x-apple.systempreferences:com.apple.preference.displays")
      let opened = (modern.map { NSWorkspace.shared.open($0) } ?? false) ||
        (legacy.map { NSWorkspace.shared.open($0) } ?? false)
      result(opened)
    case "chatStartVoiceRecord":
      chatAudio.startRecording { ok in result(ok) }
    case "chatGetVoiceRecordLevel":
      result(chatAudio.getRecordLevel())
    case "chatStopVoiceRecord":
      result(chatAudio.stopRecording())
    case "chatCancelVoiceRecord":
      chatAudio.cancelRecording()
      result(nil)
    case "chatPlayWavBytes":
      guard let data = (args["bytes"] as? FlutterStandardTypedData)?.data else { result(false); return }
      result(chatAudio.playWavBytes(data))
    case "chatStopWavPlayback":
      chatAudio.stopWavPlayback()
      result(nil)
    case "chatIsWavPlaying":
      result(chatAudio.isWavPlaying())
    case "configureGamepad":
      swapFaceButtons = args["swapFaceButtons"] as? Bool ?? false
      backgroundGamepad = args["background"] as? Bool ?? false
      GCController.shouldMonitorBackgroundEvents = backgroundGamepad
      result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private static func privacyWallpaperURL() -> URL? {
    guard let identifier = Bundle.main.bundleIdentifier,
          let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    return support.appendingPathComponent(identifier, isDirectory: true)
      .appendingPathComponent("privacy-wallpaper.jpg")
  }

  private static func importPrivacyWallpaper(_ url: URL) -> Bool {
    guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          file.isRegularFile == true, let size = file.fileSize, size > 0, size <= 64 * 1024 * 1024,
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
          ] as CFDictionary), let target = privacyWallpaperURL() else { return false }
    let data = NSMutableData()
    guard let output = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(output) else { return false }
    do {
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try (data as Data).write(to: target, options: .atomic)
      return true
    } catch {
      return false
    }
  }

  private static func compressAvatar(_ data: Data) -> String? {
    guard data.count <= 20 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
          ] as CFDictionary),
          let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let size = CGFloat(128)
    let scale = size / CGFloat(min(image.width, image.height))
    let width = CGFloat(image.width) * scale
    let height = CGFloat(image.height) * scale
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height))
    guard let square = context.makeImage() else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, square, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
    guard CGImageDestinationFinalize(dest), out.length <= 48 * 1024 else { return nil }
    return "data:image/jpeg;base64," + out.base64EncodedString()
  }

  private func setPointerCapture(_ enabled: Bool) -> Bool {
    if !enabled {
      guard let monitor = mouseMonitor else { return false }
      NSEvent.removeMonitor(monitor)
      mouseMonitor = nil
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
      return false
    }
    if mouseMonitor != nil { return true }
    guard NSApp.keyWindow != nil, CGAssociateMouseAndMouseCursorPosition(0) == .success else { return false }
    NSCursor.hide()
    mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [
      .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown
    ]) { [weak self] event in
      guard let self else { return event }
      if event.type == .keyDown {
        if event.keyCode == 53 { self.lostFocus(); return nil }  // Escape
        return event
      }
      self.events.sink?(["kind": "pointer_delta", "dx": event.deltaX, "dy": event.deltaY])
      return event  // Flutter still receives mouse buttons and wheel separately.
    }
    if mouseMonitor == nil {
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
    }
    return mouseMonitor != nil
  }

  private func releaseSystemKeys() {
    for usage in interceptedKeys.values {
      events.sink?(["kind": "system_key", "usage": usage, "isDown": false])
    }
    interceptedKeys.removeAll()
  }

  private func hasHostScreenAccess(request: Bool) -> Bool {
    if CGPreflightScreenCaptureAccess() { return true }
    guard request else { return false }
    return CGRequestScreenCaptureAccess() || CGPreflightScreenCaptureAccess()
  }

  private func hasHostInputAccess(request: Bool) -> Bool {
    if AXIsProcessTrusted() || CGPreflightPostEventAccess() { return true }
    guard request else { return false }
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    return AXIsProcessTrustedWithOptions(options as CFDictionary) || CGPreflightPostEventAccess()
  }

  private func setSystemKeyCapture(_ enabled: Bool) -> Bool {
    if !enabled {
      releaseSystemKeys()
      if let source = systemKeySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
      if let tap = systemKeyTap { CFMachPortInvalidate(tap) }
      systemKeySource = nil
      systemKeyTap = nil
      return false
    }
    if systemKeyTap != nil { return true }
    guard AXIsProcessTrusted() else { return false }
    let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
      options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let plugin = Unmanaged<OsmiumNativePlugin>.fromOpaque(context).takeUnretainedValue()
        return plugin.interceptSystemKey(type, event) ? nil : Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
      let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
    systemKeyTap = tap
    systemKeySource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
  }

  private func interceptSystemKey(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      releaseSystemKeys()
      if let tap = systemKeyTap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
      return false
    }
    guard NSApp.isActive, NSApp.keyWindow != nil, let sink = events.sink else { return false }
    let key = event.getIntegerValueField(.keyboardEventKeycode)
    if type == .keyUp {
      guard let usage = interceptedKeys.removeValue(forKey: key) else { return false }
      sink(["kind": "system_key", "usage": usage, "isDown": false])
      return true
    }
    guard type == .keyDown else { return false }
    if interceptedKeys[key] != nil { return true }
    let usage: Int
    switch key {
    case 48 where event.flags.contains(.maskCommand): usage = 0x2B // Tab
    case 49 where event.flags.contains(.maskCommand): usage = 0x2C // Space
    case 126 where event.flags.contains(.maskControl): usage = 0x52 // Up
    case 125 where event.flags.contains(.maskControl): usage = 0x51 // Down
    case 123 where event.flags.contains(.maskControl): usage = 0x50 // Left
    case 124 where event.flags.contains(.maskControl): usage = 0x4F // Right
    default: return false
    }
    interceptedKeys[key] = usage
    sink(["kind": "system_key", "usage": usage, "isDown": true])
    return true
  }

  @objc private func clearHostAttention() {
    guard hostAttention != 0 else { return }
    NSApp.cancelUserAttentionRequest(hostAttention)
    hostAttention = 0
  }

  private func postHostNotification(_ peer: String) {
    let id = UUID()
    hostNotification = id
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert]) { [weak self] granted, _ in
      guard granted else { return }
      DispatchQueue.main.async {
        guard self?.hostNotification == id else { return }
        let content = UNMutableNotificationContent()
        content.title = "收到远程控制连接"
        content.body = "\(peer) 已连接到此 Mac。"
        center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil),
          withCompletionHandler: nil)
      }
    }
  }

  @objc private func lostFocus() {
    releaseSystemKeys()
    if mouseMonitor != nil {
      _ = setPointerCapture(false)
      events.sink?(["kind": "pointer_capture_lost"])
    }
  }

  private func runSystemEvents(_ command: String) -> Bool {
    var error: NSDictionary?
    let script = NSAppleScript(source: "tell application \"System Events\" to \(command)")
    return script?.executeAndReturnError(&error) != nil && error == nil
  }

  private func setPreventSleep(_ enabled: Bool) {
    if enabled && sleepAssertion == 0 {
      IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Osmium remote session" as CFString, &sleepAssertion)
    } else if !enabled && sleepAssertion != 0 {
      IOPMAssertionRelease(sleepAssertion)
      sleepAssertion = 0
    }
  }

  private func updateGamepadTimer() {
    gamepadTimer?.invalidate()
    gamepadTimer = nil
    lastStates.removeAll()
    if events.sink != nil {
      let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.pollGamepads() }
      RunLoop.main.add(timer, forMode: .common)
      gamepadTimer = timer
    }
  }

  private func syncControllers() {
    let connected = Array(GCController.controllers().filter { $0.extendedGamepad != nil }.prefix(4))
    if pads != connected {
      for i in lastStates.keys { sendPadDisconnect(i) }
      lastStates.removeAll()
      pads = connected
    }
  }

  private func gamepadProfile(_ controller: GCController) -> String {
    "\(controller.productCategory):\(controller.vendorName ?? "")"
  }

  private func sendPadDisconnect(_ index: Int) {
    events.sink?(["kind": "gamepad", "controllerIndex": index, "connected": 0])
  }

  private func pollGamepads() {
    syncControllers()
    let count = NSApp.isActive || backgroundGamepad ? pads.count : 0
    for i in Array(lastStates.keys) where i >= count {
      lastStates.removeValue(forKey: i)
      sendPadDisconnect(i)
    }
    for index in 0..<count {
      guard let p = pads[index].extendedGamepad else { continue }
      let buttons: [(GCControllerButtonInput?, Int)] = [
        (p.dpad.up, 1), (p.dpad.down, 2), (p.dpad.left, 4), (p.dpad.right, 8),
        (p.buttonMenu, 0x10), (p.buttonOptions, 0x20), (p.leftThumbstickButton, 0x40),
        (p.rightThumbstickButton, 0x80), (p.leftShoulder, 0x100), (p.rightShoulder, 0x200),
        (p.buttonHome, 0x400), (p.buttonA, swapFaceButtons ? 0x2000 : 0x1000),
        (p.buttonB, swapFaceButtons ? 0x1000 : 0x2000), (p.buttonX, swapFaceButtons ? 0x8000 : 0x4000),
        (p.buttonY, swapFaceButtons ? 0x4000 : 0x8000),
      ]
      let mask = buttons.reduce(0) { $0 | ($1.0?.isPressed == true ? $1.1 : 0) }
      let state = ["controllerIndex": index, "connected": 1, "buttonsMask": mask,
                   "leftTrigger": Int(p.leftTrigger.value * 255), "rightTrigger": Int(p.rightTrigger.value * 255),
                   "leftThumbX": Int(p.leftThumbstick.xAxis.value * 32767),
                   "leftThumbY": Int(p.leftThumbstick.yAxis.value * 32767),
                   "rightThumbX": Int(p.rightThumbstick.xAxis.value * 32767),
                   "rightThumbY": Int(p.rightThumbstick.yAxis.value * 32767)]
      if lastStates[index] != state {
        lastStates[index] = state
        var payload: [String: Any] = state
        payload["kind"] = "gamepad"
        payload["profile"] = gamepadProfile(pads[index])
        events.sink?(payload)
      }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    gamepadTimer?.invalidate()
    chatAudio.cancelRecording()
    chatAudio.stopWavPlayback()
    _ = setSystemKeyCapture(false)
    video?.close()
    _ = setPointerCapture(false)
    setPreventSleep(false)
  }
}
