import AirmaiDXRuntimeCore
import SwiftUI
import UIKit

struct InputView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                RuntimePanel("手台键盘", symbol: "keyboard") {
                    NavigationLink {
                        CabinetKeyboardView()
                    } label: {
                        Label("按键映射与测试", systemImage: "gamecontroller")
                    }
                }
                touchPanel
            }
            .padding(20)
            .frame(maxWidth: 1000)
            .frame(maxWidth: .infinity)
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle("输入与手台")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink {
                    ConfigurationView(focus: .input)
                } label: {
                    Label("输入设置", systemImage: "slider.horizontal.3")
                }
            }
        }
    }

    private var touchPanel: some View {
        RuntimePanel("触控测试", symbol: "hand.tap") {
            MaimaiTouchDeck()
            .frame(maxWidth: horizontalSizeClass == .regular ? 430 : 520)
            .frame(maxWidth: .infinity)
            Text("点按或滑过圆盘，蓝色会标出手指所在的感应区。可同时测试多个触点。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

}

private struct MaimaiTouchDeck: View {
    @State private var active: Set<MaimaiTouchSensor> = []
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle()
                    .fill(.black.opacity(0.24))
                    .overlay(Circle().stroke(.cyan.opacity(0.48), lineWidth: 2))
                    .frame(width: side * 0.94, height: side * 0.94)

                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(size.width, size.height) * MaimaiTouchMesh.fieldRadiusScale
                    for sensor in MaimaiTouchSensor.all {
                        for polygon in MaimaiTouchMesh.polygons(for: sensor) {
                            var path = Path()
                            for (index, point) in polygon.enumerated() {
                                let mapped = CGPoint(
                                    x: center.x + point.x * radius,
                                    y: center.y + point.y * radius
                                )
                                if index == 0 { path.move(to: mapped) }
                                else { path.addLine(to: mapped) }
                            }
                            path.closeSubpath()
                            context.fill(path, with: .color(fillColor(for: sensor)))
                            context.stroke(
                                path,
                                with: .color(.white.opacity(active.contains(sensor) ? 0.92 : 0.26)),
                                lineWidth: active.contains(sensor) ? 2.25 : 1
                            )
                        }

                        let labelPoint = MaimaiTouchMesh.representativePoint(for: sensor)
                        context.draw(
                            Text(sensor.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(active.contains(sensor) ? 1 : 0.80)),
                            at: CGPoint(
                                x: center.x + labelPoint.x * radius,
                                y: center.y + labelPoint.y * radius
                            )
                        )
                    }
                }

                MaimaiMultiTouchSurface { active = $0 }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("舞萌触控区，33 个感应区")
                    .accessibilityValue(activeLabels)
                    .accessibilityHint("支持多点触控，按下和滑动时对应的 A、B、C、D、E 区会高亮")
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .aspectRatio(1, contentMode: .fit)
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { active.removeAll() }
        }
    }

    private var activeLabels: String {
        if active.isEmpty { return String(localized: "未触摸") }
        let zones = active.sorted { $0.semanticIndex < $1.semanticIndex }.map(\.label).formatted(.list(type: .and))
        return String(localized: "已按下：\(zones)")
    }

    private func fillColor(for sensor: MaimaiTouchSensor) -> Color {
        if active.contains(sensor) { return .cyan.opacity(0.86) }
        switch sensor.ring {
        case .a: return .cyan.opacity(0.16)
        case .b: return .blue.opacity(0.14)
        case .c: return .teal.opacity(0.20)
        case .d: return .indigo.opacity(0.13)
        case .e: return .mint.opacity(0.13)
        }
    }
}

private struct MaimaiMultiTouchSurface: UIViewRepresentable {
    let onChange: (Set<MaimaiTouchSensor>) -> Void

    func makeUIView(context: Context) -> MaimaiMultiTouchView {
        let view = MaimaiMultiTouchView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        view.isExclusiveTouch = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: MaimaiMultiTouchView, context: Context) {
        view.onChange = onChange
    }

    static func dismantleUIView(_ view: MaimaiMultiTouchView, coordinator: ()) {
        view.releaseAll()
    }
}

private final class MaimaiMultiTouchView: UIView {
    var onChange: ((Set<MaimaiTouchSensor>) -> Void)?
    private var contacts: [ObjectIdentifier: MaimaiTouchSensor] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        subscribeToLifecycle()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        subscribeToLifecycle()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        update(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        update(touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        remove(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        remove(touches)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { releaseAll() }
    }

    func releaseAll() {
        guard !contacts.isEmpty else { return }
        contacts.removeAll()
        onChange?([])
    }

    private func subscribeToLifecycle() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
    }

    @objc private func applicationWillResignActive() { releaseAll() }

    private func update(_ touches: Set<UITouch>) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        for touch in touches {
            let normalized = MaimaiTouchMesh.normalizedPoint(touch.location(in: self), in: bounds)
            contacts[ObjectIdentifier(touch)] = normalized.flatMap(MaimaiTouchMesh.sensor(at:))
        }
        onChange?(Set(contacts.values))
    }

    private func remove(_ touches: Set<UITouch>) {
        for touch in touches { contacts.removeValue(forKey: ObjectIdentifier(touch)) }
        onChange?(Set(contacts.values))
    }
}

