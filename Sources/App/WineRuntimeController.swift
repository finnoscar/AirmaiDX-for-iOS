import Foundation
import VisionKit
import SwiftUI
import QuartzCore
import Metal
import CoreNFC
import AirmaiDXRuntimeCore

@_silgen_name("airmai_wine_available") private func nativeWineAvailable() -> Bool
@_silgen_name("airmai_wine_pool_ready") private func nativeWinePoolReady() -> Bool
@_silgen_name("airmai_wine_start")
private func nativeWineStart(_ prefix: UnsafePointer<CChar>, _ executable: UnsafePointer<CChar>,
                             _ arguments: UnsafePointer<CChar>, _ workdir: UnsafePointer<CChar>, _ width: Int32, _ height: Int32) -> Int32
@_silgen_name("airmai_wine_is_running") private func nativeWineRunning() -> Int32
@_silgen_name("airmai_wine_exit_code") private func nativeWineExitCode() -> Int32
@_silgen_name("airmai_wine_set_layer") func nativeWineSetLayer(_ layer: UnsafeMutableRawPointer?)
@_silgen_name("airmai_wine_has_layer") private func nativeWineHasLayer() -> Bool
@_silgen_name("airmai_wine_frame_count") private func nativeWineFrameCount() -> UInt64
@_silgen_name("airmai_wine_publish_report") private func nativePublishReport(_ report: UnsafePointer<CChar>)
@_silgen_name("airmai_wine_physical_footprint") private func nativePhysicalFootprint() -> UInt64
@_silgen_name("airmai_wine_memory_headroom") private func nativeMemoryHeadroom() -> UInt64
@_silgen_name("airmai_wine_update_debug_log") private func nativeUpdateDebugLog()
@_silgen_name("airmai_wine_configure_network")
private func nativeConfigureNetwork(_ game: UnsafePointer<CChar>, _ aime: UnsafePointer<CChar>)
@_silgen_name("airmai_wine_configure_game")
private func nativeConfigureGame(_ workdir: UnsafePointer<CChar>, _ command: UnsafePointer<CChar>)

@MainActor
final class WineRuntimeController: ObservableObject {
    @Published private(set) var status = String(localized: "尚未启动")
    @Published private(set) var launchStage: HDDLaunchStage?
    @Published private(set) var starting = false
    @Published private(set) var launchFailed = false
    @Published private(set) var running = false
    @Published private(set) var hasFrame = false
    private var frames: UInt64 = 0
    @Published var presenting = false
    @Published private(set) var surfaceSize = CGSize(width: 1080, height: 1920)
    @Published private(set) var mobileTouchEnabled = false
    @Published private(set) var cabinetKeyboardEnabled = false
    @Published private(set) var coinEnabled = false
    @Published private(set) var coinStatus: String?
    @Published private(set) var navigationTouch = false
    @Published private(set) var nfcEnabled = false
    @Published private(set) var qrAvailable = false
    @Published var qrScannerTicket: UInt64?
    private var qrPrompt = GameCardPrompt()
    @Published private(set) var selectReady = false
    @Published private(set) var cardStatus: String?
    let phoneReader = AirmaiCardReceiver()
    @Published private(set) var phoneReaderPage = false
    @Published private(set) var savedAimeCardSuffix: String?
    @Published var cardAppDownloadRequired = false
    private var cardAppTransaction: CardAppHandoff.Transaction?
    private var cardAppDelivery: Task<Void, Never>?
    private var localNFCFailed = false
    private let mobileIO = MobileGameIO()
    private var cabinetLink: MobileCabinetLink?
    private let allowsPhoneReader = UIDevice.current.userInterfaceIdiom == .pad

    func setPhoneReaderForeground(_ foreground: Bool) {
        if allowsPhoneReader { phoneReader.setForeground(foreground) }
        if foreground {
            let suffix = SavedAimeCardStore.load().map { String($0.suffix(4)) }
            if savedAimeCardSuffix != suffix { savedAimeCardSuffix = suffix }
        } else {
            mobileIO.discardRemoteCard()
        }
    }

    init() {
        mobileIO.onNFCUnavailable = { [weak self] manual in
            self?.localNFCFailed = true
            if manual {
                Task { @MainActor [weak self] in self?.scanUsingCardApp() }
            }
        }
        phoneReader.presentCard = { [weak self] code in
            guard let self, self.allowsPhoneReader, self.running, self.presenting, self.phoneReaderPage,
                  UIApplication.shared.applicationState == .active else { return "readerNotReady" }
            return self.mobileIO.presentAimeAccessCode(code)
        }
    }
    private var attempted = false
    private var dnsStatus: [String: String] = [:]
    private var reportedDaemonExit = false

    func setMobileTouch(_ state: UInt64) { mobileIO.setTouch(state) }
    func releaseMobileTouch() { mobileIO.releaseScreenTouch() }
    func setCabinetKeys(_ state: UInt64) { mobileIO.setCabinetKeys(state) }
    func selectPlayer() { mobileIO.select() }
    func addCoin() { mobileIO.addCoin() }
    func scanAime() {
        if nfcEnabled && !localNFCFailed { mobileIO.scan() }
        else { scanUsingCardApp() }
    }

    var canSwipeSavedAimeCard: Bool { phoneReaderPage && !qrAvailable && savedAimeCardSuffix != nil }

    func saveAimeCard(_ input: String) -> Bool {
        guard let code = SavedAimeCardStore.normalize(input), SavedAimeCardStore.save(code) else { return false }
        savedAimeCardSuffix = String(code.suffix(4))
        return true
    }

    func removeSavedAimeCard() -> Bool {
        guard SavedAimeCardStore.remove() else { return false }
        savedAimeCardSuffix = nil
        return true
    }

    func swipeSavedAimeCard() {
        guard canSwipeSavedAimeCard, running, presenting, UIApplication.shared.applicationState == .active else { return }
        guard let code = SavedAimeCardStore.load() else {
            cardStatus = String(localized: "无法读取已保存的卡片，请前往读卡器页面检查。")
            return
        }
        switch mobileIO.presentAimeAccessCode(code) {
        case nil: break // The reader reports delivery and acknowledgement separately.
        case "readerNotReady": cardStatus = String(localized: "游戏未准备好读取卡片，请停在刷卡页重试。")
        case "readerBusy": break // Preserve the in-flight card's status.
        default: cardStatus = String(localized: "未能将卡片交给游戏，请重试。")
        }
    }

    func scanUsingCardApp() {
        guard !allowsPhoneReader, running, presenting, phoneReaderPage,
              UIApplication.shared.applicationState == .active, cardAppDelivery == nil else { return }
        guard UIApplication.shared.canOpenURL(AirmaiCardLinks.scanCapability) else {
            cardAppDownloadRequired = true; return
        }
        let ticket = mobileIO.currentCardTicket
        guard let transaction = try? CardAppHandoff.Transaction(ticket: ticket) else {
            cardStatus = String(localized: "请先进入游戏刷卡页，再试一次。"); return
        }
        cardAppTransaction = transaction
        mobileIO.releaseTouch()
        cardStatus = String(localized: "正在前往 Airmai Card，读卡后会自动返回。")
        let id = transaction.request.id
        UIApplication.shared.open(transaction.request.url()) { [weak self] opened in
            Task { @MainActor in
                guard let self, self.cardAppTransaction?.request.id == id else { return }
                if !opened {
                    self.cardAppTransaction = nil
                    self.cardAppDownloadRequired = true
                }
            }
        }
    }

