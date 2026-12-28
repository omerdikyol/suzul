import SwiftUI

/// What the sidebar shows and what it can change. AppDelegate fills it in (`syncDrawer`) and carries out changes
/// (`change`), so the sidebar, the keys and the menus always agree.
@MainActor
final class DrawerModel: ObservableObject {
    struct Device: Hashable, Identifiable {
        let id: String
        let name: String
        /// Its best video mode, e.g. "1920×1080 at 60 fps, uncompressed".
        let mode: String
        /// Looks like a capture card (not a webcam or a virtual camera).
        let isCard: Bool
        /// How it is plugged in, e.g. "USB 3 at 5 Gb/s, through USB3.1 Hub". Nil when not a USB device.
        var link: UsbLink? = nil
    }
    enum Change {
        case frameGen(Bool), genQuality(Int), fps120(Bool), hudProtection(Bool), cadence(Int), fastGen(Bool), evenPacing(Bool)
        case upscaler(Bool), sharpen(Int), contrast(Int), colour(Int), hdr(Int), colorRange(Int), colorSpace(Int), gammaMode(Int)
        case muted(Bool), volume(Double)
        case showCounter(Bool), showLow(Bool), showDetail(Bool), corner(Int)
        case device(String), finishSetup(String), showOnboarding(Bool)
        case autoUpdate(Bool), checkUpdate, download(URL)
    }

    // Live numbers.
    @Published var real = 0
    @Published var shown = 0
    @Published var low1 = 0.0
    @Published var delayMs = 0.0
    @Published var genMs = 0.0
    @Published var size = ""
    @Published var frameTimes: [Double] = []
    struct Tick { let at: Double; let real: Bool }
    /// Recent frames shown (for the cadence strip) and the time the strip is drawn up to.
    @Published var ticks: [Tick] = []
    @Published var tickNow = 0.0
    // Settings.
    @Published var frameGen = true
    @Published var genQuality = 0
    @Published var fps120 = false
    @Published var hudProtection = true
    @Published var cadence = 0
    @Published var fastGen = true
    @Published var evenPacing = true
    @Published var upscaler = true
    @Published var sharpen = 2
    @Published var contrast = 0
    @Published var colour = 0
    @Published var hdr = 0
    @Published var colorRange = 0
    @Published var colorSpace = 0
    @Published var gammaMode = 0
    @Published var muted = false
    @Published var volume = 1.0
    @Published var showCounter = true
    @Published var showLow = true
    @Published var showDetail = false
    @Published var corner = 0
    @Published var devices: [Device] = []
    @Published var device = ""
    /// First launch (no device chosen yet): the setup sheet is shown.
    @Published var needsSetup = false
    /// Whether the welcome guide opens at every launch.
    @Published var showOnboarding = true
    @Published var showHelp = false
    // Updates.
    @Published var autoUpdate = true
    /// A newer release than this app, once a check has found one.
    @Published var update: Updater.Release?
    /// What the last check found, for the line under "Check for updates", e.g. "Up to date (0.1.1)".
    @Published var updateStatus = ""

    var change: (Change) -> Void = { _ in }
}

/// The settings sidebar. Suzul's look: colours from İznik tiles (cobalt, turquoise, coral on deep ink, text in a
/// warm off-white), no gradients, thin single-colour glyphs, choices marked by an underline. The centrepiece is
/// the cadence strip: every frame shown, real ones tall and solid, generated ones short and hollow.
struct ControlDrawer: View {
    @ObservedObject var m: DrawerModel

    static let ink = Color(red: 0.055, green: 0.07, blue: 0.105)
    static let cobalt = Color(red: 0.20, green: 0.38, blue: 0.70)
    static let accent = Color(red: 0.27, green: 0.73, blue: 0.70)      // turquoise
    static let coral = Color(red: 0.86, green: 0.36, blue: 0.30)
    static let cream = Color(red: 0.93, green: 0.90, blue: 0.84)
    static let dim = Color(red: 0.93, green: 0.90, blue: 0.84).opacity(0.5)
    static let line = Color(red: 0.93, green: 0.90, blue: 0.84).opacity(0.09)

