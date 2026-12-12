import SwiftUI
import VisionKit
import AVFoundation
import UIKit
import AirmaiDXRuntimeCore

@main
struct AirmaiDXiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppModel()
    @StateObject private var runtime = WineRuntimeController()
    @StateObject private var localJIT = LocalJITController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(runtime)
                .environmentObject(localJIT)
                .preferredColorScheme(.dark)
                .onOpenURL {
                    runtime.receiveCardAppURL($0)
                    localJIT.receiveAirmaiCardProxyReturn($0)
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    runtime.setPhoneReaderForeground(phase != .background)
                }
                .onChange(of: runtime.presenting) { _, presenting in
                    if !presenting { WineDisplayRouter.shared.updateExternalPresentation(nil) }
                }
                .fullScreenCover(isPresented: $runtime.presenting) {
                    WineGameScreen(runtime: runtime)
                        .environmentObject(model)
                }
                .task {
                    #if DEBUG
                    let environment = ProcessInfo.processInfo.environment
                    // Let the scene become active before stopping for a long
                    // debugger JIT preparation. In App.init the phone could
                    // auto-lock before the later game-only idle setting ran.
                    if environment["AIRMAI_PROBE_MODE"] != nil, !runtime.poolReady {
                        while UIApplication.shared.applicationState != .active {
                            do { try await Task.sleep(for: .milliseconds(200)) }
                            catch { return }
                        }
                        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
                        UIApplication.shared.isIdleTimerDisabled = true
                        defer { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }
                        do { try await Task.sleep(for: .milliseconds(300)) }
                        catch { return }
                        runRequestedDebugProbe()
                        localJIT.refreshPreparedPool()
                    }
                    if let probe = environment["AIRMAI_WINDOWS_PROBE"] {
                        if probe == "game", let rawID = environment["AIRMAI_HDD_ID"], let id = UUID(uuidString: rawID) {
                            let method = model.configuration.jit.method
                            var port: UInt16?
                            if !runtime.poolReady, method == .builtIn, !JITLocalTunnel.isBundled {
                                let check = await JITTunnelConnection.waitForConnection(afterReturn: false)
                                guard check.connection == .reachable else {
                                    SupportLogs.shared.record(.setup, "failed", details: ["step": check.connection.rawValue], reset: true)
                                    model.alertMessage = localJIT.launchRequirement(using: method)
                                    return
                                }
                                port = check.remotePairingPort
                            }
                            if !runtime.poolReady, !(await localJIT.prepare(using: method, externalRemotePairingPort: port)) {
                                model.alertMessage = localJIT.status
                                return
                            }
                            var configuration = model.configuration
                            if let keychip = environment["AIRMAI_TEST_KEYCHIP"] {
                                configuration.network.keychipID = keychip
                                configuration.network.enabled = true
                            }
                            let overrides = model.importedHDD?.id == id ? model.rawConfigurations : [:]
                            await runtime.startManagedHDD(id: id, configuration: configuration, overrides: overrides)
                        }
                        else if probe == "graphics" { await runtime.startGraphicsProbe() }
                        else { await runtime.startProbe(x64: probe == "x64" || probe == "chain64" || probe == "memory64", chain: probe.hasPrefix("chain") || probe == "memory64", memory: probe == "memory64") }
                    }
                    #endif
                }
        }
    }

}