    func receiveCardAppURL(_ url: URL) {
        guard url.scheme == "airmaidx", url.host == "card-return" else { return }
        guard running, presenting, var transaction = cardAppTransaction else {
            cardStatus = String(localized: "读卡请求已结束，请回到刷卡页重试。"); return
        }
        let result: CardAppHandoff.Result
        do {
            result = try transaction.consume(url, currentTicket: mobileIO.currentCardTicket)
        } catch {
            // Do not log URLs, decrypted identifiers, or cryptographic material.
            cardStatus = String(localized: "读卡结果已过期或不匹配，请在游戏刷卡页重试。")
            return
        }
        cardAppTransaction = nil
        switch result.status {
        case .cancelled: cardStatus = String(localized: "已取消刷卡。")
        case .unavailable: cardStatus = String(localized: "Airmai Card 未能完成读卡，请检查 NFC 后重试。")
        case .scanned:
            cardStatus = String(localized: "已读取卡片，等待游戏恢复…")
            cardAppDelivery?.cancel()
            cardAppDelivery = Task { [weak self] in
                defer { self?.cardAppDelivery = nil }
                // The callback may arrive before scene activation. Give the
                // suspended guest time to refresh its reader health marker.
                for _ in 0..<50 {
                    guard let self, !Task.isCancelled, self.running, self.presenting,
                          self.mobileIO.currentCardTicket == transaction.ticket else { return }
                    if UIApplication.shared.applicationState == .active {
                        if self.mobileIO.presentAppCard(result, ticket: transaction.ticket) == nil { return }
                    }
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                self?.cardStatus = String(localized: "游戏未准备好读取卡片，请停在刷卡页重试。")
            }
        }
    }

    func scanQR() {
        let ticket = mobileIO.qrPageTicket
        guard qrAvailable, ticket > 0, qrScannerTicket == nil, presenting else { return }
        qrPrompt.markOpened(ticket: ticket)
        mobileIO.releaseTouch()
        cardStatus = nil
        qrScannerTicket = ticket
    }

    func acceptQR(_ code: String, ticket: UInt64) {
        guard qrScannerTicket == ticket else { return }
        qrScannerTicket = nil
        cardStatus = mobileIO.deliverQR(code, ticket: ticket)
            ? String(localized: "已扫码，等待游戏验证。")
            : String(localized: "游戏已离开扫码页，或二维码无法读取。请重试。")
    }


    var linked: Bool { nativeWineAvailable() }
    var poolReady: Bool { nativeWinePoolReady() }

    private var stabilityPreset = "default"
    private var legacyCRT = false
    private var repairedLegacyDaemon = false
    private var daemonSHA256: String?
    private var omittedDesktopModCount = 0

    func startManagedHDD(id: UUID, configuration: AirmaiConfiguration, overrides: [String: String] = [:]) async {
        guard !attempted else { status = String(localized: "请重新打开应用后开始下一次运行。"); return }
        guard linked && poolReady else { status = String(localized: "请先连接调试器准备本次运行的 JIT。"); return }
        guard !starting else { return }
        starting = true
        launchFailed = false
        SupportLogs.shared.record(.game, "checkingFiles", reset: true)
        dnsStatus = [:]
        reportedDaemonExit = false
        legacyCRT = false
        repairedLegacyDaemon = false
        daemonSHA256 = nil
        omittedDesktopModCount = 0
        setLaunchStage(.checkingFiles)
        defer {
            cardAppTransaction = nil
            cardAppDelivery?.cancel(); cardAppDelivery = nil
            localNFCFailed = false
            launchStage = nil
            cabinetLink?.stop()
            cabinetLink = nil
            mobileIO.stop()
            mobileTouchEnabled = false
            cabinetKeyboardEnabled = false
            coinEnabled = false
            coinStatus = nil
            nfcEnabled = false
            phoneReaderPage = false
            qrAvailable = false; qrScannerTicket = nil; qrPrompt = GameCardPrompt()
            selectReady = false
        }
        let previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            starting = false
            UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
        }
        do {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let preparation = HDDLaunchPreparation(
                library: HDDLibrary(root: support.appendingPathComponent("AirmaiDX/Library")),
                runtimeRoot: support.appendingPathComponent("AirmaiDX/Runtime"))
            let (launch, recovering) = try await Task.detached(priority: .userInitiated) {
                let recovering = preparation.hadLowMemoryExit(id: id)
                return (try preparation.prepare(id: id, configuration: configuration, overrides: overrides), recovering)
            }.value
            guard let helper = Bundle.main.url(forResource: "AirmaiGameLauncher", withExtension: "exe", subdirectory: "RuntimeProbes") else {
                throw HDDLaunchError.missingFile("AirmaiGameLauncher.exe")
            }
            let launcherLogURL = launch.prefix.appendingPathComponent("drive_c/airmai-game-launcher.log")
            if FileManager.default.fileExists(atPath: launcherLogURL.path) {
                try FileManager.default.removeItem(at: launcherLogURL)
            }
            let destination = launch.prefix.appendingPathComponent("drive_c/AirmaiGameLauncher.exe")
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: helper, to: destination)
            if ProcessInfo.processInfo.environment["AIRMAI_MONO_DIAGNOSTIC"] == "1",
               let diagnostic = Bundle.main.url(forResource: "AirmaiMonoDiagnostic", withExtension: "dll", subdirectory: "RuntimeProbes") {
                // Only our own diagnostic file: never mistake an earlier run for this injection.
                let diagnosticLog = launch.prefix.appendingPathComponent("drive_c/airmai-mono-diagnostic.log")
                if FileManager.default.fileExists(atPath: diagnosticLog.path) { try FileManager.default.removeItem(at: diagnosticLog) }
                let target = launch.prefix.appendingPathComponent("drive_c/AirmaiMonoDiagnostic.dll")
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                try FileManager.default.copyItem(at: diagnostic, to: target)
            }
            let repairAPI = ProcessInfo.processInfo.environment["AIRMAI_DIAGNOSTIC_API_RELOCS"] == "1"
                || HDDDiagnosticOverlay.supportsKnownAPIRepair(package: launch.package)
            let skipEOS = ProcessInfo.processInfo.environment["AIRMAI_DIAGNOSTIC_SKIP_EOS"] == "1"
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            let omitDesktopMods = env["AIRMAI_DIAGNOSTIC_KEEP_DESKTOP_MODS"] != "1"
            let skipLegacyAquaMaiCommon = env["AIRMAI_DIAGNOSTIC_SKIP_AQUAMAI_COMMON"] == "1"
            let traceLegacyBoot = env["AIRMAI_DIAGNOSTIC_LEGACY_BOOT_TRACE"] == "1"
            #else
            let omitDesktopMods = true
            let skipLegacyAquaMaiCommon = false
            let traceLegacyBoot = false
            #endif
            let resources = Bundle.main
            let adapter = resources.url(forResource: "AirmaiMobileInput", withExtension: "dll", subdirectory: "RuntimeProbes")
            let localNFCEnabled = configuration.cabinet.coreNFCEnabled
                && SigningCapabilities.current.canUseLocalNFC && NFCTagReaderSession.readingAvailable
            let readerResource = configuration.cabinet.cardReaderEnabled
                ? resources.url(forResource: "AirmaiMobileReader", withExtension: "dll", subdirectory: "RuntimeProbes") : nil
            let canUseCamera = DataScannerViewController.isSupported
            let useCabinet = configuration.cabinet.hdxEnabled || configuration.cabinet.adxEnabled
            let needsInput = configuration.cabinet.touchEnabled || configuration.cabinet.keyboardFallback || useCabinet
            let presentation = try await Task.detached(priority: .userInitiated) {
                try HDDDiagnosticOverlay.prepareMobileLaunch(launch, repairAPI: repairAPI, skipEOS: skipEOS,
                    adapter: adapter, touch: needsInput,
                    reader: readerResource, qrCamera: canUseCamera,
                    omitLegacyDesktopMods: omitDesktopMods, skipLegacyAquaMaiCommon: skipLegacyAquaMaiCommon,
                    freePlay: configuration.compatibility.enableAquaMai
                        && configuration.compatibility.freePlay,
                    coinBridge: configuration.compatibility.enableAquaMai,
                    legacyBootTrace: traceLegacyBoot)
            }.value
            legacyCRT = presentation.usesLegacyWineCRT
            repairedLegacyDaemon = presentation.repairedLegacyDaemon
            daemonSHA256 = presentation.daemonSHA256
            omittedDesktopModCount = presentation.omittedDesktopModCount
            coinEnabled = presentation.coinEnabled
            if legacyCRT {
                for library in ["msvcr110", "msvcp110"] {
                    guard resources.url(forResource: library, withExtension: "dll", subdirectory: "RuntimeProbes/LegacyCRT") != nil else {
                        throw HDDLaunchError.missingFile("Wine LegacyCRT/\(library).dll")
                    }
                }
            }
            let windowsPackage = presentation.package
            if let directory = presentation.ioDirectory {
                mobileIO.onCardStatus = { [weak self] in self?.cardStatus = $0 }
                mobileIO.onCoinStatus = { [weak self] in self?.coinStatus = $0 }
                mobileTouchEnabled = presentation.touchEnabled && configuration.cabinet.touchEnabled
                cabinetKeyboardEnabled = presentation.touchEnabled && configuration.cabinet.keyboardFallback
                await mobileIO.configure(directory: directory, touch: presentation.touchEnabled, reader: presentation.readerEnabled, qr: presentation.qrEnabled)
                if useCabinet && presentation.touchEnabled {
                    let link = MobileCabinetLink(directory: directory, allowHDX: configuration.cabinet.hdxEnabled,
                                                 allowADX: configuration.cabinet.adxEnabled, useLights: configuration.cabinet.ledEnabled) { [weak self] bits in
                        self?.mobileIO.setCabinetTouch(bits)
                    } onButtons: { [weak self] bits in
                        self?.mobileIO.setWiredButtons(bits)
                    }
                    cabinetLink = link
                    link.start()
                }
            }
            nfcEnabled = localNFCEnabled && presentation.readerEnabled
                && SigningCapabilities.current.canUseLocalNFC && NFCTagReaderSession.readingAvailable
            let headroom = nativeMemoryHeadroom()
            let budget = headroom == 0 ? 0 : nativePhysicalFootprint() + headroom
            let (width, height, preset) = configuration.render.mobileResolution(memoryBudget: budget, recovering: recovering)
            stabilityPreset = preset
            surfaceSize = CGSize(width: width, height: height)
            presenting = true
            for _ in 0..<100 where !nativeWineHasLayer() { try await Task.sleep(for: .milliseconds(20)) }
            guard nativeWineHasLayer() else {
                status = String(localized: "无法创建游戏显示层。")
                launchFailed = true
                SupportLogs.shared.record(.game, "failed", details: ["reason": "videoSurfaceUnavailable"])
                return
            }
            let loaderDebug = ProcessInfo.processInfo.environment["AIRMAI_MELONLOADER_DEBUG"] == "1"
                ? " --melonloader.debug" : ""
            let command = "Sinmai.exe --melonloader.disablestartscreen --melonloader.hideconsole\(loaderDebug) -force-d3d11 -screen-fullscreen 0 -screen-width \(width) -screen-height \(height) -logFile C:\\AirmaiDX\\Session\\unity-player.log"
            windowsPackage.withCString { w in command.withCString { c in nativeConfigureGame(w, c) } }
            // Scoped IPv4 DNS and gateway checks work with the actual HDD endpoints.
            // The native HTTP transport remains restricted to the known MuNET route.
            let gameHost = configuration.network.transportCompatibility ? launch.gameAuthHost : ""
            let aimeHost = configuration.network.transportCompatibility ? launch.aimeDBHost : ""
            setLaunchStage(.startingWine)
            await publishSession(launch, stage: .startingWine, launcher: "")
            attempted = true
            let result = await Task.detached(priority: .userInitiated) {
                // The pinned translator's diagnostic frame walk can cross the
                // native stack boundary with any HDD version. Its exact-site
                // guard must not depend on the game's cabinet drive layout.
                setenv("AIRMAI_GUARD_NATIVE_FRAME_PROBE", "1", 1)
                if presentation.usesLegacyWineCRT { setenv("AIRMAI_LEGACY_X64_CRT", "1", 1) }
                else { unsetenv("AIRMAI_LEGACY_X64_CRT") }
                gameHost.withCString { game in
                    aimeHost.withCString { aime in nativeConfigureNetwork(game, aime) }
                }
                return launch.prefix.path.withCString { p in "C:\\AirmaiGameLauncher.exe".withCString { e in
                    "".withCString { a in windowsPackage.withCString { w in nativeWineStart(p, e, a, w, Int32(width), Int32(height)) } }
                } }
            }.value
            guard result == 0 else {
                launchFailed = true
                status = String(localized: "游戏运行环境启动失败（\(result)），请查看诊断。")
                await publishSession(launch, stage: .startingWine, launcher: "", exitCode: result)
                return
            }
            starting = false
            let monitor = HDDSessionMonitor(launch: launch, launcherLog: launcherLogURL)
            var requestedDNSStatus = false
            repeat {
                try await Task.sleep(for: .milliseconds(500))
                let sample = await monitor.poll(stage: launchStage ?? .startingWine, readCard: presenting && presentation.readerEnabled, readQR: mobileIO.qrConfigured)
                frames = sample.frames
                if hasFrame != (frames > 0) { hasFrame = frames > 0 }
                if running != sample.running { running = sample.running }
                if selectReady != sample.selectReady { selectReady = sample.selectReady }
                if navigationTouch != sample.navigationTouch { navigationTouch = sample.navigationTouch }
                let outcome = sample.outcome
                if let code = outcome.daemonExitHex, !reportedDaemonExit {
                    reportedDaemonExit = true
                    SupportLogs.shared.record(.game, "daemonExited", details: [
                        "windowsExitCode": code, "frames": String(sample.frames),
                        "startupStage": String(describing: outcome.stage)
                    ])
                }
                if running {
                    let cardTicket = presenting ? (sample.cardTicket ?? 0) : 0
                    let autoScanNFC = nfcEnabled && savedAimeCardSuffix == nil && (sample.qrTicket ?? 0) == 0
                    mobileIO.updateCardPrompt(ticket: cardTicket, scanLocally: autoScanNFC)
                    let readerPage = presentation.readerEnabled && cardTicket > 0 && (sample.qrTicket ?? 0) == 0
                    if phoneReaderPage != readerPage { phoneReaderPage = readerPage }
                    if mobileIO.qrConfigured {
                        let ticket = sample.qrTicket ?? 0
                        mobileIO.updateQRTicket(ticket)
                        if qrAvailable != (ticket > 0) { qrAvailable = ticket > 0 }
                        if let scanner = qrScannerTicket, scanner != ticket { qrScannerTicket = nil }
                        if presenting && qrPrompt.shouldOpen(ticket: ticket, foreground: UIApplication.shared.applicationState == .active,
                                                              scannerIdle: qrScannerTicket == nil) { scanQR() }
                    }
                    if frames > 0 && !requestedDNSStatus {
                        requestedDNSStatus = true
                        let authHost = launch.gameAuthHost
                        let aimeHost = launch.aimeDBHost
                        let chime = mobileIO.qrConfigured
                        if !authHost.isEmpty || !aimeHost.isEmpty || chime {
                            Task { [weak self] in
                                self?.dnsStatus = await Task.detached(priority: .utility) {
                                    var state = ["game": GameDNSDiagnostics.classify(authHost), "aime": GameDNSDiagnostics.classify(aimeHost)]
                                    if chime {
                                        state["chimeAllnet"] = GameDNSDiagnostics.classify("ai.sys-allnet.cn")
                                        state["chimeAll"] = GameDNSDiagnostics.classify("ai.sys-all.cn")
                                    }
                                    return state
                                }.value
                            }
                        }
                    }
                    setLaunchStage(outcome.stage)
                    if let code = outcome.daemonExitHex, !selectReady {
                        let message = String(localized: "机台服务已退出（\(code)）。请导出诊断日志。")
                        if status != message { status = message }
                    }
                } else {
                    launchFailed = frames == 0 || sample.exitCode != 0 || (outcome.windowsExitCode ?? 0) != 0
                    let code = outcome.windowsExitHex ?? String(sample.exitCode)
                    switch outcome.stage {
                    case .checkingFiles, .startingWine:
                        status = String(localized: "Windows 运行环境已退出（\(code)）。")
                    case .startingDaemon:
                        status = String(localized: "AMDaemon 启动未完成（\(code)）。")
                    case .startingSinmai:
                        status = String(localized: "Sinmai 进程未能启动（\(code)）。")
                    case .initializingUnity:
                        status = String(localized: "Sinmai 在显示第一帧前退出（\(code)）。")
                    case .firstFrame:
                        status = String(localized: "游戏进程已结束（\(code)）。")
                    }
                    launchStage = nil
                }
                if let diagnostics = sample.diagnostics {
                    await publishSession(launch, stage: outcome.stage, launcher: diagnostics.launcher,
                                         outcome: outcome, diagnostics: diagnostics)
                }
            } while running
        } catch {
            launchFailed = true
            status = error.localizedDescription
            SupportLogs.shared.record(.game, "failed", details: HDDUserDiagnostics.failure(error))
            let data = try? JSONSerialization.data(withJSONObject: ["kind": "hdd-preparation", "error": status])
            if let data { String(decoding: data, as: UTF8.self).withCString { nativePublishReport($0) } }
        }
    }

    private func updateRenderingState() {
        frames = nativeWineFrameCount()
        let rendered = frames > 0
        if hasFrame != rendered { hasFrame = rendered }
        let isRunning = nativeWineRunning() != 0
        if running != isRunning { running = isRunning }
    }

    private func setLaunchStage(_ stage: HDDLaunchStage) {
        guard launchStage != stage else { return }
        launchStage = stage
        if stage != .checkingFiles { SupportLogs.shared.record(.game, String(describing: stage)) }
        switch stage {
        case .checkingFiles: status = String(localized: "检查游戏文件、配置和 VFS…")
        case .startingWine: status = String(localized: "启动 Windows 运行环境…")
        case .startingDaemon: status = String(localized: "启动 AMDaemon…")
        case .startingSinmai: status = String(localized: "启动 Sinmai…")
        case .initializingUnity: status = String(localized: "等待 Unity 提交第一帧；首次启动可能需要数分钟。")
        case .firstFrame: status = String(localized: "游戏已开始渲染")
        }
    }

    private func publishSession(_ launch: PreparedHDDLaunch, stage: HDDLaunchStage?, launcher: String,
                                exitCode: Int32? = nil, outcome: HDDLaunchOutcome? = nil,
                                diagnostics: HDDSessionDiagnostics = .init()) async {
        let running = running, starting = starting, frames = frames
        let runtimeExit = exitCode ?? diagnostics.exitCode
        let renderWidth = Int(surfaceSize.width), renderHeight = Int(surfaceSize.height)
        let stabilityPreset = stabilityPreset, legacyCRT = legacyCRT, repairedLegacyDaemon = repairedLegacyDaemon
        let daemonSHA256 = daemonSHA256
        let signing = SigningCapabilities.current.diagnosticDetails
        let omittedDesktopModCount = omittedDesktopModCount, dnsStatus = dnsStatus, selectReady = selectReady
        let cardTicket = mobileIO.cardPageTicket ?? 0, nfc = mobileIO.scanDiagnostic, nfcTrigger = mobileIO.scanTrigger ?? "none"
        let launchFailed = launchFailed
        let (state, support) = await Task.detached(priority: .utility) {
            var report: [String: Any] = ["kind": "hdd-session", "gameID": launch.game.id.uuidString, "running": running,
                "starting": starting, "frames": frames, "exitCode": runtimeExit, "launcher": launcher,
                "prefix": launch.prefix.path, "session": launch.session.path, "time": ISO8601DateFormatter().string(from: Date())]
            report["signing"] = signing
            if let stage { report["startupStep"] = stage.rawValue }
            if let code = outcome?.windowsExitHex { report["windowsExitCode"] = code }
            if let code = outcome?.daemonExitHex { report["daemonExitCode"] = code }
            if let daemonSHA256 { report["amdaemonSHA256"] = daemonSHA256 }
            if let failure = outcome?.launcherFailure { report["launcherFailure"] = failure }
            let footprint = diagnostics.footprint
            if footprint > 0 {
                report["host"] = ["pid": ProcessInfo.processInfo.processIdentifier,
                                  "physicalFootprintBytes": footprint, "memoryHeadroomBytes": diagnostics.headroom,
                                  "renderWidth": renderWidth, "renderHeight": renderHeight,
                                  "peakFootprintBytes": diagnostics.peakFootprint,
                                  "minimumHeadroomBytes": diagnostics.minimumHeadroom ?? diagnostics.headroom] as [String: Any]
            }
            report["mobileIO"] = ["touch": diagnostics.markers.contains("touch-ready"), "buttons": diagnostics.markers.contains("buttons-ready"),
                                  "inputContext": diagnostics.inputContext,
                                  "select": selectReady, "readerInitialized": diagnostics.markers.contains("reader-initialized"),
                                  "readerPolling": diagnostics.markers.contains("reader-ready"),
                                  "cardPageHook": diagnostics.markers.contains("card-prompt-ready"),
                                  "qrCameraHook": diagnostics.markers.contains("qr-ready"),
                                  "cardPage": cardTicket, "nfc": nfc,
                                  "nfcTrigger": nfcTrigger]
            report["stabilityPreset"] = stabilityPreset
            if legacyCRT { report["compatibilityProfile"] = "vc11-x64-data-imports" }
            if repairedLegacyDaemon { report["relocatedLegacyDaemon"] = true }
            if omittedDesktopModCount > 0 { report["omittedDesktopModCount"] = omittedDesktopModCount }
            report["networkProfile"] = ["source": launch.networkSource, "gameHostConfigured": !launch.gameAuthHost.isEmpty,
                                        "aimeHostConfigured": !launch.aimeDBHost.isEmpty, "keychipConfigured": launch.network.hasMachineID] as [String: Any]
            if !dnsStatus.isEmpty { report["hostDNS"] = dnsStatus }
            if !diagnostics.chimeTransport.isEmpty { report["chimeTransport"] = diagnostics.chimeTransport }
            if diagnostics.qrConsumed { report["qrDeliveredToGame"] = true }
            if !diagnostics.frameTiming.isEmpty { report["frameTiming"] = diagnostics.frameTiming }
            if !diagnostics.daemonStatus.isEmpty { report["daemonStatus"] = diagnostics.daemonStatus }
            if diagnostics.addressSpaceExhausted { report["addressSpaceExhausted"] = true }
            if diagnostics.compactFEXArena { report["fexArenaMiB"] = 3072 }
            if diagnostics.sawFEXSIGBUS {
                report["observedRuntimeSignals"] = ["fexJitSIGBUS"]
                report["runtimeFaultHint"] = "FEX logged a JIT SIGBUS; this alone does not establish the exit cause"
            }
            var support: [String: String] = [
                "frames": String(frames), "runtimeExitCode": String(runtimeExit),
                "renderSize": "\(renderWidth)x\(renderHeight)",
                "physicalFootprintBytes": String(footprint), "memoryHeadroomBytes": String(diagnostics.headroom),
                "peakFootprintBytes": String(diagnostics.peakFootprint), "minimumHeadroomBytes": String(diagnostics.minimumHeadroom ?? diagnostics.headroom),
                "configurationSource": launch.networkSource, "stabilityPreset": stabilityPreset,
                "networkProfile.gameHostConfigured": String(!launch.gameAuthHost.isEmpty),
                "networkProfile.aimeHostConfigured": String(!launch.aimeDBHost.isEmpty),
                "networkProfile.keychipConfigured": String(launch.network.hasMachineID)
            ]
            support["inputContext"] = diagnostics.inputContext
            for (key, value) in signing { support["signing.\(key)"] = value }
            if let stage { support["startupStage"] = String(describing: stage) }
            if let unity = launch.game.unityVersion { support["unityVersion"] = unity }
            if let code = outcome?.windowsExitHex { support["windowsExitCode"] = code }
            if let code = outcome?.daemonExitHex { support["daemonExitCode"] = code }
            if let daemonSHA256 { support["amdaemonSHA256"] = daemonSHA256 }
            if let error = outcome?.launcherFailure { support["launcherFailure"] = error }
            if legacyCRT { support["compatibilityProfile"] = "vc11-x64-data-imports" }
            if repairedLegacyDaemon { support["relocatedLegacyDaemon"] = "true" }
            if diagnostics.addressSpaceExhausted { support["addressSpaceExhausted"] = "true" }
            if diagnostics.compactFEXArena { support["fexArenaMiB"] = "3072" }
            if diagnostics.sawFEXSIGBUS { support["observedRuntimeSignals"] = "fexJitSIGBUS" }
            if selectReady { support["playerSelectReady"] = "true" }
            for (key, value) in diagnostics.networkChecks { support["network.\(key)"] = value }
            // Only export the resolver's fixed categories, not host names or IPs.
            for (key, value) in dnsStatus { support["dns.\(key)"] = value }
            if !diagnostics.chimeTransport.isEmpty { support["chimeTransport"] = diagnostics.chimeTransport.joined(separator: "; ") }
            if diagnostics.qrConsumed { support["qrDeliveredToGame"] = "true" }
            for (key, value) in diagnostics.frameTiming { support["frameTiming.\(key)"] = value }
            for (key, value) in diagnostics.daemonStatus { support["daemon.\(key)"] = value }
            let state = exitCode != nil || (outcome != nil && !running && launchFailed) ? "failed"
                : outcome != nil && !running ? "finished" : stage.map { String(describing: $0) } ?? "running"
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                String(decoding: data, as: UTF8.self).withCString { nativePublishReport($0) }
                try? data.write(to: launch.session.appendingPathComponent("runtime-result.json"), options: .atomic)
            }
            return (state, support)
        }.value
        SupportLogs.shared.record(.game, state, details: support, updating: true)
    }

    func startProbe(x64: Bool, chain: Bool = false, memory: Bool = false) async {
        await runProbe(x64: x64, chain: chain, graphics: false, memory: memory)
    }

    func startGraphicsProbe() async {
        surfaceSize = CGSize(width: 960, height: 540)
        presenting = true
        for _ in 0..<100 where !nativeWineHasLayer() {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard nativeWineHasLayer() else { status = "Could not create the Metal surface."; return }
        await runProbe(x64: true, chain: false, graphics: true)
    }

    private func runProbe(x64: Bool, chain: Bool, graphics: Bool, memory: Bool = false) async {
        guard !attempted else { status = "Relaunch the app before trying another probe."; return }
        guard linked && poolReady else { status = "The Windows runtime or executable memory pool is not ready."; return }
        attempted = true
        starting = true
        let previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            starting = false
            UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let prefix = documents.appendingPathComponent("RuntimePrefix", isDirectory: true)
        do {
            let arch = x64 ? "x86_64" : "aarch64"
            let name = graphics ? "windows-graphics" : chain ? "windows-chain" : "windows-probe"
            let kind = memory ? "windows-memory-\(arch)" : graphics ? "windows-d3d11" : chain ? "windows-chain-\(arch)" : "windows-\(arch)"
            let successText = graphics ? "AIRMAIDX_D3D11_PROBE_PASS:600" : chain ? "AIRMAIDX_CHAIN_PROBE_PASS" : "AIRMAIDX_WINDOWS_PROBE_PASS"
            guard let source = Bundle.main.url(forResource: "\(name)-\(arch)", withExtension: "exe", subdirectory: "RuntimeProbes") else {
                throw NSError(domain: "AirmaiDX", code: 1, userInfo: [NSLocalizedDescriptionKey: "The Windows probe is missing."])
            }
            let drive = prefix.appendingPathComponent("drive_c", isDirectory: true)
            try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
            let destination = drive.appendingPathComponent(source.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: source, to: destination)
            if memory {
                guard let dll = Bundle.main.url(forResource: "windows-tls-x86_64", withExtension: "dll", subdirectory: "RuntimeProbes") else {
                    throw NSError(domain: "AirmaiDX", code: 2, userInfo: [NSLocalizedDescriptionKey: "The DLL loading probe is missing."])
                }
                let target = drive.appendingPathComponent(dll.lastPathComponent)
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                try FileManager.default.copyItem(at: dll, to: target)
            }
            let marker = drive.appendingPathComponent(graphics ? "airmai-graphics-success.txt" : chain ? "airmai-chain-success.txt" : "airmai-probe-success.txt")
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            status = "Starting the Windows \(x64 ? "x86-64" : "ARM64") probe…"
            let executable = "C:\\\(source.lastPathComponent)"
            let result = await Task.detached(priority: .userInitiated) {
                prefix.path.withCString { p in executable.withCString { e in
                    (memory ? "memory" : "").withCString { a in "C:\\".withCString { w in nativeWineStart(p, e, a, w, graphics ? 960 : 1080, graphics ? 540 : 1920) } }
                } }
            }.value
            guard result == 0 else {
                status = "Windows start failed (\(result)); see AirmaiDX/madeira-log.txt."
                return
            }
            for _ in 0..<600 {
                try await Task.sleep(for: .milliseconds(500))
                updateRenderingState()
                nativeUpdateDebugLog()
                if !running {
                    let exit = nativeWineExitCode()
                    let markerText = try? String(contentsOf: marker, encoding: .utf8)
                    let passed = exit == 42 && markerText?.contains(successText) == true
                    status = passed ? "Windows \(x64 ? "x86-64" : "ARM64") probe passed: exit 42 and the marker was written." : "Probe finished: exit \(exit), \(markerText == nil ? "marker missing" : "marker present")."
                    let evidence: [String: Any] = ["kind": kind, "passed": passed, "frames": frames,
                        "exitCode": exit, "marker": markerText ?? "", "time": ISO8601DateFormatter().string(from: Date())]
                    let data = try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                    String(decoding: data, as: UTF8.self).withCString { nativePublishReport($0) }
                    try data.write(to: documents.appendingPathComponent("windows-probe-result.json"), options: .atomic)
                    return
                }
            }
            status = "Windows probe timed out."
        } catch {
            status = error.localizedDescription
        }
    }
}