    var body: some View {
        VStack(spacing: 0) {
            title.padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
            if let u = m.update { updateBanner(u).padding(.horizontal, 20).padding(.bottom, 14) }
            hero.padding(.horizontal, 20).padding(.bottom, 16)
            Rectangle().fill(Self.line).frame(height: 1)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    section("Motion") {
                        switchRow("wand.and.rays", "Frame generation", "G", bind(\.frameGen, Change.frameGen), Help.frameGen)
                        choiceRow("sparkles", "Quality", nil, ["fast", "quality"], bind(\.genQuality, Change.genQuality), Help.genQuality)
                        switchRow("forward", "120 fps", "H", bind(\.fps120, Change.fps120), Help.fps120)
                        switchRow("text.viewfinder", "HUD protection", "P", bind(\.hudProtection, Change.hudProtection), Help.hudProtection)
                        choiceRow("metronome", "Cadence", nil, ["auto", "30 fps lock"], bind(\.cadence, Change.cadence), Help.cadence)
                    }
                    section("Picture") {
                        switchRow("arrow.up.left.and.arrow.down.right", "Upscaler", "U", bind(\.upscaler, Change.upscaler), Help.upscaler)
                        choiceRow("triangle", "Sharpening", "K", ["off", "light", "medium", "strong"], bind(\.sharpen, Change.sharpen), Help.sharpening)
                        choiceRow("circle.lefthalf.filled", "Contrast", nil, ["normal", "more", "most"], bind(\.contrast, Change.contrast), Help.contrast)
                        choiceRow("drop", "Colour", nil, ["normal", "more", "most"], bind(\.colour, Change.colour), Help.colour)
                        choiceRow("sun.max", "HDR", "D", ["off", "on", "strong"], bind(\.hdr, Change.hdr), Help.hdr)
                        choiceRow("slider.horizontal.below.rectangle", "Range", nil, ["auto", "limited", "full"], bind(\.colorRange, Change.colorRange), Help.colorRange)
                        choiceRow("paintpalette", "Colour space", nil, ["auto", "BT.709", "BT.601"], bind(\.colorSpace, Change.colorSpace), Help.colorSpace)
                        choiceRow("dial.medium", "Gamma", nil, ["2.2", "sRGB", "2.4"], bind(\.gammaMode, Change.gammaMode), Help.gammaMode)
                    }
                    section("Sound") {
                        switchRow("speaker.wave.2", "Sound", "A", Binding(get: { !m.muted }, set: { m.change(.muted(!$0)) }), Help.sound)
                        HStack(spacing: 12) {
                            Color.clear.frame(width: 16)
                            Slider(value: Binding(get: { m.volume }, set: { m.change(.volume(($0 * 20).rounded() / 20)) }), in: 0...1)
                                .tint(Self.accent).controlSize(.mini)
                            Text("\(Int((m.volume * 100).rounded()))").font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Self.dim).frame(width: 26, alignment: .trailing)
                        }
                        .opacity(m.muted ? 0.35 : 1)
                        .help("Volume. Keys: − and =")
                    }
                    section("Display") {
                        switchRow("number", "Frame-rate counter", "S", bind(\.showCounter, Change.showCounter), Help.counter)
                        switchRow("chart.bar.xaxis", "1% low in the counter", nil, bind(\.showLow, Change.showLow), Help.low1)
                        switchRow("list.bullet", "Detailed numbers", nil, bind(\.showDetail, Change.showDetail), Help.detail)
                        choiceRow("rectangle.inset.topleft.filled", "Counter corner", nil, ["↖", "↗", "↙", "↘"], bind(\.corner, Change.corner), Help.corner)
                    }
                    section("Source") {
                        if m.devices.isEmpty {
                            Text("No capture card found. Plug one in; it starts by itself.")
                                .font(.system(size: 12)).foregroundStyle(Self.dim).fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(m.devices) { d in deviceRow(d, selected: d.id == m.device) { m.change(.device(d.id)) } }
                        Button { m.needsSetup = true } label: {
                            Text("Welcome guide →").font(.system(size: 12)).foregroundStyle(Self.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    section("Advanced", open: false) {
                        switchRow("bolt", "Fast generation", nil, bind(\.fastGen, Change.fastGen), Help.fastGen)
                        switchRow("metronome", "Even frame pacing", nil, bind(\.evenPacing, Change.evenPacing), Help.pacing)
                        switchRow("arrow.down.circle", "Check for updates", nil, bind(\.autoUpdate, Change.autoUpdate), Help.updates)
                        HStack(spacing: 10) {
                            Color.clear.frame(width: 16)
                            Button { m.change(.checkUpdate) } label: {
                                Text("Check now →").font(.system(size: 12)).foregroundStyle(Self.accent)
                            }
                            .buttonStyle(.plain)
                            Text(m.updateStatus).font(.system(size: 11)).foregroundStyle(Self.dim)
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Self.ink)
        .overlay(alignment: .leading) { Rectangle().fill(Self.line).frame(width: 1) }
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $m.needsSetup) { SetupSheet(m: m) }
        .sheet(isPresented: $m.showHelp) { HelpSheet(close: { m.showHelp = false }) }
    }

    private typealias Change = DrawerModel.Change

    // MARK: Title and hero

    private var title: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 24, height: 24)
            Text("suzul").font(.system(size: 19, weight: .medium, design: .serif)).foregroundStyle(Self.cream)
            Spacer()
            Button { m.showHelp = true } label: {
                Text("help").font(.system(size: 11.5)).foregroundStyle(Self.dim)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .overlay(Capsule().stroke(Self.line, lineWidth: 1))
            }
            .buttonStyle(.plain).help("What everything does, and how it works")
        }
    }

    private func updateBanner(_ u: Updater.Release) -> some View {
        Button { m.change(.download(u.download)) } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle").font(.system(size: 12, weight: .light)).foregroundStyle(Self.accent)
                Text("Suzul \(u.version) is out").font(.system(size: 12)).foregroundStyle(Self.cream)
                Spacer()
                Text("Download").font(.system(size: 12, weight: .medium)).foregroundStyle(Self.accent)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Self.accent.opacity(0.5), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Downloads the new disk image. Open it and drag Suzul to Applications, replacing this one.")
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(m.shown)").font(.system(size: 44, weight: .light, design: .serif)).foregroundStyle(Self.cream)
                    .contentTransition(.numericText())
                VStack(alignment: .leading, spacing: 0) {
                    Text("frames a second").font(.system(size: 11)).foregroundStyle(Self.dim)
                    Text("from \(m.real) real").font(.system(size: 11)).foregroundStyle(Self.dim)
                }
            }
            .help(Help.fps)
            CadenceStrip(ticks: m.ticks, now: m.tickNow)
                .frame(height: 34)
                .help(Help.graph)
            HStack(spacing: 14) {
                figure("1% low", m.low1 > 0 ? "\(Int(m.low1.rounded()))" : "–", bad: m.low1 > 0 && m.low1 < 50).help(Help.low1.short)
                figure("delay", "\(Int(m.delayMs.rounded())) ms", bad: false).help(Help.delay)
                figure("gen", "\(Int(m.genMs.rounded())) ms", bad: m.genMs > 20).help(Help.gen)
                Spacer()
            }
        }
    }

    private func figure(_ label: String, _ value: String, bad: Bool) -> some View {
        HStack(spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(Self.dim)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(bad ? Self.coral : Self.cream)
        }
    }

    // MARK: Building blocks

    private func section<Content: View>(_ title: String, open: Bool = true, @ViewBuilder _ content: () -> Content) -> some View {
        FoldingSection(title: title, defaultOpen: open, content: content())
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 11.5, weight: .light)).foregroundStyle(Self.dim).frame(width: 16)
    }

    private func rowLabel(_ title: String, _ key: String?, _ info: Help.Entry) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 13)).foregroundStyle(Self.cream)
            InfoButton(entry: info)
        }
        .help(info.short + (key.map { "  Key: \($0)" } ?? ""))
    }

    private func switchRow(_ sym: String, _ title: String, _ key: String?, _ value: Binding<Bool>, _ info: Help.Entry) -> some View {
        HStack(spacing: 12) {
            glyph(sym)
            rowLabel(title, key, info)
            Spacer(minLength: 4)
            Toggle("", isOn: value).labelsHidden().toggleStyle(TileSwitch())
        }
    }

    private func choiceRow(_ sym: String, _ title: String, _ key: String?, _ options: [String], _ value: Binding<Int>, _ info: Help.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) { glyph(sym); rowLabel(title, key, info); Spacer() }
            UnderlineChoice(options: options, selection: value).padding(.leading, 28)
        }
    }

    private func deviceRow(_ d: DrawerModel.Device, selected: Bool, pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "smallcircle.filled.circle" : "circle").font(.system(size: 11, weight: .light))
                    .foregroundStyle(selected ? Self.accent : Self.dim).frame(width: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(d.name).font(.system(size: 13)).foregroundStyle(Self.cream)
                    Text(d.mode).font(.system(size: 11)).foregroundStyle(Self.dim)
                    LinkLine(device: d, size: 11)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func bind(_ path: KeyPath<DrawerModel, Bool>, _ make: @escaping (Bool) -> Change) -> Binding<Bool> {
        Binding(get: { m[keyPath: path] }, set: { m.change(make($0)) })
    }
    private func bind(_ path: KeyPath<DrawerModel, Int>, _ make: @escaping (Int) -> Change) -> Binding<Int> {
        Binding(get: { m[keyPath: path] }, set: { m.change(make($0)) })
    }
}

