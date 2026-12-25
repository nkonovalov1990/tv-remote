import ServiceManagement
import SwiftUI

/// One trapezoid of the D-pad; `quarter` = clockwise 90° turns from "up".
struct Sector: Shape {
    /// OK takes 25% of the D-pad area (half the side), so sectors are this deep.
    static let depth = 0.25
    var quarter: Int
    func path(in r: CGRect) -> Path {
        var p = Path()
        // Exact diagonals: neighbours share an edge, so their 1pt strokes merge into an even hairline.
        let pts = [(0.0, 0.0), (1.0, 0.0), (1 - Self.depth, Self.depth), (Self.depth, Self.depth)].map { pt -> CGPoint in
            var (x, y) = pt
            for _ in 0..<quarter { (x, y) = (1 - y, x) }
            return CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height)
        }
        p.addLines(pts)
        p.closeSubpath()
        return p
    }
}

private struct Press: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.brightness(c.isPressed ? -0.1 : 0)
    }
}

private enum Device: String { case tv, thermostat }

struct ContentView: View {
    @Bindable var model: RemoteModel
    var thermostat: Thermostat
    var discovery: Discovery
    private enum Field { case host, pad }
    @FocusState private var focus: Field?
    @AppStorage("device") private var device = Device.tv // R41
    @State private var showSettings = false
    @State private var launchAtLogin = false

    private let side: CGFloat = 308
    private let accent = Color(red: 0x0A / 255, green: 0x5F / 255, blue: 0xD6 / 255)
    private let surface = Color(nsColor: .controlBackgroundColor)