struct WineMetalSurface: UIViewRepresentable {
    var size = CGSize(width: 1080, height: 1920)
    var cropToPlayfield = false
    var touchActive = false
    var touchAssist = false
    var navigationTouch = false
    var touchRadiusScale: Double = 1.25
    var outerRingExtension: Double = 0.10
    var onTouch: (UInt64) -> Void = { _ in }
    var onRelease: () -> Void = {}

    func makeUIView(context: Context) -> WineDisplayView { WineDisplayView() }

    func updateUIView(_ view: WineDisplayView, context: Context) {
        view.onTouch = onTouch
        view.onRelease = onRelease
        view.setTouchActive(touchActive, assist: touchAssist, radiusScale: touchRadiusScale, outerExtension: outerRingExtension)
        view.setNavigationTouch(navigationTouch)
        view.configure(renderSize: size, cropToPlayfield: cropToPlayfield)
    }
}

/// Resize the viewport with the window, keeping the same Metal layer and
/// guest drawable dimensions when rotating or switching the active Duo screen.
final class WineDisplayView: UIView {
    private let viewport = UIView()
    private let surface = UIView()
    private let touchGuide = CAShapeLayer()
    private var renderSize: CGSize = .zero
    private var cropToPlayfield = false
    var gameLayerHost: CALayer { surface.layer }
    var gameRenderSize: CGSize { renderSize }
    private var playfield = HDDDisplayLayout(bounds: .zero, renderSize: .zero, playfieldOnly: false)
    private var contacts: [ObjectIdentifier: UInt64] = [:]
    private var blockedTouches: Set<ObjectIdentifier> = []
    private var positions: [ObjectIdentifier: (point: CGPoint, time: TimeInterval)] = [:]
    private var radiusScale: CGFloat = 1.25
    private var outerExtension: CGFloat = 0.10
    private var rings: [ObjectIdentifier: CAShapeLayer] = [:]
    private var availableRings: [CAShapeLayer] = []
    private var assist = false
    private var ringPath: CGPath?
    private var ringBounds: CGRect = .zero
    private var touchActive = false
    private var navigationTouch = false
    private var contactMask: UInt64 = 0
    var onTouch: (UInt64) -> Void = { _ in }
    var onRelease: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        viewport.isUserInteractionEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(releaseTouches),
            name: UIApplication.willResignActiveNotification, object: nil)
        viewport.clipsToBounds = true
        addSubview(viewport)
        viewport.addSubview(surface)
        touchGuide.fillColor = UIColor.white.withAlphaComponent(0.06).cgColor
        touchGuide.strokeColor = UIColor.white.withAlphaComponent(0.40).cgColor
        touchGuide.lineWidth = 1
        touchGuide.isHidden = true
        layer.addSublayer(touchGuide)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(renderSize: CGSize, cropToPlayfield: Bool) {
        guard self.renderSize != renderSize || self.cropToPlayfield != cropToPlayfield else { return }
        self.renderSize = renderSize
        self.cropToPlayfield = cropToPlayfield
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setNeedsLayout()
        } else {
            releaseTouches()
            WineDisplayRouter.shared.removeLocal(self)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = HDDDisplayLayout(bounds: bounds, renderSize: renderSize,
                                      playfieldOnly: cropToPlayfield)
        if playfield != layout {
            releaseTouches()
            playfield = layout
            updateRingGeometry()
        }
        guard !layout.viewport.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewport.frame = layout.viewport
        surface.frame = layout.frame
        if !touchGuide.isHidden { layoutTouchGuide() }
        if window != nil { WineDisplayRouter.shared.updateLocal(self) }
        CATransaction.commit()
    }

    func showsTouchGuide(_ show: Bool) {
        guard touchGuide.isHidden == show else { return }
        touchGuide.isHidden = !show
        if show { layoutTouchGuide() }
    }

    private func layoutTouchGuide() {
        let field = playfield.frame.offsetBy(dx: playfield.viewport.minX, dy: playfield.viewport.minY)
        let side = min(field.width, field.height)
        let radius = side * MaimaiTouchMesh.fieldRadiusScale
        let center = CGPoint(x: field.midX, y: field.maxY - side / 2)
        let outline = CGMutablePath()
        outline.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                     width: radius * 2, height: radius * 2))
        for button in 0..<8 {
            let angle = (CGFloat(button) - 1.5) * .pi / 4
            let x = center.x + cos(angle) * radius * 1.105
            let y = center.y + sin(angle) * radius * 1.105
            let dot = radius * 0.055
            outline.addEllipse(in: CGRect(x: x - dot, y: y - dot, width: dot * 2, height: dot * 2))
        }
        touchGuide.frame = bounds
        touchGuide.path = outline
    }

    func setTouchActive(_ active: Bool, assist: Bool, radiusScale: Double, outerExtension: Double) {
        let scale = radiusScale.isFinite ? CGFloat(min(2.5, max(0.5, radiusScale))) : 1.25
        let expansion = outerExtension.isFinite ? CGFloat(min(0.3, max(0, outerExtension))) : 0.10
        guard active != touchActive || assist != self.assist || scale != self.radiusScale || expansion != self.outerExtension else { return }
        if touchActive { releaseTouches() }
        touchActive = active
        self.assist = assist
        self.radiusScale = scale
        self.outerExtension = expansion
        updateRingGeometry()
    }

    func setNavigationTouch(_ navigation: Bool) {
        guard navigation != navigationTouch else { return }
        blockedTouches.formUnion(positions.keys)
        releaseTouches()
        navigationTouch = navigation
        updateRingGeometry()
    }

    private func updateRingGeometry() {
        let r = navigationTouch ? min(8, max(3, playfield.viewport.width * 0.012))
            : MobilePlayfield.assistRadius(layout: playfield) * radiusScale
        ringBounds = CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r)
        ringPath = CGPath(ellipseIn: ringBounds, transform: nil)
    }

    @objc private func releaseTouches() {
        contacts.removeAll(keepingCapacity: true)
        positions.removeAll(keepingCapacity: true)
        for ring in rings.values { recycle(ring) }
        rings.removeAll(keepingCapacity: true)
        contactMask = 0
        onRelease()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { blockedTouches.remove(ObjectIdentifier(touch)) }
        update(touches, event: event)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, event: event) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        update(touches, event: event)
        for touch in touches {
            let id = ObjectIdentifier(touch)
            blockedTouches.remove(id)
            contacts.removeValue(forKey: id)
            positions.removeValue(forKey: id)
            if let ring = rings.removeValue(forKey: id) { recycle(ring) }
        }
        reportContacts()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        blockedTouches.removeAll(keepingCapacity: true)
        releaseTouches()
    }

    private func update(_ touches: Set<UITouch>, event: UIEvent?) {
        guard touchActive, UIApplication.shared.applicationState == .active else { return }
        let radius = assist ? MobilePlayfield.assistRadius(layout: playfield) * radiusScale : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard !blockedTouches.contains(id) else { continue }
            let point = touch.location(in: self)
            if navigationTouch {
                let previous = contacts[id].flatMap { $0 == 0 ? nil : $0.trailingZeroBitCount }
                let bit = MobilePlayfield.navigationInputBit(at: point, layout: playfield, keeping: previous)
                contacts[id] = bit.map { UInt64(1) << $0 } ?? 0
                positions[id] = (point, touch.timestamp)
                if assist && MobilePlayfield.canShowAssist(at: point, layout: playfield) { showRing(for: id, at: point) }
                else if let ring = rings.removeValue(forKey: id) { recycle(ring) }
                continue
            }
            var swept: UInt64 = 0
            // Never bridge two fingers, a new gesture, or an event gap caused
            // by a stall. Historical UIKit samples preserve fast slide paths.
            for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                let location = sample.location(in: self)
                if let previous = positions[id], sample.timestamp >= previous.time,
                   sample.timestamp - previous.time <= 0.12 {
                    swept |= MobilePlayfield.sweptInputMask(from: previous.point, to: location,
                        layout: playfield, radius: radius, outerExtension: outerExtension)
                }
                positions[id] = (location, sample.timestamp)
            }
            let current = MobilePlayfield.inputMask(at: point, layout: playfield, radius: radius, outerExtension: outerExtension)
            positions[id] = (point, touch.timestamp)
            contacts[id] = current | swept
            // The IO packet's per-sensor edge counters preserve these path
            // pulses even when the guest reads after the final held snapshot.
            reportContacts()
            contacts[id] = current
            if radius > 0 && MobilePlayfield.canShowAssist(at: point, layout: playfield) {
                showRing(for: id, at: point)
            } else if let ring = rings.removeValue(forKey: id) { recycle(ring) }
        }
        CATransaction.commit()
        reportContacts()
    }

    private func showRing(for id: ObjectIdentifier, at point: CGPoint) {
        let ring: CAShapeLayer
        if let current = rings[id] {
            ring = current
        } else {
            ring = availableRings.popLast() ?? CAShapeLayer()
            ring.fillColor = UIColor.white.withAlphaComponent(0.22).cgColor
            ring.strokeColor = UIColor.white.withAlphaComponent(0.58).cgColor
            ring.lineWidth = 1.5
            ring.bounds = ringBounds
            ring.path = ringPath
            ring.contentsScale = traitCollection.displayScale
            viewport.layer.addSublayer(ring)
            rings[id] = ring
        }
        ring.position = CGPoint(x: point.x - playfield.viewport.minX, y: point.y - playfield.viewport.minY)
    }

    private func recycle(_ ring: CAShapeLayer) {
        ring.removeFromSuperlayer()
        if availableRings.count < 8 { availableRings.append(ring) }
    }

    private func reportContacts() {
        let next = contacts.values.reduce(UInt64(0), |)
        guard contactMask != next else { return }
        contactMask = next
        onTouch(next)
    }
}