/// A device's USB link under its name; in coral with what to do when it is too slow for 1080p at 60 fps.
struct LinkLine: View {
    let device: DrawerModel.Device
    let size: CGFloat
    var body: some View {
        if let l = device.link {
            let slow = device.isCard && l.isSlow
            Text(l.summary).font(.system(size: size)).foregroundStyle(slow ? ControlDrawer.coral : ControlDrawer.dim)
            if slow {
                Text(UsbLink.slowWarning).font(.system(size: size)).foregroundStyle(ControlDrawer.coral)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 2)
            }
        }
    }
}

/// A settings section whose title folds it away or opens it again. Remembered between launches.
struct FoldingSection<Content: View>: View {
    let title: String
    let content: Content
    @AppStorage private var open: Bool
    init(title: String, defaultOpen: Bool, content: Content) {
        self.title = title; self.content = content
        _open = AppStorage(wrappedValue: defaultOpen, "section.\(title)")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 10) {
                    Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).kerning(1.8).foregroundStyle(ControlDrawer.accent)
                    Rectangle().fill(ControlDrawer.line).frame(height: 1)
                    Text(open ? "−" : "+").font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(ControlDrawer.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Hide \(title.lowercased()) settings" : "Show \(title.lowercased()) settings")
            if open { content }
        }
    }
}

/// The small "i" next to a setting: a popover with the longer explanation.
struct InfoButton: View {
    let entry: Help.Entry
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "info.circle").font(.system(size: 10, weight: .light)).foregroundStyle(ControlDrawer.dim)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .leading) {
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.title).font(.system(size: 13, weight: .semibold))
                Text(entry.long).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14).frame(width: 300)
        }
    }
}

