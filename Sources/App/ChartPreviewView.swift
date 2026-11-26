import SwiftUI
import AirmaiDXRuntimeCore

struct ChartPreviewRequest: Identifiable {
    let id = UUID()
    let title: String
    let chart: MA2Chart
}

/// The renderer, parser, slide geometry and playback clock are the Editor's
/// shared sources. Only this presentation shell belongs to AirmaiDX for iOS.
struct ChartPreviewView: View {
    let request: ChartPreviewRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var player = EditorChartPlayerModel()
    @StateObject private var answerSound = EditorPreviewHitSoundController()
    @State private var settings = SimaiPlaybackSettings()
    @State private var hiddenHeads: Set<Int> = []
    @State private var failure: String?
    @State private var audioPrepared = false
    private static let media = EditorPlaybackMedia()

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let chart = player.chart {
                    EditorPlaybackClockReader(clock: player.clock) { time in
                        SimaiChartRenderer(chart: chart, currentTime: time, settings: settings,
                            judgedEventIDs: [], resolvedHeadEventIDs: hiddenHeads,
                            headFeedbackByEventID: [:], judgementFeedback: [], pressedHoldEventIDs: [],
                            slideVisualProgress: [:], isGameplay: false)
                            .onChange(of: time) { _, value in
                                answerSound.update(currentTime: value, chart: chart, settings: settings, isPlaying: player.isPlaying)
                                if value >= player.duration, player.isPlaying { player.pause() }
                            }
                    }
                    .background(.black, in: RoundedRectangle(cornerRadius: 18))
                    .frame(maxWidth: 660, maxHeight: .infinity)
                    EditorPlaybackClockReader(clock: player.clock) { time in
                        VStack(spacing: 8) {
                            Slider(value: Binding(get: { time }, set: { player.seek(to: $0) }), in: 0...max(1, player.duration))
                                .accessibilityLabel("预览进度")
                            HStack {
                                Text(time, format: .number.precision(.fractionLength(1)))
                                Text("/\(player.duration.formatted(.number.precision(.fractionLength(1)))) s")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(player.isPlaying ? "暂停" : "播放", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                                    player.togglePlayback()
                                }.buttonStyle(.borderedProminent)
                            }.monospacedDigit()
                        }
                    }
                    HStack {
                        Text("流速")
                        Slider(value: $settings.noteSpeed, in: 1...10, step: 0.25).accessibilityLabel("流速")
                        Text(settings.noteSpeed, format: .number.precision(.fractionLength(2))).monospacedDigit()
                    }
                    Toggle("节拍提示音", isOn: $settings.answerSoundEnabled)
                    Text("预览使用 Airmai Editor 内核。ACB/AWB 游戏音频暂不解码。")
                        .font(.caption).foregroundStyle(.secondary)
                    if request.chart.slides.contains(where: \.connected) {
                        Text("连接 Slide 使用 Editor 的整链速度，暂不保留逐段变速。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !request.chart.warnings.isEmpty {
                        Text(request.chart.warnings.joined(separator: "\n")).font(.caption).foregroundStyle(.orange).lineLimit(3)
                    }
                } else if let failure {
                    ContentUnavailableView("谱面无法预览", systemImage: "exclamationmark.triangle", description: Text(failure))
                } else { ProgressView("正在解析谱面…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .padding(16)
            .background(RuntimeTheme.background.ignoresSafeArea())
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task(id: request.id) {
                settings.answerSoundEnabled = false
                let worker = Task.detached(priority: .userInitiated) {
                    try MA2EditorAdapter(ma2: request.chart, title: request.title)
                }
                do {
                    let preview = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    try Task.checkCancellation()
                    let (url, _) = try await Self.media.prepare(id: request.id, data: nil, name: nil, duration: preview.chart.duration)
                    try Task.checkCancellation()
                    hiddenHeads = preview.hiddenHeadIDs
                    try player.load(chart: preview.chart, musicURL: url, duration: preview.chart.duration, volume: 0)
                } catch is CancellationError {} catch { failure = error.localizedDescription }
            }
            .onChange(of: settings.answerSoundEnabled) { _, enabled in
                if enabled { audioPrepared = true; answerSound.prepare(settings: settings) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { player.pause(); if audioPrepared { SimaiHitSoundEngine.shared.suspendPreviewAudio() } }
            }
            .onDisappear { player.stop(); if audioPrepared { SimaiHitSoundEngine.shared.suspendPreviewAudio() } }
        }
    }
}
