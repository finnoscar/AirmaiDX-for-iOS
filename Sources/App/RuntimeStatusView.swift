import SwiftUI
import UIKit
import AirmaiDXRuntimeCore

struct RuntimeStatusView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var jit: LocalJITController
    @EnvironmentObject private var runtime: WineRuntimeController
    @Environment(\.openURL) private var openURL
    @State private var showingJITSetup = false

    var body: some View {
        Form {
            Section("开始游玩") {
                Label("解压你自己的 HDD。在「文件」里选择同时包含 Package 和 AMFS 的外层文件夹。", systemImage: "1.circle")
                Label("点「启动 HDD」。缺少 KeyChip 或服务器地址时，按提示补齐当前 HDD 的联网配置。", systemImage: "2.circle")
                Label("按提示准备 JIT，然后等待游戏自检。", systemImage: "3.circle")
            }
            Section("遇到问题") {
                DisclosureGroup("导入失败或缺少文件") {
                    Text("确认文件已下载到本机并解压。若提示缺少 AMFS，返回上一级，选中同时包含它和游戏文件的文件夹。导入会创建应用内副本。")
                }
                DisclosureGroup("黑屏、自检卡住或闪退") {
                    Text("自检仍在推进时请保持 App 在前台。若画面停止推进或退出，回到 AirmaiDX 导出诊断日志；无需先删除或重新导入。")
                }
                DisclosureGroup("游戏显示断网或刷卡无响应") {
                    Text("在「机台配置」检查当前 HDD 的 KeyChip 和服务器地址。游戏自检通过后，再尝试刷卡或扫码。")
                }
            }
            Section("诊断日志") {
                SupportExportButton()
                Text("报告包含导入和启动阶段、退出码及网络检查结果。不会包含游戏文件、配置原文、机台 ID、卡号或配对资料。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("JIT 设置") {
                Button("JIT 设置") {
                    showingJITSetup = true
                }
                .disabled(jit.busy || runtime.running || runtime.starting)
                DisclosureGroup("高级启动设置") {
                    Picker("JIT 准备方式", selection: $model.configuration.jit.method) {
                        ForEach(JITMethod.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .disabled(jit.busy || runtime.running || runtime.starting)
                    .onChange(of: model.configuration.jit.method) { model.saveRuntimePreferences() }
                    Text(jit.launchRequirement(using: model.configuration.jit.method))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("语言") {
                Button("在系统设置中更改语言", systemImage: "globe") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                Text("在 AirmaiDX 的系统设置中选择简体中文、英语或日语。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("帮助与诊断")
        .sheet(isPresented: $showingJITSetup) { DeviceJITSetupView() }
    }
}

struct SupportExportButton: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: {
            Label("导出诊断日志", systemImage: "square.and.arrow.up")
        }
        .supportExport(isPresented: $isPresented)
    }
}

extension View {
    func supportExport(isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) { SupportExportSheet() }
    }
}

private struct SupportExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let url {
                        ShareLink(item: url) {
                            Label("分享或存储到文件", systemImage: "square.and.arrow.up")
                        }
                    } else if failed {
                        Text("请确认设备有可用存储空间，然后重试。")
                        Button("重试", action: generate)
                    } else {
                        ProgressView("正在生成报告…")
                    }
                } footer: {
                    Text("报告不会包含游戏文件、机台 ID、卡号或配对资料。你可以先保存并查看，再决定是否分享。")
                }
            }
            .navigationTitle("导出诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task { generate() }
        }
        .presentationDetents([.medium, .large])
    }

    private func generate() {
        do { url = try SupportLogs.shared.prepareExport(); failed = false }
        catch { failed = true }
    }
}

extension JITMethod {
    var displayName: LocalizedStringResource {
        switch self {
        case .builtIn: "自动准备"
        case .stikDebug: "外部调试工具"
        case .waitForDebugger: "Mac 调试器"
        }
    }
}