/// On/off switch: a small square-cornered track, cobalt when on.
struct TileSwitch: ToggleStyle {
    func makeBody(configuration c: Configuration) -> some View {
        Button { c.isOn.toggle() } label: {
            RoundedRectangle(cornerRadius: 4).fill(c.isOn ? ControlDrawer.cobalt : ControlDrawer.cream.opacity(0.1))
                .frame(width: 30, height: 16)
                .overlay(alignment: c.isOn ? .trailing : .leading) {
                    RoundedRectangle(cornerRadius: 2.5).fill(c.isOn ? ControlDrawer.cream : ControlDrawer.cream.opacity(0.45))
                        .frame(width: 12, height: 12).padding(2)
                }
                .animation(.easeOut(duration: 0.12), value: c.isOn)
        }
        .buttonStyle(.plain)
    }
}

/// A choice set like type: the options as words, the chosen one in full colour with a turquoise line under it
/// that slides when the choice changes.
struct UnderlineChoice: View {
    let options: [String]
    @Binding var selection: Int
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 16) {
            ForEach(options.indices, id: \.self) { i in
                let on = selection == i
                Button { withAnimation(.easeOut(duration: 0.18)) { selection = i } } label: {
                    VStack(spacing: 4) {
                        Text(options[i]).font(.system(size: 12, weight: on ? .medium : .regular))
                            .foregroundStyle(on ? ControlDrawer.cream : ControlDrawer.dim)
                        ZStack {
                            Rectangle().fill(Color.clear).frame(height: 2)
                            if on { Rectangle().fill(ControlDrawer.accent).frame(height: 2).matchedGeometryEffect(id: "line", in: ns) }
                        }
                    }
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

/// The cadence strip: the last second of frames reaching the screen, placed by time, newest on the right.
/// Real frames from the console are tall and solid, generated ones short and hollow; smooth 60 fps reads as an even
/// tall-short rhythm. A frame that came late (a stutter) leaves a gap and is marked coral.
struct CadenceStrip: View {
    var ticks: [DrawerModel.Tick]
    var now: Double
    var body: some View {
        Canvas { ctx, size in
            let span = 1.0
            ctx.fill(Path(CGRect(x: 0, y: size.height - 1, width: size.width, height: 1)), with: .color(ControlDrawer.line))
            var prev: Double?
            for t in ticks where now - t.at <= span {
                let x = size.width * CGFloat(1 - (now - t.at) / span)
                let late = prev.map { t.at - $0 > 0.025 } ?? false
                prev = t.at
                let h: CGFloat = t.real ? size.height - 4 : (size.height - 4) * 0.5
                let r = CGRect(x: x - 1.5, y: size.height - 1 - h, width: 3, height: h)
                let colour = late ? ControlDrawer.coral : (t.real ? ControlDrawer.accent : ControlDrawer.cobalt)
                if t.real { ctx.fill(Path(roundedRect: r, cornerRadius: 1), with: .color(colour)) }
                else { ctx.stroke(Path(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1), with: .color(colour), lineWidth: 1) }
            }
        }
    }
}

// MARK: - Onboarding

/// The welcome guide: what Suzul does, connecting the console, choosing the capture card, and how to play. Shown at
/// launch until "Show this at launch" is turned off, and from "Welcome guide" under Source.
struct SetupSheet: View {
    @ObservedObject var m: DrawerModel
    @State private var page = 0
    @State private var pick = ""
    private let pages = ["Welcome", "Connect", "Capture card", "Options", "Play"]
    private typealias D = ControlDrawer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 18) {
                ForEach(pages.indices, id: \.self) { i in
                    Button { withAnimation(.easeOut(duration: 0.18)) { page = i } } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(pages[i]).font(.system(size: 11.5, weight: page == i ? .medium : .regular))
                                .foregroundStyle(page == i ? D.cream : D.dim)
                            Rectangle().fill(page >= i ? D.accent : D.line).frame(height: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 26)

            Group {
                switch page {
                case 0: welcome
                case 1: connect
                case 2: card
                case 3: options
                default: play
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack(spacing: 12) {
                Toggle("", isOn: Binding(get: { m.showOnboarding }, set: { m.change(.showOnboarding($0)) }))
                    .labelsHidden().toggleStyle(TileSwitch())
                Text("Show this at launch").font(.system(size: 12)).foregroundStyle(D.dim)
                Spacer()
                if page > 0 {
                    Button { withAnimation(.easeOut(duration: 0.18)) { page -= 1 } } label: { quiet("Back") }.buttonStyle(.plain)
                }
                if page < pages.count - 1 {
                    Button { withAnimation(.easeOut(duration: 0.18)) { page += 1 } } label: { solid("Next") }
                        .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                } else {
                    Button { m.change(.finishSetup(pick)) } label: { solid(pick.isEmpty ? "Choose a card first" : "Start playing") }
                        .buttonStyle(.plain).keyboardShortcut(.defaultAction).disabled(pick.isEmpty)
                }
            }
        }
        .padding(30)
        .frame(width: 600, height: 540)
        .background(D.ink)
        .environment(\.colorScheme, .dark)
        .onAppear { pick = m.device.isEmpty ? (m.devices.first(where: { $0.isCard }) ?? m.devices.first)?.id ?? "" : m.device }
        .onChange(of: m.devices) { _, d in if pick.isEmpty { pick = (d.first(where: { $0.isCard }) ?? d.first)?.id ?? "" } }
        .onExitCommand { m.needsSetup = false }
    }

    // MARK: Pages

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                Text("Welcome to suzul").font(.system(size: 30, weight: .regular, design: .serif)).foregroundStyle(D.cream)
            }
            para("Console games often run at 30 frames a second. Suzul shows your console on this Mac through a USB capture card, and makes a new frame between every two real ones, so what reaches your screen is 60.")
            DemoStrip().frame(height: 34).padding(.vertical, 6)
            para("This is how Suzul draws it, live, at the top of the sidebar: tall bars are real frames from the console, short hollow ones are generated. An even rhythm means smooth motion.")
            Text("Süzül is Turkish for glide.").font(.system(size: 12, design: .serif)).italic().foregroundStyle(D.dim)
        }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading("Set up the console")
            step("1", "Video output", "1080p at 60 Hz, with HDR off. A capture card shows an HDR signal flat and grey; Suzul has its own HDR.")
            step("2", "PlayStation only", "Turn HDCP off: Settings › System › HDMI. With it on, the picture stays black.")
            step("3", "Cables", "Console HDMI out → capture card → the card's USB plug into a USB 3 port on this Mac. Hubs can limit the card to compressed video.")
            step("4", "Screen", "On an external monitor, choose 120 Hz or Variable in System Settings › Displays. 60 fps cannot be shown evenly at 144 Hz.")
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Choose your capture card")
            para("Suzul remembers it. Cards that send uncompressed 1080p at 60 fps work best.")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if m.devices.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Waiting for a capture card… plug it in.").font(.system(size: 13)).foregroundStyle(D.dim)
                        }
                        .padding(.vertical, 10)
                    }
                    ForEach(m.devices) { d in
                        let on = pick == d.id
                        Button { pick = d.id } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: on ? "smallcircle.filled.circle" : "circle").font(.system(size: 12, weight: .light))
                                    .foregroundStyle(on ? D.accent : D.dim).padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 8) {
                                        Text(d.name).font(.system(size: 13.5)).foregroundStyle(D.cream)
                                        if d.isCard, d.id == m.devices.first(where: { $0.isCard })?.id {
                                            Text("recommended").font(.system(size: 10.5)).foregroundStyle(D.accent)
                                        }
                                    }
                                    Text(d.mode).font(.system(size: 11.5)).foregroundStyle(D.dim)
                                    LinkLine(device: d, size: 11.5)
                                }
                                Spacer()
                            }
                            .padding(12)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? D.accent : D.line, lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Text("Changeable any time under Source in the sidebar.").font(.system(size: 11.5)).foregroundStyle(D.dim)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Choose what's on")
            para("A good start for most games. Everything can be changed later in the sidebar, or with the keys shown.")
            VStack(alignment: .leading, spacing: 13) {
                option("Frame generation", "30 fps games shown at 60. Adds about 30 ms of delay.", "G",
                       Binding(get: { m.frameGen }, set: { m.change(.frameGen($0)) }))
                option("120 fps", "Three generated frames per real one, at 720p. For 120 Hz screens.", "H",
                       Binding(get: { m.fps120 }, set: { m.change(.fps120($0)) }))
                option("HUD protection", "Keeps still HUD text and crosshairs sharp in generated frames.", "P",
                       Binding(get: { m.hudProtection }, set: { m.change(.hudProtection($0)) }))
                option("Sound", "Plays the game's sound, in step with the picture.", "A",
                       Binding(get: { !m.muted }, set: { m.change(.muted(!$0)) }))
                choice("Sharpening", ["off", "light", "medium", "strong"], Binding(get: { m.sharpen }, set: { m.change(.sharpen($0)) }))
                choice("HDR", ["off", "on", "strong"], Binding(get: { m.hdr }, set: { m.change(.hdr($0)) }))
            }
            .padding(.top, 4)
        }
    }

    private func option(_ title: String, _ text: String, _ key: String, _ value: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 13.5)).foregroundStyle(D.cream)
                    Text(key).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(D.dim)
                }
                Text(text).font(.system(size: 11.5)).foregroundStyle(D.dim)
            }
            Spacer()
            Toggle("", isOn: value).labelsHidden().toggleStyle(TileSwitch())
        }
    }

    private func choice(_ title: String, _ options: [String], _ value: Binding<Int>) -> some View {
        HStack(spacing: 14) {
            Text(title).font(.system(size: 13.5)).foregroundStyle(D.cream).frame(width: 110, alignment: .leading)
            UnderlineChoice(options: options, selection: value)
        }
    }

    private var play: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Playing")
            para("The game fills the window, the settings sit on the right. Move the mouse over the game for two buttons in its corner: hide the settings, and full screen.")
            VStack(alignment: .leading, spacing: 7) {
                ForEach([("Tab", "Show or hide the settings"), ("F", "Game only, full screen; Esc comes back"),
                         ("G", "Frame generation on or off"), ("D", "HDR level"), ("− / =", "Volume")], id: \.0) { k in
                    HStack(spacing: 12) {
                        Text(k.0).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(D.cream)
                            .frame(minWidth: 44).padding(.vertical, 2)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(D.line, lineWidth: 1))
                        Text(k.1).font(.system(size: 12.5)).foregroundStyle(D.dim)
                    }
                }
            }
            para("Every setting explains itself: hover over it, or click the small i. The help page explains how each part works.")
            Button { m.needsSetup = false; m.showHelp = true } label: {
                Text("Open help →").font(.system(size: 12.5)).foregroundStyle(D.accent)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Pieces

    private func heading(_ t: String) -> some View {
        Text(t).font(.system(size: 26, weight: .regular, design: .serif)).foregroundStyle(D.cream)
    }
    private func para(_ t: String) -> some View {
        Text(t).font(.system(size: 13.5)).foregroundStyle(D.cream.opacity(0.75)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }
    private func step(_ n: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(n).font(.system(size: 12, design: .monospaced)).foregroundStyle(D.accent).frame(width: 14).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .medium)).foregroundStyle(D.cream)
                Text(text).font(.system(size: 12.5)).foregroundStyle(D.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func solid(_ t: String) -> some View {
        Text(t).font(.system(size: 13, weight: .medium)).foregroundStyle(D.ink)
            .padding(.horizontal, 16).padding(.vertical, 7).background(D.cream, in: RoundedRectangle(cornerRadius: 6))
    }
    private func quiet(_ t: String) -> some View {
        Text(t).font(.system(size: 13)).foregroundStyle(D.cream)
            .padding(.horizontal, 14).padding(.vertical, 7).overlay(RoundedRectangle(cornerRadius: 6).stroke(D.line, lineWidth: 1))
    }
}

/// A made-up, perfectly even 30 → 60 cadence strip that scrolls, for the welcome page.
private struct DemoStrip: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let now = tl.date.timeIntervalSinceReferenceDate
            let first = (floor(now * 60) - 60)
            let ticks = (0...60).map { k -> DrawerModel.Tick in
                let f = first + Double(k)
                return DrawerModel.Tick(at: f / 60, real: Int(f).isMultiple(of: 2))
            }
            CadenceStrip(ticks: ticks, now: now)
        }
    }
}

