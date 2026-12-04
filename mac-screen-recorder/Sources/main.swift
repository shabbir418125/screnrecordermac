import Cocoa
import ScreenCaptureKit
import AVFoundation
import Carbon.HIToolbox

extension Notification.Name { static let toggleRecording = Notification.Name("toggleRecording") }

// MARK: - Recorder (screen + microphone -> MP4)
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "recorder.queue")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var micSession: AVCaptureSession?
    private var sessionStarted = false
    private var startTime = CMTime.invalid
    private var outputURL: URL?
    var onUnexpectedStop: (() -> Void)?

    static func folder() -> URL {
        let dir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenRecorder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func start(display: SCDisplay, useMic: Bool) async throws {
        var micOK = false
        if useMic { micOK = await AVCaptureDevice.requestAccess(for: .audio) }

        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == display.displayID
        }
        var scale = screen?.backingScaleFactor ?? 2
        let longest = CGFloat(max(display.width, display.height)) * scale
        if longest > 3840 { scale *= 3840 / longest }
        let width = Int(CGFloat(display.width) * scale) & ~1
        let height = Int(CGFloat(display.height) * scale) & ~1

        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = Recorder.folder().appendingPathComponent("recording-\(f.string(from: Date())).mp4")
        let w = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 4,
                                              AVVideoExpectedSourceFrameRateKey: 30]
        ])
        v.expectsMediaDataInRealTime = true
        w.add(v)

        var a: AVAssetWriterInput?
        if micOK {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128000
            ])
            ai.expectsMediaDataInRealTime = true
            w.add(ai); a = ai
        }

        queue.sync {
            self.writer = w; self.videoInput = v; self.audioInput = a
            self.sessionStarted = false; self.outputURL = url
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width; cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.showsCursor = true
        cfg.queueDepth = 6
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s

        if micOK {
            let session = AVCaptureSession()
            if let dev = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
                session.addInput(input)
            }
            let out = AVCaptureAudioDataOutput()
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) { session.addOutput(out) }
            micSession = session
            session.startRunning()
        }
    }

    func stop() async -> URL? {
        try? await stream?.stopCapture()
        stream = nil
        micSession?.stopRunning(); micSession = nil
        return await withCheckedContinuation { cont in
            queue.async {
                let w = self.writer
                let started = self.sessionStarted
                self.writer = nil
                guard let w = w, started else { w?.cancelWriting(); cont.resume(returning: nil); return }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                let url = self.outputURL
                w.finishWriting { cont.resume(returning: url) }
            }
        }
    }

    // Screen frames
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let w = writer, let v = videoInput else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if !sessionStarted {
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: pts)
            startTime = pts
            sessionStarted = true
        }
        if w.status == .writing, v.isReadyForMoreMediaData { v.append(sb) }
    }

    // Microphone samples
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sessionStarted, let w = writer, w.status == .writing,
              let a = audioInput, a.isReadyForMoreMediaData else { return }
        if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sb), startTime) < 0 { return }
        a.append(sb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onUnexpectedStop?() }
    }
}

