import AirmaiDXRuntimeCore
import Metal
import Observation
import SwiftUI
import UIKit

struct WineExternalPresentation: ViewModifier {
    let presentation: ExternalGamePresentation?

    func body(content: Content) -> some View {
        let primary = content.onChange(of: presentation, initial: true) { _, value in
            WineDisplayRouter.shared.updateExternalPresentation(value)
        }
        if #available(iOS 27.0, *) {
            primary.sceneAccessory {
                ExternalNonInteractiveAccessory(isEnabled: Binding(
                    get: { presentation != nil }, set: { _ in }
                )) {
                    WineAccessorySurface()
                }
            }
        } else {
            primary
        }
    }
}

struct ExternalGamePresentation: Equatable {
    let renderSize: CGSize
    let rotation: ExternalDisplayRotation
    let fit: DisplayMode
}

struct ExternalOutputSettings: View {
    @Binding var settings: RenderSettings
    let onSave: () -> Void

    var body: some View {
        Toggle("自动使用外接显示器", isOn: useExternal)
        if useExternal.wrappedValue {
            if let output = WineDisplayRouter.shared.output {
                LabeledContent("当前输出") {
                    Text(verbatim: "\(output.width) × \(output.height)")
                }
                LabeledContent("最高刷新率") {
                    Text("\(output.maximumRefreshRate) Hz")
                }
            }
            Picker("外屏方向", selection: rotation) {
                ForEach(ExternalDisplayRotation.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("外屏缩放", selection: fit) {
                ForEach(DisplayMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Text("竖装显示器通常使用自动方向。如果画面侧倒，可手动旋转。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var useExternal: Binding<Bool> {
        Binding(get: { settings.target == .automatic || settings.target == .external }, set: {
            settings.target = $0 ? .automatic : .device
            onSave()
        })
    }

    private var rotation: Binding<ExternalDisplayRotation> {
        Binding(get: { settings.externalRotation ?? .automatic }, set: {
            settings.externalRotation = $0
            onSave()
        })
    }

    private var fit: Binding<DisplayMode> {
        Binding(get: { settings.externalFit ?? .fit }, set: {
            settings.externalFit = $0
            onSave()
        })
    }
}

private extension ExternalDisplayRotation {
    var title: LocalizedStringResource {
        switch self {
        case .automatic: "自动（竖装显示器）"
        case .upright: "不旋转"
        case .clockwise: "顺时针 90°"
        case .upsideDown: "旋转 180°"
        case .counterclockwise: "逆时针 90°"
        }
    }
}

@MainActor @Observable
final class WineDisplayRouter {
    static let shared = WineDisplayRouter()

    struct Output: Equatable {
        let width: Int
        let height: Int
        let maximumRefreshRate: Int
    }

    private(set) var output: Output?
    @ObservationIgnored private var outputUpdatePending = false
    @ObservationIgnored private let externalViews = NSHashTable<WineExternalSurfaceView>.weakObjects()
    @ObservationIgnored private let legacyScenes = NSHashTable<WineExternalDisplayScene>.weakObjects()
    @ObservationIgnored private weak var local: WineDisplayView?
    @ObservationIgnored private weak var external: WineExternalSurfaceView?
    private(set) var presentation: ExternalGamePresentation?
    @ObservationIgnored private var registered = false

    // Wine's swapchain retains this exact layer. Only its parent and the
    // output transform change when a screen connects, rotates, or disconnects.
    @ObservationIgnored private let layer: CAMetalLayer = {
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        return layer
    }()

    func updateLocal(_ view: WineDisplayView) {
        local = view
        route()
    }

    func removeLocal(_ view: WineDisplayView) {
        guard local === view else { return }
        local = nil
        route()
    }

    func updateExternal(_ view: WineExternalSurfaceView) {
        externalViews.add(view)
        route()
    }

    func removeExternal(_ view: WineExternalSurfaceView) {
        externalViews.remove(view)
        if external === view { external = nil }
        route()
    }

    func updateExternalPresentation(_ presentation: ExternalGamePresentation?) {
        guard self.presentation != presentation else { return }
        self.presentation = presentation
        for scene in legacyScenes.allObjects { scene.show(presentation) }
        route()
    }

    func addLegacyScene(_ scene: WineExternalDisplayScene) {
        legacyScenes.add(scene)
        scene.show(presentation)
    }

    func removeLegacyScene(_ scene: WineExternalDisplayScene) {
        legacyScenes.remove(scene)
        scene.show(nil)
    }

    private func route() {
        let localScreen = local?.window?.windowScene?.screen
        let available = presentation == nil ? [] : externalViews.allObjects.filter {
            guard let screen = $0.window?.windowScene?.screen else { return false }
            return screen !== localScreen && !$0.bounds.isEmpty
        }
        if external == nil || !available.contains(where: { $0 === external }) { external = available.first }
        let destination = external?.gameLayerHost ?? local?.gameLayerHost
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let destination, let renderSize = presentation?.renderSize ?? local?.gameRenderSize {
            if layer.superlayer !== destination { destination.addSublayer(layer) }
            if layer.frame != destination.bounds { layer.frame = destination.bounds }
            if layer.drawableSize != renderSize { layer.drawableSize = renderSize }
            if !registered {
                registered = true
                nativeWineSetLayer(Unmanaged.passUnretained(layer).toOpaque())
            }
        } else if destination == nil {
            layer.removeFromSuperlayer()
            if registered {
                registered = false
                nativeWineSetLayer(nil)
            }
        }
        local?.showsTouchGuide(external != nil)
        CATransaction.commit()

        // UIKit can call layout while a SwiftUI update is in progress. Publish
        // display state after that update, with no observation on each frame.
        guard output != currentOutput, !outputUpdatePending else { return }
        outputUpdatePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.outputUpdatePending = false
            let current = self.currentOutput
            if self.output != current { self.output = current }
        }
    }

    private var currentOutput: Output? {
        guard let screen = external?.window?.windowScene?.screen else { return nil }
        let pixels = screen.currentMode?.size ?? screen.nativeBounds.size
        return Output(width: Int(pixels.width), height: Int(pixels.height),
                      maximumRefreshRate: screen.maximumFramesPerSecond)
    }
}

struct ExternalGameSurface: UIViewRepresentable {
    let presentation: ExternalGamePresentation

    func makeUIView(context: Context) -> WineExternalSurfaceView { WineExternalSurfaceView() }

    func updateUIView(_ view: WineExternalSurfaceView, context: Context) {
        if view.presentation != presentation {
            view.presentation = presentation
            view.setNeedsLayout()
        }
    }
}

private struct WineAccessorySurface: View {
    var body: some View {
        ZStack {
            Color.black
            if let presentation = WineDisplayRouter.shared.presentation {
                ExternalGameSurface(presentation: presentation)
            }
        }
        .ignoresSafeArea()
    }
}

private struct ExternalGameSceneView: View {
    let presentation: ExternalGamePresentation

    var body: some View {
        ExternalGameSurface(presentation: presentation).ignoresSafeArea()
    }
}

final class WineExternalSurfaceView: UIView {
    var presentation: ExternalGamePresentation?
    let gameLayerHost = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        layer.addSublayer(gameLayerHost)
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { WineDisplayRouter.shared.removeExternal(self) }
        else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, let presentation, !bounds.isEmpty else { return }
        let layout = HDDExternalDisplayLayout(output: bounds.size, render: presentation.renderSize,
                                              rotation: presentation.rotation, fit: presentation.fit)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gameLayerHost.bounds = CGRect(origin: .zero, size: layout.size)
        gameLayerHost.position = CGPoint(x: bounds.midX, y: bounds.midY)
        gameLayerHost.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(layout.quarterTurns) * .pi / 2))
        WineDisplayRouter.shared.updateExternal(self)
        CATransaction.commit()
    }
}

/// iOS 26 connects this scene from the role registered in Info.plist.
final class WineExternalDisplayScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var displayScene: UIWindowScene?
    private var host: UIHostingController<ExternalGameSceneView>?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard #unavailable(iOS 27.0), let scene = scene as? UIWindowScene else { return }
        displayScene = scene
        WineDisplayRouter.shared.addLegacyScene(self)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        WineDisplayRouter.shared.removeLegacyScene(self)
        displayScene = nil
    }

    func show(_ presentation: ExternalGamePresentation?) {
        guard let presentation, let displayScene else {
            window?.isHidden = true
            window?.rootViewController = nil
            window = nil
            host = nil
            return
        }
        let content = ExternalGameSceneView(presentation: presentation)
        if let host {
            host.rootView = content
        } else {
            let host = UIHostingController(rootView: content)
            let window = UIWindow(windowScene: displayScene)
            window.backgroundColor = .black
            window.rootViewController = host
            self.host = host
            self.window = window
            window.isHidden = false
        }
    }
}
