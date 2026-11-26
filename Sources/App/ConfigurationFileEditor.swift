import SwiftUI
import AirmaiDXRuntimeCore

struct RawConfigurationEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    let name: String
    @State private var graphical = true
    @State private var draft = ""
    @State private var saved = ""
    @State private var hddID: UUID?
    @State private var document = SettingsDocument(text: "")
    @State private var sections: [SettingsDocument.Section] = []
    @State private var json: JSONSettingsDocument?
    @State private var jsonFields: [JSONSettingsDocument.Field] = []
    @State private var fieldEdits: [String: String] = [:]
    @State private var invalidFields: Set<String> = []
    @State private var parseError: String?
    @State private var failure: String?
    @State private var search = ""
    @State private var modFilter = "all"
    @State private var discarding = false
    @State private var didSave = false

    private var isJSON: Bool { name.hasSuffix(".json") }
    private var isMod: Bool { name == "AquaMai.toml" }
    private var dirty: Bool { saved != draft || !invalidFields.isEmpty }
    private var filteredSections: [SettingsDocument.Section] {
        sections.filter { section in
            let stateMatches = !isMod || modFilter == "all" || ((modFilter == "on") == enabled(section))
            guard stateMatches else { return false }
            return search.isEmpty || ([section.name, section.help, sectionTitle(section)] + section.entries.flatMap {
                [$0.key, $0.value, $0.help, fieldTitle($0.key, section: section.name)]
            }).contains { $0.localizedStandardContains(search) }
        }
    }
    private var filteredJSON: [JSONSettingsDocument.Field] {
        jsonFields.filter { search.isEmpty || [$0.key, $0.group, $0.value, fieldTitle($0.key)].contains { $0.localizedStandardContains(search) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("编辑方式", selection: $graphical) {
                Text("图形编辑").tag(true)
                Text("原文").tag(false)
            }.pickerStyle(.segmented).padding()
            if graphical { graphicalEditor } else {
                TextEditor(text: $draft)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel(name).padding(8)
            }
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty)
        .searchable(text: $search, prompt: "搜索配置项或说明")
        .toolbar {
            if dirty {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { discarding = true } }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(didSave ? "已保存" : "保存", systemImage: didSave ? "checkmark.circle" : "checkmark") { save() }
                    .disabled(!dirty || !invalidFields.isEmpty || model.importedHDD?.id != hddID || model.managingHDD)
            }
        }
        .onAppear { load() }
        .onChange(of: model.importedHDD?.id) { _, _ in load() }
        .onChange(of: graphical) { _, _ in fieldEdits = [:]; invalidFields = []; parseDraft() }
        .onChange(of: draft) { _, _ in didSave = false; if !graphical { parseDraft() } }
        .confirmationDialog("放弃尚未保存的修改？", isPresented: $discarding, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
        .alert("未能保存", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var graphicalEditor: some View {
        Form {
            Section {
                Text("修改仅用于当前 HDD，下次启动时生效。启动器会自动适配路径与虚拟硬件参数。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let parseError {
                Section { Text(parseError).foregroundStyle(.red); Button("在原文中修正") { graphical = false } }
            } else if isJSON {
                if filteredJSON.isEmpty { ContentUnavailableView.search(text: search) }
                ForEach(filteredJSON) { field in jsonRow(field) }
            } else {
                if isMod {
                    Section {
                        Picker("显示模组", selection: $modFilter) {
                            Text("全部").tag("all"); Text("已启用").tag("on"); Text("已关闭").tag("off")
                        }.pickerStyle(.segmented)
                        Text("关闭自定义会使用该版本的模组默认值。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if filteredSections.isEmpty { ContentUnavailableView.search(text: search) }
                ForEach(filteredSections) { section in
                    Section {
                        if isMod && !ModHelp.shared.isAlwaysEnabled(section.name) {
                            Toggle("启用模组", isOn: Binding(get: { enabled(section) }, set: { value in
                                document.setSectionEnabled(section, enabled: value); updateINI()
                            }))
                        }
                        ForEach(section.entries.filter { !isMod || $0.key != "Disabled" }) { entry in
                            iniRow(entry, section: section)
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(sectionTitle(section))
                            if !section.name.isEmpty, sectionTitle(section) != section.name {
                                Text(verbatim: section.name).font(.caption.monospaced())
                            }
                        }.textCase(nil)
                    } footer: {
                        if let help = isMod ? ModHelp.shared.sectionHelp(section.name, locale: locale) : nil, !help.isEmpty { Text(help) }
                        else if !section.help.isEmpty { Text(verbatim: section.help) }
                    }
                }
            }
        }.scrollContentBackground(.hidden)
    }

    private func iniRow(_ entry: SettingsDocument.Entry, section: SettingsDocument.Section) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if isMod || entry.commented {
                Toggle("自定义此项", isOn: Binding(get: { !entry.commented }, set: { custom in
                    document.set(entry, value: entry.value, active: custom); updateINI()
                })).font(.caption).disabled(isMod && !enabled(section))
            }
            Group {
                if entry.isBoolean {
                    Toggle(isOn: Binding(get: { entry.boolValue }, set: { value in
                        let numeric = ["0", "1"].contains(entry.value)
                        document.set(entry, value: numeric ? (value ? "1" : "0") : (value ? "true" : "false"), active: !entry.commented)
                        updateINI()
                    })) { fieldLabel(entry.key, section: section.name) }
                } else {
                    fieldLabel(entry.key, section: section.name)
                    if entry.value.hasPrefix("\"\"\"") || entry.value.hasPrefix("'''") || entry.value.hasPrefix("[") || entry.value.hasPrefix("{") {
                        Text(verbatim: entry.value).font(.caption.monospaced()).lineLimit(3)
                        Button("在原文中编辑") { graphical = false }
                    } else {
                        TextField(entry.key, text: Binding(get: { displayValue(entry) }, set: { value in
                            guard !value.contains("\n"), !value.contains("\r") else { return }
                            var stored = value
                            if entry.value.hasPrefix("\"") || (document.isTOML && entry.value.hasPrefix("'")) {
                                // TOML basic strings and JSON share these scalar escapes.
                                if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) {
                                    stored = String(decoding: data, as: UTF8.self)
                                }
                            }
                            document.set(entry, value: stored, active: !entry.commented); updateINI()
                        }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
            }.disabled(entry.commented || (isMod && !enabled(section)))
            let help = isMod ? ModHelp.shared.fieldHelp(entry.key, in: section.name, locale: locale) : nil
            if let help, !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary) }
            else if !entry.help.isEmpty { Text(verbatim: entry.help).font(.caption).foregroundStyle(.secondary) }
        }.padding(.vertical, 3)
    }

    private func jsonRow(_ field: JSONSettingsDocument.Field) -> some View {
        Section {
            if field.kind == .boolean {
                Toggle(isOn: Binding(get: { field.value == "1" || field.value == "true" }, set: { setJSON(field, value: $0 ? "true" : "false") })) {
                    fieldLabel(field.key)
                }
            } else if field.kind == .null {
                LabeledContent { Text(verbatim: "null").foregroundStyle(.secondary) } label: { fieldLabel(field.key) }
            } else {
                fieldLabel(field.key)
                TextField(field.key, text: Binding(get: { fieldEdits[field.id] ?? field.value }, set: { value in
                    fieldEdits[field.id] = value; setJSON(field, value: value)
                }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(field.kind == .number ? .numbersAndPunctuation : .default)
                if invalidFields.contains(field.id) { Text("请输入有效数字。").font(.caption).foregroundStyle(.red) }
            }
        } header: { if !field.group.isEmpty { Text(verbatim: field.group).textCase(nil) } }
    }

    private func fieldLabel(_ key: String, section: String = "") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            let title = fieldTitle(key, section: section)
            Text(title)
            if title != key { Text(verbatim: key).font(.caption.monospaced()).foregroundStyle(.secondary) }
        }
    }
    private func sectionTitle(_ section: SettingsDocument.Section) -> String {
        if section.name.isEmpty { return String(localized: "通用", locale: locale) }
        return (isMod ? ModHelp.shared.sectionTitle(section.name, locale: locale) : nil) ?? ConfigurationFieldNames.title(section.name, locale: locale)
    }
    private func fieldTitle(_ key: String, section: String = "") -> String {
        (isMod ? ModHelp.shared.fieldTitle(key, in: section, locale: locale) : nil) ?? ConfigurationFieldNames.title(key, locale: locale)
    }
    private func enabled(_ section: SettingsDocument.Section) -> Bool {
        ModHelp.shared.isAlwaysEnabled(section.name) || (!section.commented && section.entries.last { $0.key == "Disabled" && !$0.commented }?.boolValue != true)
    }
    private func displayValue(_ entry: SettingsDocument.Entry) -> String {
        if entry.value.hasPrefix("\""), let data = entry.value.data(using: .utf8),
           let text = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String { return text }
        if document.isTOML, entry.value.hasPrefix("'"), entry.value.hasSuffix("'"), entry.value.count >= 2 { return String(entry.value.dropFirst().dropLast()) }
        return entry.displayValue
    }
    private func load() {
        hddID = model.importedHDD?.id; draft = model.rawConfigurations[name] ?? ""; saved = draft
        fieldEdits = [:]; invalidFields = []; search = ""; didSave = false; parseDraft()
    }
    private func parseDraft() {
        parseError = nil
        if isJSON {
            do { json = try JSONSettingsDocument(text: draft); jsonFields = json?.fields ?? [] }
            catch { json = nil; jsonFields = []; parseError = error.localizedDescription }
        } else {
            document = SettingsDocument(text: draft, isTOML: name.hasSuffix(".toml")); sections = document.sections
        }
    }
    private func updateINI() { draft = document.text; sections = document.sections; didSave = false }
    private func setJSON(_ field: JSONSettingsDocument.Field, value: String) {
        do {
            try json?.set(field, value: value); draft = json?.text ?? draft; jsonFields = json?.fields ?? []
            invalidFields.remove(field.id); didSave = false
        } catch { invalidFields.insert(field.id) }
    }
    private func save() {
        guard model.importedHDD?.id == hddID else { return }
        if model.saveRawConfiguration(named: name, text: draft) { saved = draft; fieldEdits = [:]; didSave = true }
        else { failure = model.alertMessage; model.alertMessage = nil }
    }
}

private enum ConfigurationFieldNames {
    static func title(_ key: String, locale: Locale) -> String {
        let resource: LocalizedStringResource?
        switch key.lowercased() {
        case "dns": resource = "服务器地址"
        case "keychip": resource = "KeyChip"
        case "vfs": resource = "虚拟文件系统"
        case "audio": resource = "音频"
        case "graphics": resource = "画面"
        case "io4", "button": resource = "按键输入"
        case "aime", "aimeio": resource = "读卡器"
        case "led": resource = "灯光"
        case "default": resource = "默认服务器"
        case "aimedb": resource = "AimeDB 服务器"
        case "id", "serial": resource = "机台标识"
        case "enable", "enabled": resource = "启用"
        case "disabled": resource = "禁用"
        case "amfs": resource = "AMFS 目录"
        case "appdata": resource = "存档目录"
        case "option": resource = "资源包目录"
        case "windowed": resource = "窗口模式"
        case "fullscreen": resource = "全屏"
        case "width": resource = "宽度"
        case "height": resource = "高度"
        case "frameratelimit": resource = "帧率上限"
        case "vsync": resource = "垂直同步"
        case "dummytouchpanel": resource = "虚拟触摸面板"
        case "freeplay": resource = "免费游玩"
        case "port": resource = "端口"
        case "baud": resource = "波特率"
        case "subnet": resource = "子网"
        default: resource = nil
        }
        guard var resource else { return key }
        resource.locale = locale
        return String(localized: resource)
    }
}