// MARK: - Menu bar app
final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let recorder = Recorder()
    var displays: [SCDisplay] = []
    var selectedDisplayID: CGDirectDisplayID?
    var useMic = true
    var isRecording = false
    var busy = false
    var lastURL: URL?
    var timer: Timer?
    var startedAt = Date()
    var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateButton()
        registerHotKey()
        NotificationCenter.default.addObserver(self, selector: #selector(toggle), name: .toggleRecording, object: nil)
        recorder.onUnexpectedStop = { [weak self] in self?.toggleIfRecording() }
        Task { await refreshDisplays() }
    }

    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            NotificationCenter.default.post(name: .toggleRecording, object: nil)
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x53524543), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    func refreshDisplays() async {
        if let c = try? await SCShareableContent.current { displays = c.displays }
    }

    @objc func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            item.menu = buildMenu()
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            toggle()
        }
    }

    func toggleIfRecording() { if isRecording { toggle() } }

    @objc func toggle() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            if isRecording { await stopRecording() } else { await startRecording() }
            busy = false
        }
    }

    @MainActor func startRecording() async {
        await refreshDisplays()
        guard let d = displays.first(where: { $0.displayID == selectedDisplayID }) ?? displays.first else {
            alert("স্ক্রিন পাওয়া যায়নি",
                  "System Settings > Privacy & Security > Screen Recording-এ ScreenRecorder চালু করুন, তারপর অ্যাপটি বন্ধ করে আবার খুলুন।")
            return
        }
        do {
            try await recorder.start(display: d, useMic: useMic)
            isRecording = true
            startedAt = Date()
            updateButton()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateButton() }
        } catch {
            alert("রেকর্ডিং শুরু হয়নি", error.localizedDescription)
        }
    }

    @MainActor func stopRecording() async {
        timer?.invalidate(); timer = nil
        let url = await recorder.stop()
        isRecording = false
        updateButton()
        if let url = url {
            lastURL = url
            NSSound(named: "Glass")?.play()
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func updateButton() {
        guard let b = item.button else { return }
        let name = isRecording ? "stop.circle.fill" : "record.circle"
        b.image = NSImage(systemSymbolName: name, accessibilityDescription: "Screen Recorder")
        b.contentTintColor = isRecording ? .systemRed : nil
        if isRecording {
            let s = Int(Date().timeIntervalSince(startedAt))
            b.title = String(format: " %02d:%02d", s / 60, s % 60)
        } else {
            b.title = ""
        }
    }

    func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(mi(isRecording ? "রেকর্ডিং বন্ধ করুন   ⌥⌘R" : "রেকর্ডিং শুরু করুন   ⌥⌘R", #selector(toggle)))
        m.addItem(.separator())

        let screens = NSMenuItem(title: "কোন স্ক্রিন রেকর্ড হবে", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (i, d) in displays.enumerated() {
            let t = "স্ক্রিন \(i + 1) (\(d.width)×\(d.height))"
            let e = mi(t, #selector(pickDisplay(_:)))
            e.tag = Int(d.displayID)
            e.state = (selectedDisplayID ?? displays.first?.displayID) == d.displayID ? .on : .off
            sub.addItem(e)
        }
        screens.submenu = sub
        m.addItem(screens)

        let mic = mi("মাইকের ভয়েস রেকর্ড করুন", #selector(toggleMic))
        mic.state = useMic ? .on : .off
        m.addItem(mic)
        m.addItem(.separator())

        m.addItem(mi("রেকর্ডিং ফোল্ডার খুলুন", #selector(openFolder)))
        let last = mi("শেষ রেকর্ডিং Finder-এ দেখান", #selector(revealLast))
        last.isEnabled = lastURL != nil
        m.addItem(last)
        m.addItem(.separator())
        m.addItem(mi("YouTube-এ আপলোড করুন", #selector(openYouTube)))
        m.addItem(mi("Facebook-এ আপলোড করুন", #selector(openFacebook)))
        m.addItem(.separator())
        m.addItem(mi("বন্ধ করুন (Quit)", #selector(quit)))
        return m
    }

    func mi(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; return i
    }

    @objc func pickDisplay(_ s: NSMenuItem) { selectedDisplayID = CGDirectDisplayID(s.tag) }
    @objc func toggleMic() { useMic.toggle() }
    @objc func openFolder() { NSWorkspace.shared.open(Recorder.folder()) }
    @objc func revealLast() { if let u = lastURL { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
    @objc func openYouTube() { upload("https://www.youtube.com/upload") }
    @objc func openFacebook() { upload("https://business.facebook.com/latest/composer") }
    @objc func quit() { NSApp.terminate(nil) }

    // Opens the upload page and shows the newest file so it can be dragged in.
    func upload(_ page: String) {
        NSWorkspace.shared.open(URL(string: page)!)
        if let u = lastURL { NSWorkspace.shared.activateFileViewerSelecting([u]) } else { openFolder() }
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
