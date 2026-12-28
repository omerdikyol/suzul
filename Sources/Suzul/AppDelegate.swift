import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// The window, the menus and the glue between the capture card and the engine.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private let options: Options
    private var window: NSWindow!
    private var engine: Engine!
    private var card: CardSource?
    private var activeDevice: AVCaptureDevice?
    private var starting = false

    private var hud: HUD!
    private let drawerModel = DrawerModel()
    private var sidebar: NSView!
    private var sidebarWidth: NSLayoutConstraint!
    private var gameView: NSView!
    private let maximize = NSButton()
    private let sidebarButton = NSButton()
    private var maximizeHide: DispatchWorkItem?
    /// Game only: sidebar hidden and the window full screen (the maximize button, F). Esc returns.
    private var gameMode = false
    private var drawerTimer: Timer?
    static let sidebarW: CGFloat = 320
    private var lastStats: Engine.Stats?
    private let message = NSTextField(wrappingLabelWithString: "")
    private var measuring = false
    private var selfTestSeconds = 0
    private var silentSeconds = 0, blackSeconds = 0, warning: String?
    private var stressTimer: Timer?

    private var logHandle: FileHandle?
    private var statsTimer: Timer?, layoutTimer: Timer?
    private let sourceMenu = NSMenu(title: "Source")
    private let defaults = UserDefaults.standard
    private var outputVolume = OutputVolume(defaults: .standard, device: OutputVolume.defaultDevice())

    private enum Key {
        static let gen = "frameGeneration", genQuality = "genQuality", upscale = "upscaler", sharpen = "sharpen", sharpenLevel = "sharpenLevel", contrast = "contrastLevel", colour = "colourLevel", hdr = "hdrLevel", colorRange = "colorRange", colorSpace = "colorSpace", gammaMode = "gammaMode", cadence = "cadenceMode", fps120 = "fps120", volume = "volume", hud = "hudProtection", muted = "muted", turbo = "turbo", even = "evenPacing", display = "showDisplay", detail = "detailedStats", device = "deviceID", hudLow = "hudShowLow", hudCorner = "hudCorner", setupDone = "setupDone", onboarding = "showOnboarding", autoUpdate = "checkForUpdates", lastUpdateCheck = "lastUpdateCheck", knownUpdate = "knownUpdate"
        static let all = [gen, genQuality, upscale, sharpen, sharpenLevel, contrast, colour, hdr, colorRange, colorSpace, gammaMode, cadence, fps120, volume, hud, muted, turbo, even, display, detail, device, hudLow, hudCorner, setupDone]
    }
    private static let noCard = "No capture card found.\n\nPlug in a USB HDMI capture card. It will start by itself."

    init(options: Options) { self.options = options }

    // MARK: Launch

    func applicationDidFinishLaunching(_ n: Notification) {
        openLog()
        engine = Engine()
        buildWindow()
        buildMenus()

        // The app used to be called MacFrameGen (bundle ID local.macframegen): bring its settings over once.
        if !defaults.bool(forKey: "importedOldSettings"), let old = UserDefaults(suiteName: "local.macframegen") {
            for k in Key.all where defaults.object(forKey: k) == nil { if let v = old.object(forKey: k) { defaults.set(v, forKey: k) } }
            defaults.set(true, forKey: "importedOldSettings")
        }
        defaults.register(defaults: [Key.gen: true, Key.genQuality: 0, Key.upscale: true, Key.sharpen: true, Key.sharpenLevel: 2, Key.contrast: 0, Key.colour: 0, Key.hdr: 0, Key.colorRange: 0, Key.colorSpace: 0, Key.gammaMode: 0, Key.cadence: 0, Key.fps120: false, Key.volume: 1.0, Key.hud: true, Key.muted: false, Key.turbo: true, Key.even: true, Key.display: true, Key.detail: false, Key.hudLow: true, Key.hudCorner: 0, Key.autoUpdate: true])
        engine.genOn = defaults.bool(forKey: Key.gen) && !options.has("--no-gen")
        engine.upscaleOn = defaults.bool(forKey: Key.upscale) && !options.has("--no-upscale")
        engine.turbo = defaults.bool(forKey: Key.turbo) && !options.has("--no-turbo")
        // Sharpening used to be on/off: keep "off" from older versions.
        if defaults.object(forKey: Key.sharpenLevel) == nil, !defaults.bool(forKey: Key.sharpen) { defaults.set(0, forKey: Key.sharpenLevel) }
        applyPicture()
        engine.cadenceMode = RepeatDetector.CadenceMode(rawValue: level(Key.cadence, 2)) ?? .auto
        engine.stillGuardOn = defaults.bool(forKey: Key.hud)
        engine.generator.qualityMode = FrameGenerator.QualityMode(rawValue: level(Key.genQuality, 2)) ?? .fast
        engine.generator.framesBetween = defaults.bool(forKey: Key.fps120) || options.has("--120fps") ? 3 : 1
        engine.generator.allowTiles = !options.has("--no-tiles")
        engine.evenPacing = defaults.bool(forKey: Key.even) && options.value("--pacing") != "immediate"
        hud.visible = defaults.bool(forKey: Key.display); hud.detailed = defaults.bool(forKey: Key.detail)
        hud.showLow = defaults.bool(forKey: Key.hudLow); hud.corner = min(max(defaults.integer(forKey: Key.hudCorner), 0), 3)
        drawerModel.change = { [weak self] c in self?.drawerChange(c) }
        if let p = options.value("--frames") {
            FileManager.default.createFile(atPath: p, contents: nil)
            engine.frameLog = FileHandle(forWritingAtPath: p)
        }

        // Plain letter keys while the window is in front (the menus show the same letters).
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let key = e.charactersIgnoringModifiers?.lowercased() ?? "", mods = e.modifierFlags
            let used = MainActor.assumeIsolated { self?.handleKey(key, mods) ?? false }
            return used ? nil : e
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        statsTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(statsTick), userInfo: nil, repeats: true)

        if options.has("--selftest") { runSelfTest(); return }

        layoutTimer = Timer.scheduledTimer(timeInterval: 0.5, target: self, selector: #selector(updateOutputSize), userInfo: nil, repeats: true)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(deviceConnected(_:)), name: AVCaptureDevice.wasConnectedNotification, object: nil)
        nc.addObserver(self, selector: #selector(deviceDisconnected(_:)), name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        // A capture session does not always come back by itself after the Mac sleeps or the card hiccups.
        nc.addObserver(self, selector: #selector(restartDevice), name: AVCaptureSession.runtimeErrorNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(restartDevice), name: NSWorkspace.didWakeNotification, object: nil)
        outputVolume.adopt()
        OutputVolume.watch { [weak self] in MainActor.assumeIsolated { self?.outputChanged() } }
        startPreferredDevice()
        restoreKnownUpdate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.checkForUpdate(manual: false) }
    }

    func applicationWillTerminate(_ n: Notification) { engine?.stop(); engine?.display?.stop(); card?.audioOut?.stop() }     // audioOut: closes the --record-audio files
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    private func openLog() {
        // One stats line per second. The file starts fresh on every launch.
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Suzul")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = options.value("--log") ?? dir.appendingPathComponent("suzul.log").path
        FileManager.default.createFile(atPath: p, contents: nil)
        logHandle = FileHandle(forWritingAtPath: p)
    }

    private func log(_ s: String) {
        print(s)
        if let h = logHandle, let d = (s + "\n").data(using: .utf8) { h.write(d) }
    }

    private func buildWindow() {
        // Open at a whole multiple of the picture's 1920x1080 real pixels where the screen has room. On a 1x monitor
        // (a 2560x1440 one, measured) the old fixed 1280x720 window showed the 1080p picture shrunk to 720p, as soft
        // as remote play. On a Retina MacBook 1920x1080 pixels is a small window, so it keeps 1280x720 points there
        // (2560x1440 pixels, which the upscaler fills).
        let scr = NSScreen.main, sc = scr?.backingScaleFactor ?? 2, room = scr?.visibleFrame.size ?? .zero
        let k = floor(min(room.width / (1920 / sc), (room.height - 40) / (1080 / sc)))
        var size = k >= 1 && 1920 / sc * k >= 1280 ? NSSize(width: 1920 / sc * k, height: 1080 / sc * k) : NSSize(width: 1280, height: 720)
        if size.width + Self.sidebarW > room.width { size = NSSize(width: room.width - Self.sidebarW - 40, height: (room.width - Self.sidebarW - 40) * 9 / 16) }
        let game = size
        size.width += Self.sidebarW
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = AppInfo.name
        w.collectionBehavior = [.fullScreenPrimary]
        w.backgroundColor = .black
        w.contentMinSize = NSSize(width: 640 + Self.sidebarW, height: 400)
        w.isReleasedWhenClosed = false
        w.center()
        // The window: the game on the left, the settings sidebar on the right.
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true; root.layer?.backgroundColor = NSColor.black.cgColor
        let v = GameView(frame: NSRect(origin: .zero, size: game))
        v.onMouse = { [weak self] in self?.mouseMovedOverGame() }
        v.wantsLayer = true; v.layer?.backgroundColor = NSColor.black.cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(v)
        gameView = v
        // Direct 16-bit float CAMetalLayer with vsync-paced CADisplayLink (replaces AVSampleBufferDisplayLayer).
        engine.display?.attach(to: v)

        message.font = .systemFont(ofSize: 18, weight: .medium)
        message.textColor = .white; message.alignment = .center
        message.frame = NSRect(x: 40, y: v.bounds.midY - 60, width: v.bounds.width - 80, height: 120)
        message.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        message.isHidden = true
        v.addSubview(message)
        w.contentView = root
        window = w
        hud = HUD(in: v)

        let d = NSHostingView(rootView: ControlDrawer(m: drawerModel))
        d.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(d)
        sidebarWidth = d.widthAnchor.constraint(equalToConstant: Self.sidebarW)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.topAnchor.constraint(equalTo: root.topAnchor),
            v.bottomAnchor.constraint(equalTo: root.bottomAnchor), v.trailingAnchor.constraint(equalTo: d.leadingAnchor),
            d.trailingAnchor.constraint(equalTo: root.trailingAnchor), d.topAnchor.constraint(equalTo: root.topAnchor),
            d.bottomAnchor.constraint(equalTo: root.bottomAnchor), sidebarWidth,
        ])
        sidebar = d

        // Maximize: game only, full screen. Sits in the game's top-right corner.
        // Two quiet buttons in the game's top-right corner, shown only while the mouse moves: hide or show the
        // sidebar, and game only (full screen).
        for (b, action) in [(sidebarButton, #selector(toggleDrawer)), (maximize, #selector(toggleGameMode))] {
            b.bezelStyle = .regularSquare; b.isBordered = false
            b.contentTintColor = NSColor(white: 1, alpha: 0.85)
            b.wantsLayer = true; b.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.55).cgColor; b.layer?.cornerRadius = 8
            b.layer?.borderWidth = 1; b.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
            b.alphaValue = 0
            b.target = self; b.action = action
            b.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(b)
            NSLayoutConstraint.activate([b.topAnchor.constraint(equalTo: v.topAnchor, constant: 12),
                                         b.widthAnchor.constraint(equalToConstant: 34), b.heightAnchor.constraint(equalToConstant: 30)])
        }
        NSLayoutConstraint.activate([maximize.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -12),
                                     sidebarButton.trailingAnchor.constraint(equalTo: maximize.leadingAnchor, constant: -8)])
        setMaximizeLook()
        NotificationCenter.default.addObserver(self, selector: #selector(leftFullScreen), name: NSWindow.didExitFullScreenNotification, object: w)
        startDrawerTimer()
    }

    private func showMessage(_ s: String?) {
        message.stringValue = s ?? ""
        message.isHidden = s == nil
    }

    private func fail(_ msg: String) {
        log("FATAL: " + msg)
        let al = NSAlert(); al.messageText = AppInfo.name; al.informativeText = msg
        al.runModal()
        NSApp.terminate(nil)
    }

    // MARK: Capture device

    private var guideShown = false     // the welcome guide opens by itself at most once per launch
    private func startPreferredDevice() {
        // The welcome guide: at first launch (then nothing starts until a card is chosen), and at every launch
        // after that until it is turned off (then the game starts behind it).
        let firstRun = options.value("--device") == nil && !defaults.bool(forKey: Key.setupDone) && defaults.string(forKey: Key.device) == nil
        if !guideShown, firstRun || (defaults.object(forKey: Key.onboarding) as? Bool ?? true) && options.value("--device") == nil {
            guideShown = true; refreshDevices(); setSidebar(visible: true); drawerModel.needsSetup = true
        }
        if firstRun { showMessage("Choose your capture device to start."); return }
        let all = CardSource.devices(includeBuiltIn: options.has("--include-built-in"))
        var pick: AVCaptureDevice?
        if let want = options.value("--device")?.lowercased() { pick = all.first { $0.localizedName.lowercased().contains(want) } }
        else if let saved = defaults.string(forKey: Key.device) { pick = all.first { $0.uniqueID == saved } }
        if let d = pick ?? all.first { start(d) } else { showMessage(AppDelegate.noCard) }
    }

    private func start(_ device: AVCaptureDevice) {
        guard !starting else { return }
        starting = true
        showMessage("Starting \(device.localizedName)...")
        Task {
            defer { starting = false }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                fail("Camera permission is needed to read the capture card.\n\nOpen System Settings > Privacy & Security > Camera, switch on Suzul, then start it again.")
                return
            }
            _ = await AVCaptureDevice.requestAccess(for: .audio)     // for the card's sound; video still works if refused
            let c = CardSource()
            c.audioBufferFrames = options.value("--audio-buffer").flatMap { Int($0) }
            c.recordAudioTo = options.value("--record-audio").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            do { try engine.start(card: c, device: device) } catch {
                activeDevice = nil; card = nil
                showMessage("Could not start \(device.localizedName):\n\(error.localizedDescription)")
                log("could not start \(device.localizedName): \(error.localizedDescription)")
                return
            }
            card = c; activeDevice = device
            applyVolume()
            log("capture device: " + c.summary)
            log("modes offered: " + CardSource.formats(of: device).map { $0.description }.joined(separator: " | "))
            let modeTag = engine.generator.usingFRC ? " (quality, untiled)" : (engine.generator.tiled ? " in 4 tiles" : "")
            log("processing at \(engine.width)x\(engine.height)\(modeTag), \(engine.generator.framesBetween + 1)x frame rate")
            if c.summary.contains("COMPRESSED") { log("warning: this device only offers compressed video at its best mode; expect extra delay") }
            let link = UsbLink.of(uniqueID: device.uniqueID)
            if let link { log("connection: " + link.summary) }
            showMessage(nil)
            hud.live = true
            if let link, link.isSlow, device.modelID.contains("UVC") {
                log("warning: connected at USB 2 speed")
                hud.say("Card on USB 2: 720p only. See Source in the sidebar.", seconds: 8)
            }
            updateOutputSize()
        }
    }

    @objc private func selectDevice(_ item: NSMenuItem) {
        guard let d = item.representedObject as? AVCaptureDevice, d != activeDevice else { return }
        defaults.set(d.uniqueID, forKey: Key.device)
        start(d)
    }
    @objc private func restartDevice() {
        guard let d = activeDevice else { return }
        log("restarting \(d.localizedName)")
        start(d)
    }
    @objc private func deviceConnected(_ n: Notification) {
        if activeDevice == nil { startPreferredDevice(); return }
        // A replugged card's sound often appears a moment after its picture, after capture has already started
        // without it: restart once the sound arrives.
        if let a = n.object as? AVCaptureDevice, let d = activeDevice, card?.audioOut == nil, CardSource.isSound(a, of: d) {
            log("sound device appeared: \(a.localizedName)")
            restartDevice()
        }
    }
    @objc private func deviceDisconnected(_ n: Notification) {
        guard let d = n.object as? AVCaptureDevice, d == activeDevice else { return }
        engine.stop(); activeDevice = nil; card = nil; hud.live = false
        log("capture device disconnected")
        showMessage(AppDelegate.noCard)
    }

    // MARK: Timers

    @objc private func statsTick() {
        refreshDevices()
        guard activeDevice != nil || options.has("--selftest") else { return }
        let s = engine.takeStats()
        hud.update(s); lastStats = s
        log(s.line + (card?.audioOut?.takeStats() ?? ""))
        checkSignal(s)
        if options.has("--selftest") { selfTestSeconds += 1; if selfTestSeconds >= Int(options.value("--selftest-seconds") ?? "") ?? 6 { NSApp.terminate(nil) } }
    }

    /// Says so on screen when the card is connected but nothing useful is coming from it.
    private func checkSignal(_ s: Engine.Stats) {
        guard let d = activeDevice, !starting else { silentSeconds = 0; blackSeconds = 0; return }
        silentSeconds = s.arrived == 0 ? silentSeconds + 1 : 0
        blackSeconds = (s.arrived > 0 && s.brightness < 20) ? blackSeconds + 1 : 0
        var w: String?
        if silentSeconds >= 3 {
            w = "No picture from \(d.localizedName).\n\nCheck the HDMI cable and that the console is switched on."
        } else if blackSeconds >= 12 {
            // Long enough that an ordinary loading screen does not trigger it.
            w = "The picture is black.\n\nIf it stays black, the console may be sending copy-protected video. On a PlayStation, turn HDCP off in Settings > System > HDMI."
        }
        if w != warning {
            warning = w
            showMessage(w)
            if let w { log("warning: " + w.replacingOccurrences(of: "\n", with: " ")) }
        }
    }

    /// Aims the upscaler at the largest box of the picture's shape that fits the window, in real pixels.
    @objc private func updateOutputSize() {
        guard let v = gameView else { return }
        engine.display?.updateDrawableSize(for: v)
        applyPicture()
        guard engine.height > 0 else { return }
        let sc = window.screen?.backingScaleFactor ?? 2
        let aspect = CGFloat(engine.width) / CGFloat(engine.height)
        let w = min(v.bounds.width, v.bounds.height * aspect)
        engine.setOutputPixels(Int(w * sc), Int(w / aspect * sc))
    }

    private func runSelfTest() {
        let fps = Double(options.value("--selftest-fps") ?? "") ?? 30
        let size = (options.value("--selftest-size") ?? "1920x1080").split(separator: "x").compactMap { Int($0) }
        let (w, h) = size.count == 2 ? (size[0], size[1]) : (1920, 1080)
        do { try engine.startSelfTest(file: options.value("--selftest-file"), frameCount: Int(options.value("--selftest-frames") ?? "") ?? 24, fps: fps, width: w, height: h) } catch { fail("self-test: \(error.localizedDescription)"); return }
        engine.setOutputPixels(3024, 1702)      // a 14-inch MacBook Pro's full-screen 16:9 box
        hud.live = true
        log("self-test: \(Int(fps)) fps in a 60 Hz stream at \(engine.width)x\(engine.height), upscaling to 3024x1702")
        if options.has("--selftest-stress") {
            // Tears the pipeline down and rebuilds it while frames are flowing, as switching capture devices does.
            stressTimer = Timer.scheduledTimer(timeInterval: 0.5, target: self, selector: #selector(stressTick), userInfo: nil, repeats: true)
        }
    }

    @objc private func stressTick() {
        let fps = Double(options.value("--selftest-fps") ?? "") ?? 30
        do { try engine.startSelfTest(fps: fps, width: engine.width, height: engine.height) } catch { log("stress: restart failed: \(error.localizedDescription)") }
    }

    // MARK: Controls

    private func handleKey(_ key: String, _ mods: NSEvent.ModifierFlags) -> Bool {
        guard mods.intersection([.command, .control, .option]).isEmpty else { return false }
        if key == "\u{1b}", gameMode { toggleGameMode(); return true }
        switch key {
        case "\t": toggleDrawer()
        case "g": toggleGen()
        case "u": toggleUpscale()
        case "k": toggleSharpen()
        case "d": nextHDR()
        case "h": toggle120()
        case "p": toggleHud()
        case "a": toggleSound()
        case "-": volumeDown()
        case "=", "+": volumeUp()
        case "s": toggleDisplay()
        case "m": markCrackle()
        case "f": toggleGameMode()
        default: return false
        }
        return true
    }

    // MARK: Controls drawer

    /// Tab: hide or show the settings sidebar (the window keeps its size; the game takes the room).
    @objc private func toggleDrawer() {
        guard !gameMode else { return }
        sidebarWanted = sidebar.isHidden
        setSidebar(visible: sidebarWanted)
    }
    /// Whether the person wants the sidebar (Tab, the corner button); restored when game-only mode ends.
    private var sidebarWanted = true
    private func setSidebar(visible: Bool) {
        sidebar.isHidden = !visible
        sidebarWidth.constant = visible ? Self.sidebarW : 0
        if visible { syncDrawer() }
        setMaximizeLook()
    }
    private func setMaximizeLook() {
        sidebarButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: sidebar.isHidden ? "Show settings" : "Hide settings")
        sidebarButton.toolTip = sidebar.isHidden ? "Show settings (Tab)" : "Hide settings (Tab)"
        sidebarButton.isHidden = gameMode
        maximize.image = NSImage(systemSymbolName: gameMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 accessibilityDescription: gameMode ? "Back to the app layout" : "Game only, full screen")
        maximize.toolTip = gameMode ? "Back to the app layout (Esc)" : "Game only, full screen (F). Esc comes back."
    }
    /// The maximize button and F: game only, full screen; again (or Esc) for the app layout.
    @objc private func toggleGameMode() {
        gameMode.toggle()
        setSidebar(visible: !gameMode && sidebarWanted); setMaximizeLook()
        if window.styleMask.contains(.fullScreen) != gameMode { window.toggleFullScreen(nil) }
    }
    /// Leaving full screen some other way (the green button, the menu) also ends game-only mode.
    @objc private func leftFullScreen(_ n: Notification) {
        if gameMode { gameMode = false; setSidebar(visible: sidebarWanted); setMaximizeLook() }
    }
    /// The maximize button shows while the mouse moves over the game and fades 2 s after it stops (not while the
    /// pointer is on the button). In full screen the pointer hides with it while it is over the game (not the
    /// sidebar), until the mouse moves again.
    private func mouseMovedOverGame() {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; maximize.animator().alphaValue = 1; sidebarButton.animator().alphaValue = 1 }
        maximizeHide?.cancel()
        let hide = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let mouse = self.window.mouseLocationOutsideOfEventStream
            if [self.maximize, self.sidebarButton].contains(where: { $0.bounds.contains($0.convert(mouse, from: nil)) }) { self.mouseMovedOverGame(); return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; self.maximize.animator().alphaValue = 0; self.sidebarButton.animator().alphaValue = 0 }
            let overGame = self.gameView.bounds.contains(self.gameView.convert(mouse, from: nil))
            if overGame, self.gameMode || self.window.styleMask.contains(.fullScreen) { NSCursor.setHiddenUntilMouseMoves(true) }
        }
        maximizeHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: hide)
    }

    /// Live numbers and the cadence strip, 20 times a second while the sidebar shows.
    private func startDrawerTimer() {
        drawerTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, !self.sidebar.isHidden { self.syncDrawer() } }
        }
    }

    /// Copies the current state into the drawer: settings from wherever they were last changed, live numbers.
    private func syncDrawer() {
        let m = drawerModel
        m.showOnboarding = defaults.object(forKey: Key.onboarding) as? Bool ?? true
        m.autoUpdate = defaults.bool(forKey: Key.autoUpdate)
        if let s = lastStats {
            m.real = s.real; m.shown = s.shown; m.low1 = s.low1Fps; m.delayMs = s.delayMs; m.genMs = s.generateMs
        }
        let modeBadge = engine.generator.usingFRC ? " quality" : (engine.generator.tiled ? " tiled" : "")
        m.size = engine.width > 0 ? "\(engine.width)×\(engine.height)\(modeBadge)" : ""
        m.frameTimes = engine.recentFrameTimes(180)
        m.ticks = engine.recentCadence().map { DrawerModel.Tick(at: $0.at, real: $0.real) }; m.tickNow = hostNow()
        m.frameGen = engine.genOn; m.genQuality = level(Key.genQuality, 2); m.fps120 = engine.generator.framesBetween == 3; m.hudProtection = engine.stillGuardOn
        m.cadence = level(Key.cadence, 2)
        m.fastGen = engine.turbo; m.evenPacing = engine.evenPacing; m.upscaler = engine.upscaleOn
        m.sharpen = level(Key.sharpenLevel, 4); m.contrast = level(Key.contrast, 3); m.colour = level(Key.colour, 3); m.hdr = level(Key.hdr, 3)
        m.colorRange = level(Key.colorRange, 3); m.colorSpace = level(Key.colorSpace, 3); m.gammaMode = level(Key.gammaMode, 3)
        m.muted = muted; m.volume = volumeLevel
        m.showCounter = hud.visible; m.showLow = hud.showLow; m.showDetail = hud.detailed; m.corner = hud.corner
        m.device = activeDevice?.uniqueID ?? ""
    }

    /// The capture devices for the sidebar and the setup sheet, with their best mode. Once a second, not with every
    /// sidebar refresh: asking macOS for devices is not free.
    private func refreshDevices() {
        let devs = CardSource.devices(includeBuiltIn: options.has("--include-built-in")).map { d -> DrawerModel.Device in
            let mode = CardSource.bestFormat(for: d).map { "\($0.width)×\($0.height) at \(Int($0.fps.rounded())) fps, \($0.compressed ? "compressed" : "uncompressed")" } ?? "no usable video mode"
            return DrawerModel.Device(id: d.uniqueID, name: d.localizedName, mode: mode, isCard: d.modelID.contains("UVC"),
                                      link: UsbLink.of(uniqueID: d.uniqueID))
        }
        if devs != drawerModel.devices { drawerModel.devices = devs }
    }

    /// A change made in the drawer, carried out the same way as the matching key or menu item.
    private func drawerChange(_ c: DrawerModel.Change) {
        switch c {
        case .frameGen(let b): if engine.genOn != b { toggleGen() }
        case .genQuality(let n):
            let m = FrameGenerator.QualityMode(rawValue: n) ?? .fast
            if engine.generator.qualityMode != m {
                defaults.set(n, forKey: Key.genQuality)
                engine.generator.qualityMode = m
                hud.say("Frame gen: \(m.label)\(m == .quality ? " (untiled 1080p)" : "")")
                if activeDevice != nil { restartDevice() }
            }
        case .fps120(let b): if (engine.generator.framesBetween == 3) != b { toggle120() }
        case .hudProtection(let b): if engine.stillGuardOn != b { toggleHud() }
        case .cadence(let n):
            defaults.set(n, forKey: Key.cadence)
            engine.cadenceMode = RepeatDetector.CadenceMode(rawValue: n) ?? .auto
            hud.say("Cadence: \(engine.cadenceMode.label)")
        case .fastGen(let b): if engine.turbo != b { toggleTurbo() }
        case .evenPacing(let b): if engine.evenPacing != b { togglePacing() }
        case .upscaler(let b): if engine.upscaleOn != b { toggleUpscale() }
        case .sharpen(let n): defaults.set(n, forKey: Key.sharpenLevel); applyPicture()
        case .contrast(let n): defaults.set(n, forKey: Key.contrast); applyPicture()
        case .colour(let n): defaults.set(n, forKey: Key.colour); applyPicture()
        case .hdr(let n): defaults.set(n, forKey: Key.hdr); applyPicture()
        case .colorRange(let n): defaults.set(n, forKey: Key.colorRange); applyPicture()
        case .colorSpace(let n): defaults.set(n, forKey: Key.colorSpace); applyPicture()
        case .gammaMode(let n): defaults.set(n, forKey: Key.gammaMode); applyPicture()
        case .muted(let b): if muted != b { toggleSound() }
        case .volume(let v): outputVolume.level = v; defaults.set(false, forKey: Key.muted); applyVolume()
        case .showCounter(let b): if hud.visible != b { toggleDisplay() }
        case .showLow(let b): hud.showLow = b; defaults.set(b, forKey: Key.hudLow); if let s = lastStats { hud.update(s) }
        case .showDetail(let b): if hud.detailed != b { toggleDetail() }
        case .corner(let n): hud.corner = n; defaults.set(n, forKey: Key.hudCorner)
        case .finishSetup(let id):
            defaults.set(true, forKey: Key.setupDone); drawerModel.needsSetup = false
            if let d = CardSource.devices(includeBuiltIn: options.has("--include-built-in")).first(where: { $0.uniqueID == id }), d != activeDevice {
                defaults.set(d.uniqueID, forKey: Key.device); start(d)
            }
        case .showOnboarding(let b):
            defaults.set(b, forKey: Key.onboarding)
        case .autoUpdate(let b):
            defaults.set(b, forKey: Key.autoUpdate)
            if b { checkForUpdate(manual: false) }
        case .checkUpdate:
            checkForUpdate(manual: true)
        case .download(let url):
            NSWorkspace.shared.open(url)
        case .device(let id):
            if let d = CardSource.devices(includeBuiltIn: options.has("--include-built-in")).first(where: { $0.uniqueID == id }), d != activeDevice {
                defaults.set(d.uniqueID, forKey: Key.device); start(d)
            }
        }
        syncDrawer()
    }

    @objc private func toggleGen() { engine.genOn.toggle(); defaults.set(engine.genOn, forKey: Key.gen); hud.say("Frame generation \(engine.genOn ? "on" : "off")") }
    @objc private func toggleUpscale() { engine.upscaleOn.toggle(); defaults.set(engine.upscaleOn, forKey: Key.upscale); hud.say("Upscaler \(engine.upscaleOn ? "on" : "off")") }
    @objc private func toggleHud() { engine.stillGuardOn.toggle(); defaults.set(engine.stillGuardOn, forKey: Key.hud); hud.say("HUD protection \(engine.stillGuardOn ? "on" : "off")") }
    // Picture: sharpening strength (while upscaling) and the picture control. Levels are remembered.
    private static let sharpenLevels: [(String, Float)] = [("Off", 0), ("Light", 0.2), ("Medium", 0.5), ("Strong", 1)]
    private static let contrastLevels: [(String, Float)] = [("Normal", 0), ("More", 0.12), ("Much More", 0.25)]
    private static let colourLevels: [(String, Float)] = [("Normal", 1), ("More", 1.15), ("Much More", 1.3)]
    /// HDR highlight expansion: white gains up to 3× (On) or 5× (Strong), rolled off to the screen's EDR headroom. See Upscaler.hdrBoost.
    private static let hdrLevels: [(String, Float)] = [("Off", 0), ("On", 2), ("Strong", 4)]
    private static let rangeLevels: [(String, PictureConfig.ColorRange)] = [("Auto", .auto), ("Limited (16–235)", .limited), ("Full (0–255)", .full)]
    private static let spaceLevels: [(String, PictureConfig.ColorSpace)] = [("Auto", .auto), ("BT.709", .bt709), ("BT.601", .bt601)]
    private static let gammaLevels: [(String, PictureConfig.GammaMode)] = [("2.2 (TV)", .gamma22), ("sRGB", .srgb), ("2.4 (Dark Room)", .gamma24)]
    private func level(_ key: String, _ count: Int) -> Int { min(max(defaults.integer(forKey: key), 0), count - 1) }
    private func applyPicture() {
        var cfg = PictureConfig()
        cfg.sharpen = Self.sharpenLevels[level(Key.sharpenLevel, 4)].1
        cfg.contrast = Self.contrastLevels[level(Key.contrast, 3)].1
        cfg.saturation = Self.colourLevels[level(Key.colour, 3)].1
        cfg.hdrBoost = Self.hdrLevels[level(Key.hdr, 3)].1
        cfg.colorRange = Self.rangeLevels[level(Key.colorRange, 3)].1
        cfg.colorSpace = Self.spaceLevels[level(Key.colorSpace, 3)].1
        cfg.gammaMode = Self.gammaLevels[level(Key.gammaMode, 3)].1
        cfg.edrHeadroom = Float(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        engine.pictureConfig = cfg
    }
    @objc private func setColorRange(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.colorRange); applyPicture(); hud.say("Range: \(Self.rangeLevels[i.tag].0)") }
    @objc private func setColorSpace(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.colorSpace); applyPicture(); hud.say("Colour space: \(Self.spaceLevels[i.tag].0)") }
    @objc private func setGammaMode(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.gammaMode); applyPicture(); hud.say("Gamma: \(Self.gammaLevels[i.tag].0)") }
    @objc private func toggleSharpen() {     // K: next sharpening level
        let n = (level(Key.sharpenLevel, 4) + 1) % 4
        defaults.set(n, forKey: Key.sharpenLevel); applyPicture(); hud.say("Sharpening: \(Self.sharpenLevels[n].0)")
    }
    @objc private func setSharpen(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.sharpenLevel); applyPicture(); hud.say("Sharpening: \(Self.sharpenLevels[i.tag].0)") }
    @objc private func setContrast(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.contrast); applyPicture(); hud.say("Contrast: \(Self.contrastLevels[i.tag].0)") }
    @objc private func setHDR(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.hdr); applyPicture(); hud.say("HDR: \(Self.hdrLevels[i.tag].0)") }
    @objc private func nextHDR() {     // D: next HDR level
        let n = (level(Key.hdr, 3) + 1) % 3
        defaults.set(n, forKey: Key.hdr); applyPicture(); hud.say("HDR: \(Self.hdrLevels[n].0)")
    }
    @objc private func setColour(_ i: NSMenuItem) { defaults.set(i.tag, forKey: Key.colour); applyPicture(); hud.say("Colour: \(Self.colourLevels[i.tag].0)") }
    /// 120 fps generates three frames per pair, which only fits in time at 720p here, so it restarts the source.
    @objc private func toggle120() {
        let on = engine.generator.framesBetween == 1
        engine.generator.framesBetween = on ? 3 : 1; defaults.set(on, forKey: Key.fps120)
        hud.say(on ? "120 fps (720p)" : "60 fps (1080p)")
        if activeDevice != nil { restartDevice() }
    }
    @objc private func toggleTurbo() { engine.turbo.toggle(); defaults.set(engine.turbo, forKey: Key.turbo); hud.say("Fast generation \(engine.turbo ? "on" : "off")") }
    @objc private func togglePacing() { engine.evenPacing.toggle(); defaults.set(engine.evenPacing, forKey: Key.even); hud.say("Even frame pacing \(engine.evenPacing ? "on" : "off")") }
    @objc private func toggleDisplay() {
        hud.visible.toggle(); defaults.set(hud.visible, forKey: Key.display)
        if !hud.visible { hud.say("Display hidden (S to show)") }
    }
    @objc private func toggleDetail() { hud.detailed.toggle(); defaults.set(hud.detailed, forKey: Key.detail) }
    // Sound: a level (0-100%, 10% steps, one per output device) and mute, both remembered. Changing the level unmutes.
    private var volumeLevel: Double { outputVolume.level }
    private func outputChanged() {
        let uid = OutputVolume.defaultDevice()
        guard uid != outputVolume.device else { return }
        outputVolume.device = uid
        log("sound output \(uid ?? "none")"); applyVolume()
    }
    private var muted: Bool { defaults.bool(forKey: Key.muted) }
    private func applyVolume() {
        guard let a = card?.audioOut else { return }
        a.volume = muted || options.has("--mute") ? 0 : Float(volumeLevel)
        log("sound volume \(Int((a.volume * 100).rounded()))%\(muted ? " (muted)" : "")")
    }
    @objc private func toggleSound() {
        defaults.set(!muted, forKey: Key.muted); applyVolume()
        log("sound \(muted ? "off" : "on")")
        hud.say(muted ? "Sound off" : "Sound on, \(Int((volumeLevel * 100).rounded()))%")
    }
    private func stepVolume(_ d: Double) {
        let v = min(1, max(0, ((volumeLevel + d) * 10).rounded() / 10))
        outputVolume.level = v; defaults.set(false, forKey: Key.muted); applyVolume()
        hud.say("Volume \(Int((v * 100).rounded()))%")
    }
    /// M: "I hear a crackle now". Logs where that is in the two recordings (see `--record-audio`).
    private func markCrackle() {
        guard let m = card?.audioOut?.marker() else { hud.say("Not recording sound (--record-audio <folder>)"); return }
        log("crackle heard at \(m)"); hud.say("Crackle marked")
    }
    @objc private func volumeUp() { stepVolume(0.1) }
    @objc private func volumeDown() { stepVolume(-0.1) }

    /// Times what really reaches the screen for 10 seconds, then shows and logs the result.
    @objc private func measure() {
        guard !measuring, window.isVisible else { return }
        measuring = true
        hud.say("Measuring what reaches the screen...", seconds: 10)
        Task {
            guard await startProbe() else {
                finishMeasure("Needs Screen Recording permission (System Settings > Privacy & Security)", "on-screen measurement: no Screen Recording permission")
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            let r = await engine.finishProbe()
            finishMeasure(r.short, r.full)
        }
    }
    private func finishMeasure(_ short: String, _ full: String) {
        log(full); hud.say(short, seconds: 8); measuring = false
    }
    private func startProbe() async -> Bool {
        let num = CGWindowID(window.windowNumber)
        for _ in 0..<10 {
            if let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
               let w = c.windows.first(where: { $0.windowID == num }) {
                return await engine.startOutputProbe(window: w)
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    // MARK: Menus

    // MARK: Updates

    @objc private func checkForUpdateMenu() { checkForUpdate(manual: true) }

    /// A release found by an earlier check (checks run once a day), shown again until this app is that new.
    private func restoreKnownUpdate() {
        guard let d = defaults.dictionary(forKey: Key.knownUpdate) as? [String: String], let v = d["version"],
              let u = d["download"].flatMap(URL.init(string:)), let current = Updater.current, Updater.isNewer(v, than: current)
        else { defaults.removeObject(forKey: Key.knownUpdate); return }
        drawerModel.update = Updater.Release(version: v, download: u)
        drawerModel.updateStatus = "\(v) available"
    }

    /// Asks GitHub for the latest release. Automatic checks run at most once a day and stay quiet unless there is
    /// something new; a check asked for by hand always says what it found.
    private func checkForUpdate(manual: Bool) {
        if !manual {
            guard defaults.bool(forKey: Key.autoUpdate), Updater.current != nil else { return }
            let last = defaults.double(forKey: Key.lastUpdateCheck)
            guard Date().timeIntervalSince1970 - last > 86_400 else { return }
        }
        drawerModel.updateStatus = "Checking…"
        Task {
            do {
                let r = try await Updater.latest()
                defaults.set(Date().timeIntervalSince1970, forKey: Key.lastUpdateCheck)
                let current = Updater.current ?? "0"
                if Updater.isNewer(r.version, than: current) {
                    drawerModel.update = r
                    defaults.set(["version": r.version, "download": r.download.absoluteString], forKey: Key.knownUpdate)
                    drawerModel.updateStatus = "\(r.version) available"
                    log("update: \(r.version) is available (this is \(current))")
                    if manual { setSidebar(visible: true); hud.say("Suzul \(r.version) is out: Download is at the top of the sidebar.", seconds: 4) }
                } else {
                    drawerModel.update = nil; defaults.removeObject(forKey: Key.knownUpdate)
                    drawerModel.updateStatus = "Up to date (\(current))"
                    if manual { hud.say("Suzul \(current) is the latest version.") }
                }
            } catch {
                drawerModel.updateStatus = "Could not reach GitHub"
                log("update check failed: \(error.localizedDescription)")
                if manual { hud.say("Could not check for updates: GitHub did not answer.") }
            }
        }
    }

    private func buildMenus() {
        let main = NSMenu()
        func add(_ m: NSMenu) { let i = NSMenuItem(); i.submenu = m; main.addItem(i) }
        func item(_ m: NSMenu, _ title: String, _ action: Selector, _ key: String, bare: Bool = true, target: AnyObject? = nil) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if bare { i.keyEquivalentModifierMask = [] }
            i.target = target
            m.addItem(i)
        }
        let appMenu = NSMenu()
        item(appMenu, "About \(AppInfo.name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), "", bare: false)
        item(appMenu, "Check for Updates…", #selector(checkForUpdateMenu), "", bare: false, target: self)
        appMenu.addItem(.separator())
        item(appMenu, "Hide \(AppInfo.name)", #selector(NSApplication.hide(_:)), "h", bare: false)
        item(appMenu, "Quit \(AppInfo.name)", #selector(NSApplication.terminate(_:)), "q", bare: false)
        add(appMenu)

        let c = NSMenu(title: "Controls")
        item(c, "Show Settings Sidebar", #selector(toggleDrawer), "\t", target: self)
        c.addItem(.separator())
        item(c, "Frame Generation", #selector(toggleGen), "g", target: self)
        item(c, "Upscaler", #selector(toggleUpscale), "u", target: self)
        item(c, "Next Sharpening Level", #selector(toggleSharpen), "k", target: self)
        item(c, "120 fps (720p)", #selector(toggle120), "h", target: self)
        item(c, "HUD Protection", #selector(toggleHud), "p", target: self)
        item(c, "Sound", #selector(toggleSound), "a", target: self)
        item(c, "Volume Up", #selector(volumeUp), "=", target: self)
        item(c, "Volume Down", #selector(volumeDown), "-", target: self)
        c.addItem(.separator())
        item(c, "Show Frame Rate", #selector(toggleDisplay), "s", target: self)
        add(c)

        let pic = NSMenu(title: "Picture")
        func choices(_ title: String, _ levels: [(String, Float)], _ action: Selector) {
            let head = NSMenuItem(title: title, action: nil, keyEquivalent: ""); head.isEnabled = false; pic.addItem(head)
            for (n, l) in levels.enumerated() {
                let i = NSMenuItem(title: "    " + l.0, action: action, keyEquivalent: ""); i.tag = n; i.target = self; pic.addItem(i)
            }
        }
        choices("Sharpening", Self.sharpenLevels, #selector(setSharpen(_:)))
        pic.addItem(.separator())
        choices("Contrast", Self.contrastLevels, #selector(setContrast(_:)))
        pic.addItem(.separator())
        choices("Colour", Self.colourLevels, #selector(setColour(_:)))
        pic.addItem(.separator())
        choices("HDR (on an HDR screen)", Self.hdrLevels, #selector(setHDR(_:)))
        item(pic, "Next HDR Level", #selector(nextHDR), "d", target: self)
        pic.addItem(.separator())
        func choicesNamed(_ title: String, _ names: [String], _ action: Selector) {
            let head = NSMenuItem(title: title, action: nil, keyEquivalent: ""); head.isEnabled = false; pic.addItem(head)
            for (n, name) in names.enumerated() {
                let i = NSMenuItem(title: "    " + name, action: action, keyEquivalent: ""); i.tag = n; i.target = self; pic.addItem(i)
            }
        }
        choicesNamed("Range", Self.rangeLevels.map(\.0), #selector(setColorRange(_:)))
        pic.addItem(.separator())
        choicesNamed("Colour Space", Self.spaceLevels.map(\.0), #selector(setColorSpace(_:)))
        pic.addItem(.separator())
        choicesNamed("Gamma", Self.gammaLevels.map(\.0), #selector(setGammaMode(_:)))
        add(pic)

        // Things nobody needs while playing: they exist for diagnosing problems and for experiments.
        let adv = NSMenu(title: "Advanced")
        item(adv, "Fast Generation (keeps one CPU core busy)", #selector(toggleTurbo), "", bare: false, target: self)
        item(adv, "Even Frame Pacing", #selector(togglePacing), "", bare: false, target: self)
        adv.addItem(.separator())
        item(adv, "Show Detailed Numbers", #selector(toggleDetail), "", bare: false, target: self)
        item(adv, "Measure What Reaches the Screen (10 s)", #selector(measure), "", bare: false, target: self)
        add(adv)

        sourceMenu.delegate = self
        add(sourceMenu)

        let w = NSMenu(title: "Window")
        item(w, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", bare: false)
        item(w, "Game Only, Full Screen", #selector(toggleGameMode), "f", target: self)
        add(w)
        NSApp.mainMenu = main
        NSApp.windowsMenu = w
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === sourceMenu else { return }
        menu.removeAllItems()
        let all = CardSource.devices(includeBuiltIn: options.has("--include-built-in"))
        if all.isEmpty {
            let i = NSMenuItem(title: "No capture card found", action: nil, keyEquivalent: ""); i.isEnabled = false
            menu.addItem(i)
        }
        for d in all {
            let i = NSMenuItem(title: d.localizedName, action: #selector(selectDevice(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = d; i.state = d == activeDevice ? .on : .off
            menu.addItem(i)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleGen): item.state = engine.genOn ? .on : .off
        case #selector(toggleUpscale): item.state = engine.upscaleOn ? .on : .off
        case #selector(setSharpen(_:)): item.state = item.tag == level(Key.sharpenLevel, 4) ? .on : .off
        case #selector(setContrast(_:)): item.state = item.tag == level(Key.contrast, 3) ? .on : .off
        case #selector(setHDR(_:)): item.state = item.tag == level(Key.hdr, 3) ? .on : .off
        case #selector(setColour(_:)): item.state = item.tag == level(Key.colour, 3) ? .on : .off
        case #selector(setColorRange(_:)): item.state = item.tag == level(Key.colorRange, 3) ? .on : .off
        case #selector(setColorSpace(_:)): item.state = item.tag == level(Key.colorSpace, 3) ? .on : .off
        case #selector(setGammaMode(_:)): item.state = item.tag == level(Key.gammaMode, 3) ? .on : .off
        case #selector(toggleHud): item.state = engine.stillGuardOn ? .on : .off
        case #selector(toggle120): item.state = engine.generator.framesBetween == 3 ? .on : .off
        case #selector(toggleTurbo): item.state = engine.turbo ? .on : .off
        case #selector(togglePacing): item.state = engine.evenPacing ? .on : .off
        case #selector(toggleDisplay): item.state = hud.visible ? .on : .off
        case #selector(toggleDetail): item.state = hud.detailed ? .on : .off
        case #selector(toggleSound):
            item.state = card?.audioOut != nil && !muted ? .on : .off
            return card?.audioOut != nil
        case #selector(measure): return !measuring
        default: break
        }
        return true
    }
}

/// The game area. Reports mouse movement so the maximize button can appear only when needed.
final class GameView: NSView {
    var onMouse: (() -> Void)?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { onMouse?() }
    override func mouseEntered(with event: NSEvent) { onMouse?() }
}
