import AirmaiDXRuntimeCore
import GameController
import Observation
import SwiftUI
import UIKit

@MainActor @Observable
final class CabinetKeyboardListener {
    static let shared = CabinetKeyboardListener()
    private(set) var connected = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var installedProfile: GCKeyboardInput?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var onKey: ((Int, Bool) -> Void)?
    @ObservationIgnored private var onReset: (() -> Void)?

    func listen(owner: UUID, onKey: @escaping (Int, Bool) -> Void, onReset: @escaping () -> Void) {
        if let current = self.owner { stop(owner: current) }
        self.owner = owner
        self.onKey = onKey
        self.onReset = onReset
        let center = NotificationCenter.default
        for name in [NSNotification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect,
                     UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    if notification.name == UIApplication.willResignActiveNotification {
                        self?.unbind()
                    } else {
                        self?.bind()
                    }
                }
            })
        }
        bind()
    }

    func stop(owner: UUID) {
        guard self.owner == owner else { return }
        unbind()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        onKey = nil
        onReset = nil
        self.owner = nil
    }

    private func unbind() {
        generation &+= 1
        installedProfile?.keyChangedHandler = nil
        installedProfile = nil
        connected = false
        onReset?()
    }

    private func bind() {
        unbind()
        guard UIApplication.shared.applicationState == .active,
              let keyboard = GCKeyboard.coalesced, let input = keyboard.keyboardInput else { return }
        keyboard.handlerQueue = .main
        installedProfile = input
        let bindingGeneration = generation
        input.keyChangedHandler = { [weak self] _, _, code, down in
            MainActor.assumeIsolated {
                guard let self, self.generation == bindingGeneration,
                      UIApplication.shared.applicationState == .active else { return }
                self.onKey?(code.rawValue, down)
            }
        }
        connected = true
    }
}

struct WineCabinetKeys: ViewModifier {
    let enabled: Bool
    let map: CabinetKeyMap
    let onChange: (UInt64) -> Void
    @State private var owner = UUID()
    @State private var held: UInt64 = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: enabled, initial: true) { _, active in
                let listener = CabinetKeyboardListener.shared
                if active {
                    listener.listen(owner: owner, onKey: receive, onReset: release)
                } else {
                    listener.stop(owner: owner)
                }
            }
            .onDisappear { CabinetKeyboardListener.shared.stop(owner: owner) }
    }

    private func receive(_ code: Int, _ down: Bool) {
        let signal = map.signal(for: code)
        guard signal != 0 else { return }
        let next = down ? held | signal : held & ~signal
        guard held != next else { return }
        held = next
        onChange(next)
    }

    private func release() {
        held = 0
        onChange(0)
    }
}

struct CabinetKeyboardView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var owner = UUID()
    @State private var held: Set<Int> = []
    @State private var learningSlot: Int?

    private var mapping: CabinetKeyMap { model.configuration.cabinet.keyboardMap ?? CabinetKeyMap() }

    var body: some View {
        Form {
            Section {
                Toggle("启用手台键盘输入", isOn: $model.configuration.cabinet.keyboardFallback)
                    .onChange(of: model.configuration.cabinet.keyboardFallback) { model.saveRuntimePreferences() }
                if CabinetKeyboardListener.shared.connected {
                    Label("已检测到外接键盘", systemImage: "keyboard")
                } else {
                    Label("等待手台以键盘模式连接", systemImage: "keyboard")
                }
            } footer: {
                Text("键盘模式支持外圈八键和开始键。触摸、灯光和实体读卡需要手台提供其他接口。")
            }
            Section {
                ForEach(mapping.codes.indices, id: \.self) { slot in
                    buttonRow(slot)
                }
                if let learningSlot {
                    Button("取消", role: .cancel) { self.learningSlot = nil }
                        .accessibilityHint(Text(slotName(learningSlot)))
                }
            } header: {
                Text("按键映射")
            } footer: {
                Text("直接按键可测试。点一行，再按对应的手台键即可重新映射。")
            }
            Section {
                Button("恢复默认按键") { setMapping(CabinetKeyMap()); learningSlot = nil }
            }
        }
        .navigationTitle("手台键盘")
        .onAppear {
            CabinetKeyboardListener.shared.listen(owner: owner, onKey: receive) { held.removeAll() }
        }
        .onDisappear {
            CabinetKeyboardListener.shared.stop(owner: owner)
            learningSlot = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { learningSlot = nil }
        }
    }

    private func buttonRow(_ slot: Int) -> some View {
        let code = mapping.codes[slot]
        return Button {
            learningSlot = slot
        } label: {
            LabeledContent {
                if learningSlot == slot {
                    Text("请按对应的手台键").foregroundStyle(Color.accentColor)
                } else {
                    Text(keyLabel(code))
                        .foregroundStyle(held.contains(code) ? Color.accentColor : Color.secondary)
                        .fontWeight(held.contains(code) ? .bold : .regular)
                        .monospaced()
                }
            } label: {
                Text(slotName(slot)).foregroundStyle(.primary)
            }
        }
        .accessibilityAddTraits(held.contains(code) ? .isSelected : [])
    }

    private func slotName(_ slot: Int) -> LocalizedStringResource {
        slot == 8 ? "开始" : "外圈键 \(slot + 1)"
    }

    private func setMapping(_ mapping: CabinetKeyMap) {
        model.configuration.cabinet.keyboardMap = mapping
        model.saveRuntimePreferences()
    }

    private func receive(_ code: Int, _ down: Bool) {
        guard CabinetKeyMap.isMappable(code) else { return }
        if !down {
            held.remove(code)
        } else if held.insert(code).inserted, let learningSlot {
            var next = mapping
            next.assign(code, to: learningSlot)
            setMapping(next)
            self.learningSlot = nil
        }
    }

    private func keyLabel(_ code: Int) -> String {
        switch code {
        case 4...29: return UnicodeScalar(65 + code - 4).map(String.init) ?? ""
        case 30...39: return String((code - 29) % 10)
        case 40: return "↩"
        case 41: return "Esc"
        case 44: return "␣"
        case 58...69: return "F\(code - 57)"
        case 79: return "→"
        case 80: return "←"
        case 81: return "↓"
        case 82: return "↑"
        case 88: return "⌤"
        default: return String(format: "HID %02X", code)
        }
    }
}
