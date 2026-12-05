import Cocoa
import ScreenCaptureKit
import AVFoundation
import Carbon.HIToolbox

extension Notification.Name {
    static let toggleRecording = Notification.Name("toggleRecording")
    static let togglePause = Notification.Name("togglePause")
}

// MARK: - Recorder (screen + microphone -> MP4, with pause and area support)
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "recorder.queue")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var micSession: AVCaptureSession?
    private var sessionStarted = false
    private var minPTS = CMTime.invalid
    private var outputURL: URL?

    // Pause handling (all accessed on `queue`)
    private var isPaused = false
    private var pauseClock = CMTime.zero
    private var offset = CMTime.zero

    var onUnexpectedStop: (() -> Void)?

    static func folder() -> URL {
        let fm = FileManager.default
        var dir = fm.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenRecorder", isDirectory: true)
        if let p = UserDefaults.standard.string(forKey: "saveFolder"), !p.isEmpty {
            dir = URL(fileURLWithPath: p, isDirectory: true)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func start(display: SCDisplay, region: CGRect?, useMic: Bool) async throws {
        var micOK = false
        if useMic { micOK = await AVCaptureDevice.requestAccess(for: .audio) }

        let full = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
        var src = full
        if let r = region {
            let i = r.intersection(full)
            if i.width >= 16 && i.height >= 16 { src = i }
        }
        let cropped = src != full

        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == display.displayID
        }
        var scale = screen?.backingScaleFactor ?? 2
        let longest = max(src.width, src.height) * scale
        if longest > 3840 { scale *= 3840 / longest }
        let width = max(2, Int(src.width * scale) & ~1)
        let height = max(2, Int(src.height * scale) & ~1)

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
            self.isPaused = false; self.offset = .zero; self.minPTS = .invalid
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        if cropped { cfg.sourceRect = src }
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

    func pause() {
        queue.sync {
            guard !isPaused else { return }
            isPaused = true
            pauseClock = CMClockGetTime(CMClockGetHostTimeClock())
        }
    }

    func resume() {
        queue.sync {
            guard isPaused else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            offset = CMTimeAdd(offset, CMTimeSubtract(now, pauseClock))
            minPTS = now          // drop anything captured during the pause
            isPaused = false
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
                self.isPaused = false
                guard let w = w, started else { w?.cancelWriting(); cont.resume(returning: nil); return }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                let url = self.outputURL
                w.finishWriting { cont.resume(returning: url) }
            }
        }
    }

    // Shift a sample's timestamps back by the total paused time.
    private func retimed(_ sb: CMSampleBuffer) -> CMSampleBuffer? {
        if CMTimeCompare(offset, .zero) == 0 { return sb }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var info = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &info, entriesNeededOut: &count)
        for i in 0..<count {
            info[i].presentationTimeStamp = CMTimeSubtract(info[i].presentationTimeStamp, offset)
            if info[i].decodeTimeStamp.isValid {
                info[i].decodeTimeStamp = CMTimeSubtract(info[i].decodeTimeStamp, offset)
            }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sb,
                                              sampleTimingEntryCount: count, sampleTimingArray: &info,
                                              sampleBufferOut: &out)
        return out
    }

    // Screen frames
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let w = writer, let v = videoInput, !isPaused else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if !sessionStarted {
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: pts)
            minPTS = pts
            sessionStarted = true
        }
        if CMTimeCompare(pts, minPTS) < 0 { return }
        guard w.status == .writing, v.isReadyForMoreMediaData, let out = retimed(sb) else { return }
        v.append(out)
    }

    // Microphone samples
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sessionStarted, !isPaused, let w = writer, w.status == .writing,
              let a = audioInput, a.isReadyForMoreMediaData else { return }
        if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sb), minPTS) < 0 { return }
        guard let out = retimed(sb) else { return }
        a.append(out)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onUnexpectedStop?() }
    }
}

// MARK: - Area selection overlay
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class SelectionView: NSView {
    var onDone: ((CGRect?) -> Void)?
    private var startPt: NSPoint?
    private var currentPt: NSPoint?

    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var selection: CGRect? {
        guard let s = startPt, let c = currentPt else { return nil }
        return CGRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(s.x - c.x), height: abs(s.y - c.y))
    }

    override func mouseDown(with e: NSEvent) {
        startPt = convert(e.locationInWindow, from: nil); currentPt = startPt; needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        currentPt = convert(e.locationInWindow, from: nil); needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        currentPt = convert(e.locationInWindow, from: nil)
        if let r = selection, r.width > 30, r.height > 30 {
            onDone?(r)
        } else {
            startPt = nil; currentPt = nil; needsDisplay = true
        }
    }
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { onDone?(nil) } else { super.keyDown(with: e) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: NSColor.white
        ]
        if let r = selection {
            NSColor.clear.setFill()
            r.fill(using: .copy)
            NSColor.systemRed.setStroke()
            let p = NSBezierPath(rect: r); p.lineWidth = 2; p.stroke()
            let label = "\(Int(r.width)) × \(Int(r.height))"
            (label as NSString).draw(at: NSPoint(x: r.minX + 6, y: max(r.minY - 24, 4)), withAttributes: attrs)
        } else {
            let msg = "Drag to select the area to record.  Esc to cancel." as NSString
            let size = msg.size(withAttributes: attrs)
            msg.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: bounds.height / 2), withAttributes: attrs)
        }
    }
}