private struct WineGameScreen: View {
    @ObservedObject var runtime: WineRuntimeController
    @EnvironmentObject private var model: AppModel
    @State private var showFullCabinet = false
    @State private var showPhoneReader = false
    @State private var showDisplayOptions = false
    @AppStorage("mobileTouchAssist") private var touchAssist = true
    @AppStorage("mobileTouchRadiusScale") private var touchRadiusScale = 1.25
    @AppStorage("mobileOuterRingExtension") private var outerRingExtension = 0.10
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let window = HDDGameWindowLayout(size: proxy.size, isPad: isPad)
                let playable = runtime.running && runtime.hasFrame
                let canStart = playable && runtime.selectReady
                let canScan = playable && (runtime.nfcEnabled || runtime.qrAvailable || runtime.phoneReaderPage)
                let canAddCoin = playable && runtime.coinEnabled
                let showsExternal = WineDisplayRouter.shared.output != nil
                let canSwitchLayout = playable && window.isWide && !showsExternal
                WineMetalSurface(size: runtime.surfaceSize,
                                 cropToPlayfield: showsExternal || (canSwitchLayout && !showFullCabinet),
                                 touchActive: playable && runtime.mobileTouchEnabled,
                                 touchAssist: touchAssist,
                                 navigationTouch: runtime.navigationTouch,
                                 touchRadiusScale: touchRadiusScale, outerRingExtension: outerRingExtension,
                                 onTouch: runtime.setMobileTouch, onRelease: runtime.releaseMobileTouch)
                    // Pad windows can have title controls and rounded corners.
                    // On Duo, the native system bar still owns the trailing edge.
                    .ignoresSafeArea(.container, edges: isPad ? [] : [.top, .bottom])
                    .safeAreaInset(edge: .trailing, spacing: 0) {
                        if window.usesSideControls && playable {
                            sideControls(canStart: canStart, canScan: canScan,
                                         canAddCoin: canAddCoin, canSwitchLayout: canSwitchLayout)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !playable {
                            VStack(spacing: 12) {
                                WineStartupIndicator(status: runtime.status, stage: runtime.launchStage)
                                SupportExportButton().buttonStyle(.bordered)
                            }
                            .padding()
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if runtime.running {
                            VStack(alignment: .leading, spacing: 8) {
                                if let status = runtime.coinStatus {
                                    Text(status)
                                        .font(.footnote)
                                        .padding(8)
                                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                        .allowsHitTesting(false)
                                }
                                if let status = runtime.cardStatus {
                                    Text(status)
                                        .font(.footnote)
                                        .padding(8)
                                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                        .allowsHitTesting(false)
                                } else if runtime.phoneReaderPage {
                                    Button("用 iPhone 刷卡", systemImage: "iphone.radiowaves.left.and.right") { showPhoneReader = true }
                                        .buttonStyle(.bordered)
                                }
                            }
                            .padding()
                        }
                    }
                    .toolbar {
                        if playable {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("显示设置", systemImage: "display") { showDisplayOptions = true }
                            }
                        }
                        WineGameToolbar(
                            canReturn: !runtime.running && !runtime.starting,
                            canStart: !window.usesSideControls && canStart,
                            canScan: !window.usesSideControls && canScan,
                            canAddCoin: !window.usesSideControls && canAddCoin,
                            canSwitchLayout: !window.usesSideControls && canSwitchLayout,
                            showFullCabinet: $showFullCabinet,
                            close: { runtime.presenting = false },
                            start: runtime.selectPlayer, coin: runtime.addCoin,
                            cardButton: cardButton)
                    }
            }
            .background(.black, ignoresSafeAreaEdges: .all)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .modifier(WineExternalPresentation(presentation: externalPresentation))
        .modifier(WineCabinetKeys(
            enabled: runtime.cabinetKeyboardEnabled && runtime.running && runtime.hasFrame && runtime.presenting
                && !showDisplayOptions && !showPhoneReader && runtime.qrScannerTicket == nil
                && !runtime.cardAppDownloadRequired,
            map: model.configuration.cabinet.keyboardMap ?? CabinetKeyMap(),
            onChange: runtime.setCabinetKeys
        ))
        .sheet(isPresented: $showPhoneReader) {
            AirmaiCardPairingView(receiver: runtime.phoneReader, inGame: true)
        }
        .sheet(isPresented: $showDisplayOptions, onDismiss: runtime.releaseMobileTouch) {
            NavigationStack {
                Form {
                    Section { ExternalOutputSettings(settings: $model.configuration.render, onSave: model.saveRuntimePreferences) }
                }
                .navigationTitle("显示设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showDisplayOptions = false }
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { runtime.qrScannerTicket != nil }, set: { if !$0 { runtime.qrScannerTicket = nil } })) {
            if let ticket = runtime.qrScannerTicket {
                GameQRScannerSheet(onCode: { runtime.acceptQR($0, ticket: ticket) })
            }
        }
        .alert("安装或更新 Airmai Card", isPresented: $runtime.cardAppDownloadRequired) {
            Button("前往 TestFlight") { UIApplication.shared.open(AirmaiCardLinks.invitation) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此安装版本无法直接使用 NFC。请安装支持跳转读卡的 Airmai Card，回到游戏点「刷卡」，读卡后会自动返回。")
        }
    }

    private var externalPresentation: ExternalGamePresentation? {
        let settings = model.configuration.render
        guard runtime.presenting, settings.target == .automatic || settings.target == .external else { return nil }
        return ExternalGamePresentation(renderSize: runtime.surfaceSize,
                                        rotation: settings.externalRotation ?? .automatic,
                                        fit: settings.externalFit ?? .fit)
    }

    private var cardButton: WineGameCardButton {
        WineGameCardButton(usesCamera: runtime.qrAvailable, usesSavedCard: runtime.canSwipeSavedAimeCard,
                           scan: scanForGame, scanOtherCard: scanOtherCardForGame)
    }

    private func scanForGame() {
        if runtime.qrAvailable { runtime.scanQR() }
        else if runtime.canSwipeSavedAimeCard { runtime.swipeSavedAimeCard() }
        else { scanOtherCardForGame() }
    }

    private func scanOtherCardForGame() {
        if runtime.nfcEnabled { runtime.scanAime() }
        else if runtime.phoneReaderPage {
            if isPad { showPhoneReader = true }
            else { runtime.scanUsingCardApp() }
        }
    }

    private func sideControls(canStart: Bool, canScan: Bool, canAddCoin: Bool,
                              canSwitchLayout: Bool) -> some View {
        VStack(spacing: 8) {
            if canStart {
                Button("开始", systemImage: "play.fill", action: runtime.selectPlayer)
                    .frame(minWidth: 44, minHeight: 44)
            }
            if canScan {
                cardButton.frame(minWidth: 44, minHeight: 44)
            }
            if canAddCoin {
                Button("投币", systemImage: "circle.badge.plus", action: runtime.addCoin)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityHint("为当前游戏添加一次点数")
            }
            if canSwitchLayout {
                Button(showFullCabinet ? LocalizedStringKey("只显示游戏圆盘") : LocalizedStringKey("显示完整机台"),
                       systemImage: showFullCabinet ? "circle" : "rectangle.portrait") {
                    showFullCabinet.toggle()
                }
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .labelStyle(.iconOnly)
        .modifier(WineGameSideButtonStyle())
        .frame(width: HDDGameWindowLayout.sideControlsWidth)
        .frame(maxHeight: .infinity)
    }
}

private struct WineGameCardButton: View {
    let usesCamera: Bool
    let usesSavedCard: Bool
    let scan: () -> Void
    let scanOtherCard: () -> Void

    var body: some View {
        if usesSavedCard {
            button
                .accessibilityHint(Text("使用已保存的卡片"))
                .contextMenu {
                    Button("使用其他读卡方式", systemImage: "wave.3.right.circle", action: scanOtherCard)
                }
        } else {
            button
        }
    }

    private var button: some View {
        Button(usesCamera ? LocalizedStringKey("扫码") : LocalizedStringKey("刷卡"),
               systemImage: usesCamera ? "qrcode.viewfinder" : "wave.3.right.circle", action: scan)
    }
}

private struct WineGameSideButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .controlSize(.large)
                .buttonBorderShape(.circle)
                .buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct WineGameToolbar: ToolbarContent {
    let canReturn: Bool
    let canStart: Bool
    let canScan: Bool
    let canAddCoin: Bool
    let canSwitchLayout: Bool
    @Binding var showFullCabinet: Bool
    let close: () -> Void
    let start: () -> Void
    let coin: () -> Void
    let cardButton: WineGameCardButton

    var body: some ToolbarContent {
        if canReturn {
            ToolbarItem(placement: .cancellationAction) {
                Button("返回", systemImage: "xmark", action: close)
            }
        }
        if canStart {
            ToolbarItem(placement: .topBarTrailing) {
                Button("开始", systemImage: "play.fill", action: start)
            }
        }
        if canScan {
            ToolbarItem(placement: .topBarTrailing) {
                cardButton
            }
        }
        if canAddCoin {
            ToolbarItem(placement: .topBarTrailing) {
                Button("投币", systemImage: "circle.badge.plus", action: coin)
                    .accessibilityHint("为当前游戏添加一次点数")
            }
        }
        if canSwitchLayout {
            ToolbarItem(placement: .topBarTrailing) {
                Button(showFullCabinet ? LocalizedStringKey("只显示游戏圆盘") : LocalizedStringKey("显示完整机台"),
                       systemImage: showFullCabinet ? "circle" : "rectangle.portrait") {
                    showFullCabinet.toggle()
                }
            }
        }
    }
}

struct WineStartupIndicator: View {
    let status: String
    let stage: HDDLaunchStage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(status).font(.callout)
            if let stage, stage != .firstFrame {
                let total = HDDLaunchStage.firstFrame.rawValue
                ProgressView(value: Double(stage.rawValue), total: Double(total))
                    .accessibilityLabel("Windows 游戏启动步骤")
                    .accessibilityValue("已完成 \(stage.rawValue) / \(total) 步")
                Text("已完成 \(stage.rawValue) / \(total) 步")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: 420, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}


private struct GameQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var authorized: Bool?
    @State private var unavailable = false
    var onCode: (String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if authorized == false {
                    ContentUnavailableView {
                        Label("相机权限未开启", systemImage: "camera")
                    } description: {
                        Text("请在系统设置中允许 AirmaiDX 使用相机。")
                    } actions: {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Link("打开设置", destination: url).buttonStyle(.bordered)
                        }
                    }
                } else if unavailable {
                    ContentUnavailableView("相机暂不可用", systemImage: "camera")
                } else if authorized == true, scenePhase == .active {
                    QRScannerView(onCode: onCode, onError: { unavailable = true })
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("扫码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                authorized = await AVCaptureDevice.requestAccess(for: .video)
            } else {
                authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            }
        }
    }
}

private struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    var onError: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(onCode: onCode, onError: onError) }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onCode = onCode
        controller.onError = onError
    }

    final class Controller: UIViewController, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
        var onError: () -> Void
        private var handled = false
        private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)

        init(onCode: @escaping (String) -> Void, onError: @escaping () -> Void) {
            self.onCode = onCode; self.onError = onError
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            scanner.delegate = self
            addChild(scanner)
            view.addSubview(scanner.view)
            scanner.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
                scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !handled else { return }
            guard DataScannerViewController.isAvailable else { onError(); return }
            do { try scanner.startScanning() } catch { onError() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning()
            super.viewWillDisappear(animated)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !handled, let text = addedItems.compactMap({ item -> String? in
                if case .barcode(let barcode) = item { return barcode.payloadStringValue }
                return nil
            }).first, (1...4096).contains(text.utf8.count), !text.contains("\0") else { return }
            handled = true
            dataScanner.stopScanning()
            onCode(text)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            if !handled { onError() }
        }
    }
}
