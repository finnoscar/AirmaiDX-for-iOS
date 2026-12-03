import SwiftUI
import UniformTypeIdentifiers

enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case library
    case machine
    case display
    case input
    case phoneReader
    case mods
    case music
    case diagnostics

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .library: "游戏库"
        case .machine: "机台配置"
        case .display: "显示与性能"
        case .input: "输入与手台"
        case .phoneReader: "iPhone 读卡器"
        case .mods: "模组"
        case .music: "谱面管理"
        case .diagnostics: "帮助与诊断"
        }
    }

    var tabTitle: LocalizedStringResource {
        switch self {
        case .machine: "机台"
        case .phoneReader: "读卡器"
        case .input: "输入"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .library: "square.stack.3d.up"
        case .machine: "gamecontroller"
        case .display: "display"
        case .input: "hand.tap"
        case .phoneReader: "iphone.radiowaves.left.and.right"
        case .mods: "puzzlepiece.extension"
        case .music: "music.note.list"
        case .diagnostics: "stethoscope"
        }
    }
}

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var jit: LocalJITController
    @EnvironmentObject private var runtime: WineRuntimeController
    @AppStorage("didOfferLocalDevVPN") private var didOfferLocalDevVPN = false
    @State private var selection: AppSection? = .library
    @State private var showingVPNDownload = false
    @State private var showingHDDPicker = false

    private var canManageHDD: Bool {
        !model.managingHDD && !runtime.running && !runtime.starting && !jit.busy
    }

    var body: some View {
        ZStack {
            if horizontalSizeClass == .regular {
                iPadLayout
            } else {
                iPhoneLayout
            }
        }
        .tint(.cyan)
        .fileImporter(isPresented: $showingHDDPicker, allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            model.handleHDDSelection(result, canImport: canManageHDD)
        } onCancellation: {
            model.cancelHDDSelection()
        }
        .localDevVPNDownloadPrompt(isPresented: $showingVPNDownload)
        .onChange(of: scenePhase, initial: true) {
            #if !targetEnvironment(simulator)
            guard scenePhase == .active, !JITLocalTunnel.isBundled, !jit.hasPairing, !runtime.poolReady,
                  !didOfferLocalDevVPN, !ExternalJITVPN.isInstalled else { return }
            #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            guard environment["AIRMAI_PROBE_MODE"] == nil, environment["AIRMAI_WINDOWS_PROBE"] == nil else { return }
            #endif
            didOfferLocalDevVPN = true
            showingVPNDownload = true
            #endif
        }
    }

    private func chooseHDD() {
        guard canManageHDD, !showingHDDPicker else { return }
        model.beginHDDSelection()
        showingHDDPicker = true
    }

    private var iPadLayout: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("运行") {
                    sidebarRow(.library)
                }
                Section("设备") {
                    sidebarRow(.machine)
                    sidebarRow(.display)
                    sidebarRow(.input)
                    sidebarRow(.phoneReader)
                }
                Section("内容") {
                    sidebarRow(.music)
                    sidebarRow(.mods)
                }
                Section("支持") {
                    sidebarRow(.diagnostics)
                }
            }
            .navigationTitle("AirmaiDX")
            .listStyle(.sidebar)
        } detail: {
            NavigationStack { destination(selection ?? .library) }
        }
    }

    private var iPhoneLayout: some View {
        TabView {
            NavigationStack { LibraryView(canManage: canManageHDD, chooseHDD: chooseHDD) }
                .tabItem { Label(AppSection.library.tabTitle, systemImage: AppSection.library.symbol) }
            NavigationStack { ConfigurationView(focus: .machine) }
                .tabItem { Label(AppSection.machine.tabTitle, systemImage: AppSection.machine.symbol) }
            NavigationStack { PhoneReaderView() }
                .tabItem { Label(AppSection.phoneReader.tabTitle, systemImage: AppSection.phoneReader.symbol) }
            NavigationStack { InputView() }
                .tabItem { Label(AppSection.input.tabTitle, systemImage: AppSection.input.symbol) }
            NavigationStack { MoreView() }
                .tabItem { Label("更多", systemImage: "ellipsis.circle") }
        }
    }

    @ViewBuilder
    private func sidebarRow(_ section: AppSection) -> some View {
        Label(section.title, systemImage: section.symbol).tag(section)
    }

    @ViewBuilder
    private func destination(_ section: AppSection) -> some View {
        switch section {
        case .library: LibraryView(canManage: canManageHDD, chooseHDD: chooseHDD)
        case .machine: ConfigurationView(focus: .machine)
        case .display: ConfigurationView(focus: .display)
        case .input: InputView()
        case .phoneReader: PhoneReaderView()
        case .mods: ConfigurationView(focus: .mods)
        case .music: MusicLibraryView()
        case .diagnostics: RuntimeStatusView()
        }
    }
}

private struct MoreView: View {
    var body: some View {
        List {
            Section("设备") {
                NavigationLink(value: AppSection.display) { Label(AppSection.display.title, systemImage: AppSection.display.symbol) }
            }
            Section("内容") {
                NavigationLink(value: AppSection.music) { Label(AppSection.music.title, systemImage: AppSection.music.symbol) }
                NavigationLink(value: AppSection.mods) { Label(AppSection.mods.title, systemImage: AppSection.mods.symbol) }
            }
            Section("支持") {
                NavigationLink(value: AppSection.diagnostics) { Label(AppSection.diagnostics.title, systemImage: AppSection.diagnostics.symbol) }
            }
        }
        .navigationTitle("更多")
        .navigationDestination(for: AppSection.self) { section in
            switch section {
            case .machine: ConfigurationView(focus: .machine)
            case .display: ConfigurationView(focus: .display)
            case .mods: ConfigurationView(focus: .mods)
            case .music: MusicLibraryView()
            case .diagnostics: RuntimeStatusView()
            default: EmptyView()
            }
        }
    }
}