// MARK: - Menu bar app
final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let recorder = Recorder()
    var displays: [SCDisplay] = []
    var selectedDisplayID: CGDirectDisplayID?
    var cropRect: CGRect?
    var cropDisplayID: CGDirectDisplayID?
    var overlay: NSWindow?
    var useMic = true
    var isRecording = false
    var isPaused = false
    var busy = false
    var lastURL: URL?
    var timer: Timer?
    var elapsedBase: TimeInterval = 0
    var segmentStart: Date?
    var hotKey1: EventHotKeyRef?
    var hotKey2: EventHotKeyRef?

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateButton()
        registerHotKeys()
        NotificationCenter.default.addObserver(self, selector: #selector(toggle), name: .toggleRecording, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(togglePause), name: .togglePause, object: nil)
        recorder.onUnexpectedStop = { [weak self] in self?.toggleIfRecording() }
        Task { await refreshDisplays() }
    }

    func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let name: Notification.Name = hk.id == 2 ? .togglePause : .toggleRecording
            NotificationCenter.default.post(name: name, object: nil)
            return noErr
        }, 1, &spec, nil, nil)
        let id1 = EventHotKeyID(signature: OSType(0x53524543), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey), id1, GetApplicationEventTarget(), 0, &hotKey1)
        let id2 = EventHotKeyID(signature: OSType(0x53524543), id: 2)
        RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey), id2, GetApplicationEventTarget(), 0, &hotKey2)
    }

    func refreshDisplays() async {
        if let c = try? await SCShareableContent.current { displays = c.displays }
    }

    func currentDisplay() -> SCDisplay? {
        displays.first(where: { $0.displayID == selectedDisplayID }) ?? displays.first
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

    @objc func togglePause() {
        guard isRecording else { return }
        if isPaused {
            recorder.resume()
            segmentStart = Date()
            isPaused = false
        } else {
            recorder.pause()
            elapsedBase += Date().timeIntervalSince(segmentStart ?? Date())
            segmentStart = nil
            isPaused = true
        }
        updateButton()
    }

    @MainActor func startRecording() async {
        await refreshDisplays()
        guard let d = currentDisplay() else {
            alert("No screen found",
                  "Turn on ScreenRecorder in System Settings > Privacy & Security > Screen Recording, then quit and reopen the app.")
            return
        }
        let region = (cropDisplayID == d.displayID) ? cropRect : nil
        do {
            try await recorder.start(display: d, region: region, useMic: useMic)
            isRecording = true
            isPaused = false
            elapsedBase = 0
            segmentStart = Date()
            updateButton()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateButton() }
        } catch {
            alert("Recording could not start", error.localizedDescription)
        }
    }

    @MainActor func stopRecording() async {
        timer?.invalidate(); timer = nil
        let url = await recorder.stop()
        isRecording = false
        isPaused = false
        segmentStart = nil
        updateButton()
        if let url = url {
            lastURL = url
            NSSound(named: "Glass")?.play()
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func updateButton() {
        guard let b = item.button else { return }
        let name = isRecording ? (isPaused ? "pause.circle.fill" : "stop.circle.fill") : "record.circle"
        b.image = NSImage(systemSymbolName: name, accessibilityDescription: "Screen Recorder")
        b.contentTintColor = isRecording ? (isPaused ? .systemOrange : .systemRed) : nil
        if isRecording {
            let total = elapsedBase + (segmentStart.map { Date().timeIntervalSince($0) } ?? 0)
            let s = Int(total)
            b.title = String(format: " %02d:%02d", s / 60, s % 60)
        } else {
            b.title = ""
        }
    }

    // MARK: Area selection
    @objc func selectArea() {
        guard !isRecording else { return }
        Task { @MainActor in
            await refreshDisplays()
            guard let d = currentDisplay(),
                  let screen = NSScreen.screens.first(where: {
                      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == d.displayID
                  }) else {
                alert("No screen found", "Allow Screen Recording for this app in System Settings, then reopen it.")
                return
            }
            presentOverlay(on: screen) { [weak self] rect in
                guard let self = self, let r = rect else { return }
                self.cropRect = r
                self.cropDisplayID = d.displayID
            }
        }
    }

    func presentOverlay(on screen: NSScreen, completion: @escaping (CGRect?) -> Void) {
        let w = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.onDone = { [weak self, weak w] r in
            w?.orderOut(nil)
            self?.overlay = nil
            guard let r = r else { completion(nil); return }
            let h = screen.frame.height
            completion(CGRect(x: r.minX.rounded(), y: (h - r.maxY).rounded(),
                              width: r.width.rounded(), height: r.height.rounded()))
        }
        w.contentView = v
        overlay = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(v)
    }

    @objc func fullScreenArea() { cropRect = nil; cropDisplayID = nil }

    // MARK: Menu
    func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false

        m.addItem(mi(isRecording ? "Stop Recording   ⌥⌘R" : "Start Recording   ⌥⌘R", #selector(toggle)))
        let pauseItem = mi(isPaused ? "Resume Recording   ⌥⌘P" : "Pause Recording   ⌥⌘P", #selector(togglePause))
        pauseItem.isEnabled = isRecording
        m.addItem(pauseItem)
        m.addItem(.separator())

        // Screen
        let screens = NSMenuItem(title: "Screen", action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        for (i, d) in displays.enumerated() {
            let e = mi("Display \(i + 1) (\(d.width)×\(d.height))", #selector(pickDisplay(_:)))
            e.tag = Int(d.displayID)
            e.state = (selectedDisplayID ?? displays.first?.displayID) == d.displayID ? .on : .off
            e.isEnabled = !isRecording
            sub.addItem(e)
        }
        screens.submenu = sub
        m.addItem(screens)

        // Area
        let area = NSMenuItem(title: "Recording Area", action: nil, keyEquivalent: "")
        let asub = NSMenu(); asub.autoenablesItems = false
        let hasCrop = cropRect != nil && (cropDisplayID == (currentDisplay()?.displayID))
        let full = mi("Full Screen", #selector(fullScreenArea))
        full.state = hasCrop ? .off : .on
        full.isEnabled = !isRecording
        asub.addItem(full)
        var title = "Select Area…"
        if hasCrop, let r = cropRect { title = "Select Area…  (current: \(Int(r.width))×\(Int(r.height)))" }
        let sel = mi(title, #selector(selectArea))
        sel.state = hasCrop ? .on : .off
        sel.isEnabled = !isRecording
        asub.addItem(sel)
        area.submenu = asub
        m.addItem(area)

        let mic = mi("Record Microphone", #selector(toggleMic))
        mic.state = useMic ? .on : .off
        mic.isEnabled = !isRecording
        m.addItem(mic)
        m.addItem(.separator())

        m.addItem(mi("Open Recordings Folder", #selector(openFolder)))
        let last = mi("Show Last Recording in Finder", #selector(revealLast))
        last.isEnabled = lastURL != nil
        m.addItem(last)
        m.addItem(.separator())

        m.addItem(mi("Upload to YouTube", #selector(openYouTube)))
        m.addItem(mi("Upload to Facebook", #selector(openFacebook)))
        m.addItem(.separator())

        // Settings
        let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let ssub = NSMenu(); ssub.autoenablesItems = false
        let pathItem = NSMenuItem(title: "Save to: " + (Recorder.folder().path as NSString).abbreviatingWithTildeInPath,
                                  action: nil, keyEquivalent: "")
        pathItem.isEnabled = false
        ssub.addItem(pathItem)
        ssub.addItem(.separator())
        ssub.addItem(mi("Change Save Folder…", #selector(chooseFolder)))
        ssub.addItem(mi("Reset to Default Folder", #selector(resetFolder)))
        settings.submenu = ssub
        m.addItem(settings)

        m.addItem(.separator())
        m.addItem(mi("Quit", #selector(quit)))
        return m
    }

    func mi(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; return i
    }

    @objc func pickDisplay(_ s: NSMenuItem) {
        let id = CGDirectDisplayID(s.tag)
        if cropDisplayID != id { cropRect = nil; cropDisplayID = nil }
        selectedDisplayID = id
    }
    @objc func toggleMic() { useMic.toggle() }
    @objc func openFolder() { NSWorkspace.shared.open(Recorder.folder()) }
    @objc func revealLast() { if let u = lastURL { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
    @objc func openYouTube() { upload("https://www.youtube.com/upload") }
    @objc func openFacebook() { upload("https://business.facebook.com/latest/composer") }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func chooseFolder() {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = "Choose"
        p.message = "Choose the folder where recordings will be saved"
        p.directoryURL = Recorder.folder()
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.path, forKey: "saveFolder")
        }
    }

    @objc func resetFolder() { UserDefaults.standard.removeObject(forKey: "saveFolder") }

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