// MARK: - Help

/// The help page: what every setting does, the keys, and fixes for common problems.
struct HelpSheet: View {
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(AppInfo.name) help").font(.system(size: 18, weight: .bold, design: .rounded))
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    block("How it works", Help.overview)
                    ForEach(Help.groups, id: \.0) { g in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(g.0).font(.system(size: 14, weight: .semibold))
                            ForEach(g.1, id: \.title) { e in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(e.title).font(.system(size: 12.5, weight: .semibold))
                                    Text(e.long).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Under the hood").font(.system(size: 14, weight: .semibold))
                        ForEach(Help.technology, id: \.title) { e in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(e.title).font(.system(size: 12.5, weight: .semibold))
                                Text(e.long).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keys").font(.system(size: 14, weight: .semibold))
                        ForEach(Help.keys, id: \.0) { k in
                            HStack(alignment: .top) {
                                Text(k.0).font(.system(size: 12, weight: .semibold, design: .monospaced)).frame(width: 70, alignment: .leading)
                                Text(k.1).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("If something looks wrong").font(.system(size: 14, weight: .semibold))
                        ForEach(Help.troubleshooting, id: \.title) { e in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(e.title).font(.system(size: 12.5, weight: .semibold))
                                Text(e.long).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(22)
            }
        }
        .frame(width: 560, height: 620)
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Every explanation in one place: the hover text (short), the "i" popover and the help page (long).
enum Help {
    struct Entry { let title: String; let short: String; let long: String }

    static let overview = """
    A 30 fps game in a 60 Hz signal sends every frame twice. \(AppInfo.name) drops the repeats, uses Apple's frame \
    interpolator to make the frame halfway between each pair of real ones, sharpens and scales the picture to your \
    screen, and shows real and generated frames evenly spaced: 30 fps in, 60 fps on screen. The price is about \
    30 ms of extra delay, which you can feel in fast, twitchy games.
    """

    static let frameGen = Entry(title: "Frame generation", short: "Makes a new frame between every two real ones: 30 fps becomes 60.",
        long: "Makes the frame halfway between every two real frames, so a 30 fps game reaches the screen at 60 fps. Adds about 30 ms of delay. Off shows the console's frames as they are.")
    static let genQuality = Entry(title: "Quality", short: "Fast (lowest lag) vs Quality (full-frame untiled 1080p, zero seams).",
        long: "Fast uses Apple's low-latency interpolator (4 feathered tiles at 1080p on macOS 26.6, ~16 ms). Quality uses Apple's full-frame VTFrameRateConversion optical-flow + occlusion ML engine in a single untiled 1080p pass (~24 ms): zero tile seams and cleaner fast motion.")
    static let fps120 = Entry(title: "120 fps", short: "Three generated frames per pair: 30 becomes 120, at 720p.",
        long: "Generates three frames between each pair instead of one, for 120 fps. To fit in time on this Mac it runs at 720p, so the picture is softer, and it adds about 10 ms more delay. Set your screen to 120 Hz for it. Changing it restarts the picture for a moment.")
    static let hudProtection = Entry(title: "HUD protection", short: "Keeps still HUD text, crosshair and bars sharp in generated frames.",
        long: "Parts of the picture that stay still across multiple real frames, like HUD text, the crosshair or health bars, are restored when interpolation smears them. Moving skies, roads and shadows are left smooth.")
    static let cadence = Entry(title: "Cadence", short: "Auto detects 30 vs 60 fps; 30 fps lock forces steady 2:2 repeat dropping.",
        long: "Auto locks onto a 30 fps game's alternating rhythm and passes true 60 fps games straight through. Use 30 fps lock if a noisy capture card or dark scene causes auto detection to slip back to 30 fps.")
    static let upscaler = Entry(title: "Upscaler", short: "Scales the picture to your screen's real pixels with MetalFX.",
        long: "When the window is bigger than the picture, Apple's MetalFX scaler enlarges it in 16-bit float to your screen's real pixel size, which is sharper than plain stretching.")
    static let sharpening = Entry(title: "Sharpening", short: "Crisper edges after upscaling. K cycles the levels.",
        long: "Luminance-guided AMD CAS sharpening applied at output resolution after MetalFX, so detail gets crisper without bright halos or color fringing.")
    static let contrast = Entry(title: "Contrast", short: "More mid-tone contrast; black and white stay put.",
        long: "Adds contrast in the mid-tones with a gentle S-curve. Pure black and pure white do not move, so nothing clips. Normal shows the console's picture unchanged.")
    static let colour = Entry(title: "Colour", short: "Stronger colours: +15% or +30% saturation.",
        long: "Makes colours stronger by 15% (More) or 30% (Much more) in linear light without shifting hues. Normal shows the console's colours unchanged.")
    static let hdr = Entry(title: "HDR", short: "Turns the picture into HDR on an HDR screen. D cycles.",
        long: "On an HDR/XDR screen, expands highlights directly in 16-bit float Extended Dynamic Range with a smooth roll-off matched to your display's headroom, keeping mid-tones and colours accurate.")
    static let colorRange = Entry(title: "Range", short: "Video range (16–235) vs Full range (0–255).",
        long: "Auto follows the capture buffer's format. Switch to Limited if blacks look grey/washed out, or Full if blacks are crushed and highlights clip.")
    static let colorSpace = Entry(title: "Colour space", short: "Y'CbCr matrix: BT.709 (HD) or BT.601 (some USB cards).",
        long: "Auto reads the capture card's tag and defaults to BT.709. Some USB capture cards send BT.601 even at 1080p; switching here fixes shifted reds and greens.")
    static let gammaMode = Entry(title: "Gamma", short: "Display transfer curve: 2.2 (TV standard), sRGB, or 2.4.",
        long: "Console games are mastered for TV gamma 2.2–2.4. Pure 2.2 avoids the lifted grey near-blacks of the sRGB curve; 2.4 gives deeper shadows in a dark room.")
    static let sound = Entry(title: "Sound", short: "The game's sound, delayed to match the picture.",
        long: "Plays the capture card's sound, held back by exactly as much as the picture is, so voices stay in step with lips. Volume: the slider, or − and = on the keyboard.")
    static let counter = Entry(title: "Frame-rate counter", short: "The small counter in the corner of the game.",
        long: "Shows 30 → 60 fps in the corner of the game: frames from the console each second, then frames reaching your screen. S shows or hides it.")
    static let low1 = Entry(title: "1% low", short: "The frame rate of the slowest 1% of frames in the last 10 s.",
        long: "The frame rate of the slowest 1% of frames over the last 10 seconds, the way tools like RTSS report it. An average of 60 can hide stutter; the 1% low shows it. It reads low for about 10 seconds after the picture starts.")
    static let detail = Entry(title: "Detailed numbers", short: "Everything the app measures, once a second.",
        long: "A line under the counter with every measurement: real, generated and shown frames, the 1% low, spacing, late frames, cuts, delay and timings. The same line is written to the log in ~/Library/Logs.")
    static let corner = Entry(title: "Counter position", short: "Which corner of the game the counter sits in.",
        long: "Puts the counter in any corner of the game, so it does not cover the game's own HUD.")
    static let fastGen = Entry(title: "Fast generation", short: "Keeps one CPU core busy so generation is twice as fast.",
        long: "Keeps one CPU core busy while frames arrive, which makes Apple's interpolator about twice as fast (9 ms instead of 16) and cuts delay. Off saves power.")
    static let updates = Entry(title: "Check for updates", short: "Looks for a new Suzul on GitHub once a day.",
        long: "Once a day Suzul asks GitHub for its latest release and, if it is newer, shows a Download button at the top of the sidebar. The request carries nothing about you or your Mac. Nothing is installed by itself: open the downloaded disk image and drag Suzul to Applications.")
    static let pacing = Entry(title: "Even frame pacing", short: "Shows frames at evenly spaced times. Leave it on.",
        long: "Shows each generated frame exactly halfway between two real ones, on a fixed delay, so motion is even no matter how long generation took. Off shows frames the moment they are ready: a few milliseconds quicker, visibly less smooth.")

    static let fps = "Frames reaching your screen each second, and how many of them came from the console."
    static let delay = "Time from the card capturing a frame to it being handed to the display. Not the full button-to-screen delay."
    static let gen = "Time to generate one in-between frame. Amber above 20 ms: the Mac is struggling to keep up."
    static let graph = "Time between frames reaching your screen, newest on the right. Even low bars are smooth; tall amber or red bars are stutters."

    static let groups: [(String, [Entry])] = [
        ("Motion", [frameGen, genQuality, fps120, hudProtection, cadence]),
        ("Picture", [upscaler, sharpening, contrast, colour, hdr, colorRange, colorSpace, gammaMode]),
        ("Sound and display", [sound, counter, low1, detail, corner]),
        ("Advanced", [fastGen, pacing]),
    ]
    static let keys: [(String, String)] = [
        ("Tab", "Show or hide the settings sidebar"), ("F", "Game only, full screen; Esc comes back"),
        ("G", "Frame generation"), ("H", "120 fps"), ("P", "HUD protection"), ("U", "Upscaler"),
        ("K", "Next sharpening level"), ("D", "Next HDR level"), ("A", "Sound on or off"), ("− / =", "Volume down / up"),
        ("S", "Frame-rate counter"),
    ]
    /// How it works, technology by technology. Everything is Apple's own frameworks; no third-party code.
    static let technology: [Entry] = [
        Entry(title: "Capture: AVFoundation", short: "", long: "The USB capture card is read as a standard video device (UVC) with AVFoundation, uncompressed 1080p at 60 Hz in a 4:2:0 YUV layout, with the card's own timestamps so timing does not depend on when the Mac happened to receive a frame."),
        Entry(title: "Finding the real frames", short: "", long: "A 30 fps game sends each frame twice in a 60 Hz signal. Each frame is compared with the last real one on a sparse grid of pixels; the cut-off between 'same' and 'new' is learned from the last half second of play, and when the numbers are too close (slow scenes, a PS5's slightly noisy repeats) the low-high-low-high rhythm of a 30 fps game decides."),
        Entry(title: "Frame generation: VideoToolbox", short: "", long: "The in-between frames come from VTLowLatencyFrameInterpolation, Apple's machine-learning frame interpolator in VideoToolbox (macOS 26 and later), which runs on the Mac's GPU and Neural Engine. Where macOS limits it to 1280×720 per pass (macOS 26.6), 1080p is generated as four overlapping tiles and stitched back together. 120 fps asks it for the frames at 1/4, 1/2 and 3/4."),
        Entry(title: "Scene cuts and HUD protection", short: "", long: "A cut to another shot is detected when both the picture and its brightness histogram change at once; then nothing is generated, so you never see a blend of two unrelated pictures. HUD protection compares the two real frames in 4×4-pixel blocks and copies blocks that did not change straight into the generated frame."),
        Entry(title: "Picture: Metal and MetalFX", short: "", long: "A Metal compute shader converts each frame to RGB and applies sharpening (in the style of AMD's contrast-adaptive sharpening), contrast and colour. Apple's MetalFX spatial scaler then enlarges it to your screen's real pixels. Frames are tagged with the sRGB transfer curve so macOS shows the console's colours as they are; the usual video tag makes macOS lift the mid-tones."),
        Entry(title: "HDR: highlights in EDR", short: "", long: "With HDR on, the last GPU pass brightens the highlights in linear light (extended linear sRGB, 16-bit float), where values above 1 are brighter than ordinary white: Extended Dynamic Range, the extra brightness of XDR and HDR screens. The brighter a pixel, the more it is lifted (Strong more than On), rolling off smoothly within your screen's headroom. On a screen with no headroom the picture stays as it is."),
        Entry(title: "Pacing and display", short: "", long: "Real and generated frames are handed to an AVSampleBufferDisplayLayer at evenly spaced times on precise timers, on a fixed delay after capture, so motion stays even however long generation took. The app asks ProMotion screens for a steady 120 Hz."),
        Entry(title: "Sound: AVAudioEngine", short: "", long: "The card's sound is played through AVAudioEngine with its queue kept at the picture's measured delay and played exactly as captured. Only a drift over 40 ms, or a queue about to run dry, is corrected, with the join smoothed over 10 ms, so voices stay in step with the picture."),
    ]

    static let troubleshooting: [Entry] = [
        Entry(title: "The picture is black", short: "", long: "The console is probably sending copy-protected video. On a PlayStation, turn HDCP off in Settings › System › HDMI."),
        Entry(title: "Colours look washed out", short: "", long: "Make sure HDR is off on the console: a capture card shows an HDR signal flat and grey. Then try Contrast or Colour under Picture, or HDR here in the app on an HDR screen."),
        Entry(title: "Motion looks uneven on an external monitor", short: "", long: "Set the monitor to 120 Hz (or Variable) in System Settings › Displays. At 144 Hz, 60 fps cannot be shown evenly."),
        Entry(title: "The counter says 60 but the 1% low is low", short: "", long: "Some frames are held longer than others. GTA 6 itself holds a frame for 50 ms about 1.5 times a second on a PS5; that shows here and cannot be fully hidden."),
        Entry(title: "macOS asks for camera access", short: "", long: "macOS treats a capture card as a camera. Allow Camera for the picture and Microphone for the sound."),
    ]
}