private struct HDDSessionDiagnostics: Sendable {
    var launcher = ""
    var exitCode: Int32 = 0
    var footprint: UInt64 = 0
    var headroom: UInt64 = 0
    var peakFootprint: UInt64 = 0
    var minimumHeadroom: UInt64?
    var markers: Set<String> = []
    var sawFEXSIGBUS = false
    var addressSpaceExhausted = false
    var compactFEXArena = false
    var networkChecks: [String: String] = [:]
    var chimeTransport: [String] = []
    var qrConsumed = false
    var frameTiming: [String: String] = [:]
    var daemonStatus: [String: String] = [:]
    var inputContext = "unknown"
}

/// Awaiting a single poll keeps I/O off the UI thread and prevents a backlog
/// even when the game is loading assets or the storage is busy.
private actor HDDSessionMonitor {
    private let launch: PreparedHDDLaunch
    private let launcherLog: URL
    private let ioDirectory: URL
    private let wineLog = URL.documentsDirectory.appendingPathComponent("madeira-log.txt")
    private var launcherSize: UInt64?
    private var peakFootprint: UInt64 = 0
    private var minimumHeadroom: UInt64?
    private var launcher = ""
    private var selectReady = false
    private var previous: HDDLaunchOutcome?
    private let clock = ContinuousClock()
    private var nextReport: ContinuousClock.Instant?
    private var startupSnapshot: ContinuousClock.Instant?
    private var tookStartupSnapshot = false
    private var sawFEXSIGBUS = false
    private var addressSpaceExhausted = false
    private var compactFEXArena = false

    struct Sample: Sendable {
        let frames: UInt64
        let running: Bool
        let exitCode: Int32
        let outcome: HDDLaunchOutcome
        let selectReady: Bool
        let navigationTouch: Bool
        let cardTicket: UInt64?
        let qrTicket: UInt64?
        let diagnostics: HDDSessionDiagnostics?
    }

    init(launch: PreparedHDDLaunch, launcherLog: URL) {
        self.launch = launch
        self.launcherLog = launcherLog
        self.ioDirectory = launch.session.appendingPathComponent("MobileIO")
    }

    func poll(stage: HDDLaunchStage, readCard: Bool, readQR: Bool) -> Sample {
        let now = clock.now
        let running = nativeWineRunning() != 0
        let frames = nativeWineFrameCount()
        let exitCode = running ? 0 : nativeWineExitCode()
        let footprint = nativePhysicalFootprint(), headroom = nativeMemoryHeadroom()
        peakFootprint = max(peakFootprint, footprint)
        if footprint > 0 { minimumHeadroom = min(minimumHeadroom ?? headroom, headroom) }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: launcherLog.path),
           let size = (attributes[.size] as? NSNumber)?.uint64Value, size != launcherSize,
           let text = Self.readText(launcherLog, limit: 64 * 1024) {
            launcher = text
            launcherSize = size
        }
        let outcome = HDDLaunchOutcome(previous: stage, launcherLog: launcher, frames: frames)
        if !selectReady { selectReady = MobileGameIO.ready("select-ready", in: ioDirectory) }
        let cardTicket = running && readCard && frames > 0 ? MobileGameIO.readCardTicket(in: ioDirectory) : nil
        let qrTicket = running && readQR && frames > 0 ? MobileGameIO.readTicket(named: "qr-page", in: ioDirectory) : nil
        let context = Self.readText(ioDirectory.appendingPathComponent("input-context"), limit: 32)
        let inputContext = context == "navigation" || context == "gameplay" ? context! : "unknown"
        let navigationTouch = running && inputContext == "navigation"
        if startupSnapshot == nil { startupSnapshot = now.advanced(by: .milliseconds(2500)) }
        if !tookStartupSnapshot, !running || startupSnapshot.map({ now >= $0 }) == true {
            tookStartupSnapshot = true
            snapshotWineLog("wine-startup.log", fromStart: true)
        }
        var diagnostics: HDDSessionDiagnostics?
        if !running || previous != outcome || (nextReport.map { now >= $0 } ?? true) {
            nextReport = now.advanced(by: .seconds(frames == 0 ? 2 : 10))
            var report = HDDSessionDiagnostics(launcher: launcher, exitCode: exitCode,
                                               footprint: footprint, headroom: headroom, peakFootprint: peakFootprint,
                                               minimumHeadroom: minimumHeadroom)
            report.inputContext = inputContext
            nativeUpdateDebugLog()
            snapshotWineLog("wine-tail.log", fromStart: false, final: !running)
            report.sawFEXSIGBUS = sawFEXSIGBUS
            report.addressSpaceExhausted = addressSpaceExhausted
            report.compactFEXArena = compactFEXArena
            for name in ["touch-ready", "buttons-ready", "reader-initialized", "reader-ready", "card-prompt-ready", "qr-ready"] where MobileGameIO.ready(name, in: ioDirectory) {
                report.markers.insert(name)
            }
            if readQR {
                report.qrConsumed = (MobileGameIO.readTicket(named: "qr-consumed", in: ioDirectory) ?? 0) > 0
                if let text = Self.readText(ioDirectory.appendingPathComponent("chime-transport.log"), limit: 16 * 1024) {
                    report.chimeTransport = text.split(separator: "\n").suffix(8).compactMap { line in
                        let parts = line.split(separator: " ")
                        guard parts.count == 3, ["all", "allnet"].contains(parts[0]),
                              ["dns", "tcp", "proxy", "tls", "http", "response",
                               "http-qr-check", "http-account-check", "http-login"].contains(parts[1]),
                              let status = UInt32(parts[2]) else { return nil }
                        return "\(parts[0]) \(parts[1]) \(status)"
                    }
                }
            }
            if let network = Self.readText(ioDirectory.appendingPathComponent("network-state"), limit: 4096) {
                report.networkChecks = HDDUserDiagnostics.networkChecks(network)
            }
            if let daemon = Self.readText(ioDirectory.appendingPathComponent("daemon-state"), limit: 512) {
                report.daemonStatus = HDDUserDiagnostics.daemonChecks(daemon)
            }
            if let timing = Self.readText(ioDirectory.appendingPathComponent("frame-timing"), limit: 512) {
                for field in timing.split(separator: ";") {
                    let parts = field.split(separator: "=", maxSplits: 1)
                    if parts.count == 2, ["samples", "over50ms", "over100ms", "over1000ms", "maxMs", "gc0", "gc1", "gc2"].contains(String(parts[0])),
                       let value = UInt64(parts[1]) {
                        report.frameTiming[String(parts[0])] = String(value)
                    }
                }
            }
            diagnostics = report
        }
        previous = outcome
        return Sample(frames: frames, running: running, exitCode: exitCode, outcome: outcome,
                      selectReady: selectReady, navigationTouch: navigationTouch,
                      cardTicket: cardTicket, qrTicket: qrTicket, diagnostics: diagnostics)
    }

    private static func readText(_ file: URL, limit: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func snapshotWineLog(_ name: String, fromStart: Bool, final: Bool = false) {
        guard let input = try? FileHandle(forReadingFrom: wineLog) else { return }
        defer { try? input.close() }
        // The last 64 KiB can be entirely shutdown noise after an allocation fault.
        let limit = (fromStart ? 512 : final ? 256 : 64) * 1024
        guard let end = try? input.seekToEnd() else { return }
        let offset = fromStart ? 0 : end - min(end, UInt64(limit))
        guard (try? input.seek(toOffset: offset)) != nil, let data = try? input.read(upToCount: limit) else { return }
        try? data.write(to: launch.session.appendingPathComponent(name), options: .atomic)
        if !sawFEXSIGBUS {
            sawFEXSIGBUS = data.range(of: Data("Unhandled JIT SIGBUS".utf8)) != nil
        }
        if !addressSpaceExhausted {
            addressSpaceExhausted = HDDUserDiagnostics.sawRepeatedAddressSpaceExhaustion(in: data)
        }
        if !compactFEXArena {
            compactFEXArena = data.range(of: Data("[airmai-va] compact FEX arena reserved 3072 MiB".utf8)) != nil
        }
    }
}