    var body: some View {
        VStack(spacing: 12) {
            header
            if showSettings { settings }
            if device == .tv && !model.isConnected {
                Text(model.status)
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if model.status == RemoteModel.localNetworkHint { // R19
                    Button("Открыть настройки") { NSWorkspace.shared.open(RemoteModel.localNetworkSettings) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            switcher([(Device.tv, "TV"), (.thermostat, "Термостат")], selected: device) { device = $0 }
            Group {
                switch device {
                case .tv:
                    switcher([(Tab.media, "Медиа"), (.nav, "Навигация")], selected: model.tab) { model.tab = $0 }
                case .thermostat:
                    let on = thermostat.state?.on == true
                    switcher([(false, "Вручную"), (true, "По расписанию")], selected: on ? thermostat.state?.schedule : nil) { schedule in
                        Task { await thermostat.setSchedule(schedule) }
                    }
                    .disabled(!on).opacity(on ? 1 : 0.4)
                }
            }

            Group {
                switch (device, model.tab) {
                case (.thermostat, _): climate
                case (.tv, .media): media
                case (.tv, .nav): nav
                }
            }
            .frame(height: side)

            Divider()
            HStack(spacing: 8) {
                switch device {
                case .tv:
                    key(.power, "power", "Питание", size: 16, tint: .red, shape: RoundedRectangle(cornerRadius: 10)).frame(height: 32)
                    key(.home, "house", "Домой", size: 16, shape: RoundedRectangle(cornerRadius: 10)).frame(height: 32)
                    key(.back, "arrow.uturn.backward", "Назад", size: 16, shape: RoundedRectangle(cornerRadius: 10)).frame(height: 32)
                case .thermostat: // R44
                    let s = thermostat.state
                    pad("power", s?.on == false ? "Включить термостат" : "Выключить термостат", size: 16, tint: .red, shape: RoundedRectangle(cornerRadius: 10)) {
                        Task { await thermostat.togglePower() }
                    }
                    .frame(height: 32).disabled(s == nil).opacity(s == nil ? 0.4 : 1)
                    pad("lock", "Блокировка кнопок термостата", size: 16, tint: s?.locked == true ? .white : .primary, fill: s?.locked == true ? accent : nil, shape: RoundedRectangle(cornerRadius: 10)) {
                        Task { await thermostat.toggleLock() }
                    }
                    .accessibilityAddTraits(s?.locked == true ? .isSelected : [])
                    .frame(height: 32).disabled(s == nil).opacity(s == nil ? 0.4 : 1)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .focusable()
        .focused($focus, equals: .pad)
        .focusEffectDisabled()
        .onAppear {
            focus = .pad
            if model.host.isEmpty { showSettings = true } // R27
            launchAtLogin = SMAppService.mainApp.status == .enabled
            discovery.refresh() // R31
        }
        .task { // R10 connect first, then R17 poll; cancelled when the popover closes
            await model.connectIfSaved()
            while !Task.isCancelled {
                if device == .tv { await model.refresh() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: device) { // R51
            guard device == .thermostat else { return }
            thermostat.reset()
            while !Task.isCancelled {
                await thermostat.sync()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onKeyPress(phases: [.down, .repeat]) { p in // R5'; ignored while typing the IP
            guard device == .tv, focus != .host, let key = shortcut(p.key) else { return .ignored }
            if p.phase == .repeat && model.isBusy { return .handled } // R21
            Task { await model.press(key) }
            return .handled
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            let (color, label, title) = headline
            Circle().fill(color).frame(width: 8, height: 8).accessibilityLabel(label)
            Text(title)
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button { showSettings.toggle(); focus = .pad } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Настройки").accessibilityLabel("Настройки")
        }
    }

    private var headline: (Color, String, String) {
        switch device {
        case .tv:
            let title = model.tv?.appName ?? (model.host.isEmpty ? "Телевизор не выбран" : model.host) // R14
            if !model.isConnected { return (.orange, "Нет связи", title) }
            return model.tv?.awake == false ? (.secondary, "ТВ спит", title) : (.green, "ТВ включён", title) // R13
        case .thermostat:
            guard let s = thermostat.state else { return (.orange, "Нет связи", "Термостат") }
            return s.on ? (.green, "Включён", "Термостат") : (.secondary, "Выключен", "Термостат")
        }
    }

    /// Own segmented control: the system one can't be made 32pt tall.
    private func switcher<T: Hashable>(_ items: [(T, String)], selected: T?, pick: @escaping (T) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { item, title in
                let on = item == selected
                Button { pick(item) } label: {
                    Text(title).font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(on ? surface : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .shadow(color: .black.opacity(on ? 0.15 : 0), radius: 1, y: 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: 32)
        .background(Color(nsColor: .separatorColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var settings: some View {
        VStack(spacing: 8) {
            TextField("IP телевизора", text: $model.host)
                .focused($focus, equals: .host)
                .onSubmit(connect) // R33
                .textFieldStyle(.roundedBorder)
            HStack {
                Menu("Найденные ТВ") {
                    ForEach(discovery.tvs) { tv in Button(tv.name) { model.host = tv.host } }
                }
                .disabled(discovery.tvs.isEmpty)
                Button("Подключить", action: connect)
                Spacer()
                Button("Выйти") { NSApp.terminate(nil) }
            }
            Toggle("Запускать при входе", isOn: Binding { launchAtLogin } set: { setLaunchAtLogin($0) }) // R36
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func connect() {
        focus = .pad // R33: arrows drive the TV again
        Task { await model.connect() }
    }

    // On failure the toggle simply snaps back to the real state.
    private func setLaunchAtLogin(_ on: Bool) {
        let app = SMAppService.mainApp
        try? on ? app.register() : app.unregister()
        launchAtLogin = app.status == .enabled
        if on, app.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    private var media: some View {
        let tv = model.tv
        return VStack(spacing: 12) {
            Button { Task { await model.press(.playPause) } } label: {
                RoundedRectangle(cornerRadius: 20).fill(accent)
                    .overlay(VStack(spacing: 6) { // R16
                        Image(systemName: tv?.playing.map { $0 ? "pause.fill" : "play.fill" } ?? "playpause.fill").font(.system(size: 40))
                        if let t = tv?.title { Text(t).font(.system(size: 13)).lineLimit(3).multilineTextAlignment(.center).truncationMode(.tail).padding(.horizontal, 16) }
                    }.foregroundStyle(.white))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            }
            .buttonStyle(Press())
            .help("Пауза / воспроизведение (пробел)").accessibilityLabel("Пауза / воспроизведение")
            HStack(spacing: 0) {
                key(.volumeDown, "speaker.minus", "Громкость меньше", size: 40, shape: UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 20), value: tv?.volume)
                key(.volumeUp, "speaker.plus", "Громкость больше", size: 40, shape: UnevenRoundedRectangle(bottomTrailingRadius: 20, topTrailingRadius: 20), value: tv?.volume)
            }
            .buttonRepeatBehavior(.enabled) // R35
            .overlay { // R15: sits on the divider between − and +
                if let v = tv?.volume {
                    Text("\(v)").font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).background(surface).allowsHitTesting(false)
                }
            }
        }
    }

    private var climate: some View {
        let s = thermostat.state
        let big = s.map { $0.on ? Thermostat.degrees($0.target) : "Выкл" } ?? "—"
        return VStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 20).fill(surface)
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color(nsColor: .separatorColor)))
                .overlay(VStack(spacing: 6) { // R42, R45
                    Text(s.map { $0.on ? "Задано" : "Термостат" } ?? (thermostat.problem == nil ? "Термостат" : "Нет связи"))
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                    Text(big).font(.system(size: 60, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(s?.on == true ? .primary : .secondary)
                    Text(s.map { "Сейчас \(Thermostat.degrees($0.current))" } ?? thermostat.problem ?? "Подключение…")
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                })
                .accessibilityElement(children: .combine)
            HStack(spacing: 0) { // R43
                stepper(up: false, "minus", "Холоднее на 0,5°", UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 20))
                stepper(up: true, "plus", "Теплее на 0,5°", UnevenRoundedRectangle(bottomTrailingRadius: 20, topTrailingRadius: 20))
            }
        }
    }

    private func stepper(up: Bool, _ symbol: String, _ label: String, _ shape: UnevenRoundedRectangle) -> some View {
        let can = thermostat.canStep(up: up)
        return pad(symbol, label, size: 40, shape: shape) { Task { await thermostat.step(up: up) } }
            .disabled(!can).opacity(can ? 1 : 0.4)
    }

    private var nav: some View {
        let edges: [(Key, String, String, Alignment)] = [
            (.up, "chevron.up", "Вверх", .top), (.right, "chevron.right", "Вправо", .trailing),
            (.down, "chevron.down", "Вниз", .bottom), (.left, "chevron.left", "Влево", .leading),
        ]
        return ZStack {
            surface
            ForEach(edges.indices, id: \.self) { i in
                key(edges[i].0, edges[i].1, edges[i].2, size: 28, shape: Sector(quarter: i), align: edges[i].3, inset: side * Sector.depth / 2 - 14) // centre the 28pt glyph in the sector's depth
            }
            Button { Task { await model.press(.ok) } } label: {
                Rectangle().fill(surface)
                    .overlay(Rectangle().stroke(Color(nsColor: .separatorColor)))
                    .overlay(Image(systemName: "circle").font(.system(size: 40)).foregroundStyle(.primary))
            }
            .buttonStyle(Press())
            .frame(width: side * (1 - 2 * Sector.depth), height: side * (1 - 2 * Sector.depth)) // flush with the sectors' inner edges
            .help("OK (Return)").accessibilityLabel("OK")
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color(nsColor: .separatorColor)))
    }

    private func key<S: Shape>(_ k: Key, _ symbol: String, _ label: String, size: CGFloat,
                               tint: Color = .primary, shape: S, align: Alignment = .center, inset: CGFloat = 0, value: Int? = nil) -> some View {
        pad(symbol, label, size: size, tint: tint, shape: shape, align: align, inset: inset) {
            if (k == .volumeUp || k == .volumeDown) && model.isBacklogged { return } // R35
            Task { await model.press(k) }
        }
        .accessibilityValue(value.map(String.init) ?? "")
    }

    /// The repeated key look: surface fill + hairline border, icon aligned inside; only the shape is hit-testable.
    private func pad<S: Shape>(_ symbol: String, _ label: String, size: CGFloat, tint: Color = .primary, fill: Color? = nil,
                               shape: S, align: Alignment = .center, inset: CGFloat = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            shape.fill(fill ?? surface)
                .overlay(shape.stroke(Color(nsColor: .separatorColor)))
                .overlay(Image(systemName: symbol).font(.system(size: size)).foregroundStyle(tint).padding(inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: align))
                .contentShape(shape)
        }
        .buttonStyle(Press())
        .help(label).accessibilityLabel(label)
    }

    private func shortcut(_ k: KeyEquivalent) -> Key? {
        switch k {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        case .return: .ok
        case .escape, .delete: .back
        case .space: .playPause
        default: nil
        }
    }
}
