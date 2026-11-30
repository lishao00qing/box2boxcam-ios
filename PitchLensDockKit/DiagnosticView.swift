import SwiftUI
import UIKit
import AVKit

/// « Réglages avancés »: every setting, mode, diagnostic and manual control of the former single screen.
@MainActor
struct AdvancedSettingsView: View {
    @ObservedObject var model: DockKitModel
    @Environment(\.dismiss) private var dismiss

    var body: some View { settings }

    private var settings: some View {
        NavigationStack {
            Form {
                Section("相机") {
                    Picker("识别模型", selection: Binding(get: { model.camera.detectorProfile },
                        set: { model.setDetectorProfile($0) })) {
                        ForEach(BallDetectorProfile.allCases) { profile in Text(profile.title).tag(profile) }
                    }
                    LabeledContent("最高速度", value: String(format: "%.2f rad/s", model.speed))
                    Slider(value: $model.speed, in: 0.05...0.30, step: 0.01)
                    LabeledContent("变焦", value: String(format: "×%.1f", model.camera.zoomFactor))
                    Button(model.camera.facing == .back ? "切换到前置摄像头" : "切换到后置摄像头") {
                        Task { await model.setCameraFacing(model.camera.facing == .back ? .front : .back) }
                    }.disabled(model.isRecordingMatch || model.isChangingCamera || model.camera.isZooming)
                }
                Section("跟拍") {
                    Text(model.detectionPerformance).font(.caption.monospacedDigit())
                    Text(model.detectionSummary).font(.caption)
                    if !model.recordingMessage.isEmpty { Text(model.recordingMessage).font(.caption) }
                    Text("双指捏合画面可变焦。调整期间跟拍会暂停，点「跟拍」恢复。").font(.caption)
                    Toggle("混合模式：球 + 球员", isOn: $model.useHybrid)
                    Text(model.camera.detectorProfile.description).font(.caption)
                    Toggle("球附近局部识别窗口", isOn: $model.useLocalSearchWindow)
                    Text("实验功能，未在 iPhone 上验证。在跟踪的球周围按原生 960 × 960 像素识别；每 5 次分析做一次全画面识别，连续 2 次局部未找到球时也做全画面识别。").font(.caption)
                    Toggle("忽略静止物体", isOn: $model.ignoreStaticCandidates)
                    Text("实验功能，未在 iPhone 上验证。同一位置停留超过 0.5 秒的识别结果会被忽略（灯杆、场地标记、场边的球或包），已考虑镜头转动。定位球前静止的球也会被忽略，直到它被踢动。").font(.caption)
                    Toggle("短曝光", isOn: $model.useShortExposure)
                    Text("实验功能，未在 iPhone 上验证。自动曝光限制在 1/250 秒以内，减少球的拖影；夜间画面可能更暗、噪点更多。").font(.caption)
                    Toggle("按识别分数加权可靠度", isOn: $model.hybridConfidenceWeighting)
                    Text("实验功能，未在 iPhone 上验证，仅混合模式。球的可靠度乘以该轨迹的平均识别分数（25% 时为 0，60% 时为满值）：分数一般但一直被识别到的物体不会再抢走镜头；已在跟踪的球能容忍分数短暂下降。").font(.caption)
                    Toggle("跟住人群", isOn: $model.hybridStayWithGroup)
                    Text("实验功能，未在 iPhone 上验证，仅混合模式。由球员引导镜头时，如果部分球员出画就减少提前量；画面里只剩少数人时转回人群。").font(.caption)
                    Toggle("自动变焦", isOn: $model.useAutoZoom)
                    Text("实验功能，未在 iPhone 上验证，仅混合模式且跟拍开启时有效。球被可靠、稳定地跟踪 0.8 秒后缓慢放大（最多到所选变焦的 2 倍）；短暂丢球时保持变焦，丢球后快速拉远；其余情况谨慎框住可见球员。双指捏合会接管变焦，新的变焦倍数成为广角基准。").font(.caption)
                    Text(model.useHybrid ? (model.hybridDecision?.reason ?? "等待混合模式分析…") : model.ballMessage).font(.caption)
                    if let blocker = model.followStartBlocker, !model.isFollowing { Text(blocker).font(.caption).foregroundStyle(.secondary) }
                    Toggle("球的标记与轨迹", isOn: $model.showBallTrail)
                    if model.useHybrid {
                        LabeledContent("确认轨迹阈值", value: "可靠度 \(Int(model.hybridAcquire * 100))%")
                        Slider(value: $model.hybridAcquire, in: 0.50...0.95, step: 0.05)
                        LabeledContent("放弃轨迹阈值", value: "可靠度 \(Int(model.hybridRetain * 100))%")
                        Slider(value: $model.hybridRetain, in: 0.10...0.40, step: 0.05)
                        Text("可靠度衡量轨迹的连续性和一致性。YOLO 候选从 10% 起被接受。丢球期间由球员接替引导。").font(.caption)
                    } else {
                    Toggle("预判运动", isOn: $model.anticipateBall)
                    if model.anticipateBall {
                        LabeledContent("提前量", value: "\(Int(model.anticipationSeconds * 1000)) ms")
                        Slider(value: $model.anticipationSeconds, in: 0...0.06, step: 0.01)
                    }
                    LabeledContent("最低置信度", value: "\(Int(model.confidenceThreshold * 100)) %")
                    Slider(value: $model.confidenceThreshold, in: 0.15...0.75, step: 0.05)
                    }
                    LabeledContent("中心容差", value: String(format: "%.1f %%", model.deadZone * 100))
                    Slider(value: $model.deadZone, in: 0...0.05, step: 0.005)
                    if model.selectionLocation != nil { Button("自动选球") { model.clearBallSelection() } }
                    Text("点画面里的球来手动选定。").font(.caption)
                }
                Section("转动角度限位") {
                    Toggle("转动角度限位", isOn: $model.useAngleLimits)
                    Text("实验功能，未在 Osmo 上验证。跟拍不会转过已记录的限位，到达限位前 5° 开始减速；转回球场方向不受限制。先用手动控制的箭头把 Osmo 转到位置，再记录每个限位。每次重新连接 Osmo 都会清除限位。").font(.caption)
                    if model.useAngleLimits {
                        Button("设为左限位") { model.setAngleLimit(.left) }.disabled(model.standPosition == nil)
                        Button("设为右限位") { model.setAngleLimit(.right) }.disabled(model.standPosition == nil)
                        Button("设为下限位") { model.setAngleLimit(.low) }.disabled(model.standPosition == nil)
                        if model.leftYawLimit != nil || model.rightYawLimit != nil || model.lowPitchLimit != nil {
                            Button("清除限位", role: .destructive) { model.clearAngleLimits() }
                        }
                        Text(angleLimitsSummary).font(.caption.monospacedDigit())
                    }
                }
                Section("回看时刻") {
                    Toggle("自动标记精彩时刻", isOn: $model.autoHighlights)
                    Text("录像期间最多每 8 秒标记一次：球快速移动 0.5 秒，或丢球 3 秒后重新可靠地找到球。「回看标记」按钮可以手动标记。标记保存在视频旁边的 events.jsonl 和 highlights.json 中。").font(.caption)
                }
                Section("可视化诊断") {
                    Toggle("YOLO 框和分数", isOn: $model.showDetectionBoxes)
                    Toggle("球员骨架", isOn: $model.showSkeletons)
                    Toggle("身体朝向", isOn: $model.showBodyOrientations)
                    Toggle("选定目标和球员目标", isOn: $model.showDecisionTarget)
                    Text(model.hybridPerformance).font(.caption)
                    if let decision = model.hybridDecision {
                        Text(decision.reason).font(.caption)
                        Text(String(format: "连续性 %.0f %% · 球权重 %.0f %% · %d 人朝向一致",
                            decision.reliability * 100, decision.ballWeight * 100, decision.orientationSupport)).font(.caption)
                        if let inView = decision.groupInView, let peak = decision.groupPeak {
                            Text("\(decision.mode) · 可见 \(inView) 人 · 近期峰值 \(peak)").font(.caption)
                        }
                        Text(decision.motionCompensated ? "已补偿画面位移" : "等待画面配准")
                            .font(.caption)
                    }
                    Text("黄色：正在跟踪的球（实心圈）、轨迹和采纳的朝向。白色：不确定的球、骨架、不明确的朝向（淡色）、选定目标（十字）和球员目标（菱形）。虚线：YOLO 候选。YOLO 分数和轨迹连续性是两个不同指标。").font(.caption)
                }
                Section("连接") {
                    Text(model.connectionMessage)
                    Button("重新连接 Osmo") { model.reconnect() }.disabled(model.isRecordingMatch)
                    Text(model.camera.message).font(.caption)
                }
                Section {
                    DisclosureGroup("手动控制与方向") {
                        HStack {
                            direction("arrow.left", .left)
                            direction("arrow.up", .up)
                            direction("arrow.down", .down)
                            direction("arrow.right", .right)
                        }
                        LabeledContent("点动时长", value: String(format: "%.1f s", model.pulseSeconds))
                        Slider(value: $model.pulseSeconds, in: 0.1...1, step: 0.1)
                        Toggle("左右反向", isOn: $model.invertYaw)
                        Toggle("上下反向", isOn: $model.invertPitch)
                        Button("手动控制") { model.prepareManualControl() }
                        Button("Apple 系统跟踪") { model.enableSystemTracking() }
                    }
                    DisclosureGroup("日志与诊断") {
                        Text(model.telemetry).font(.caption.monospaced())
                        Text(model.detectionDiagnostic).font(.caption.monospaced()).textSelection(.enabled)
                        ShareLink(item: model.diagnosticText) { Label("分享日志", systemImage: "square.and.arrow.up") }
                        Button("截取分析画面") { Task { await model.captureDiagnosticFrame() } }
                            .disabled(model.isRecordingMatch || model.isCapturing || !model.camera.isRunning)
                        if let snapshot = model.diagnosticSnapshot {
                            ShareLink(items: [snapshot.imageURL, snapshot.reportURL]) { Text("分享截图") }
                        }
                        ForEach(model.logs.suffix(12).reversed()) { entry in
                            Text(entry.message).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(PL.ground)
            .navigationTitle("高级设置")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } } }
        }
        .tint(PL.neon)
        .preferredColorScheme(.dark)
    }

    private var angleLimitsSummary: String {
        func degrees(_ value: Double?) -> String { value.map { String(format: "%.1f°", $0 * 180 / .pi) } ?? "—" }
        let current = model.standPosition.map { String(format: "Osmo：偏航 %.1f° · 俯仰 %.1f°", $0.yaw * 180 / .pi, $0.pitch * 180 / .pi) }
            ?? "Osmo 位置未知（等待遥测数据）"
        var text = "左 \(degrees(model.leftYawLimit)) · 右 \(degrees(model.rightYawLimit)) · 下 \(degrees(model.lowPitchLimit))\n\(current)"
        if (model.leftYawLimit == nil) != (model.rightYawLimit == nil) { text += "\n设置左右两个限位后，水平限位才会生效。" }
        return text
    }

    private func direction(_ symbol: String, _ value: DockKitModel.Direction) -> some View {
        Button { model.move(value) } label: { Image(systemName: symbol).frame(minWidth: 44, minHeight: 44) }
            .disabled(!model.canMove)
    }
}

@MainActor
struct RecordingLibrary: View {
    let recordings: [MatchRecording]
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var saving = false
    /// Saved during this visit; older saves are read from each recording's marker file.
    @State private var savedNow: Set<String> = []
    var body: some View {
        NavigationStack {
            List {
                if !message.isEmpty { Text(message).font(.caption) }
                if recordings.isEmpty {
                    ContentUnavailableView("暂无视频", systemImage: "film", description: Text("点「录像」开始录制比赛。"))
                }
                ForEach(recordings) { recording in
                    VStack(alignment: .leading, spacing: 8) {
                        NavigationLink {
                            RecordedMatchPlayer(url: recording.videoURL)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                if let label = recording.sessionLabel { Text(label).plLabel(11, tracking: 0.1) }
                                Text(String(format: "%d 分 %02d 秒 · %@", Int(recording.durationSeconds) / 60, Int(recording.durationSeconds) % 60,
                                            recording.hasAudio ? "有声音" : "无声音")).font(.caption)
                            }
                        }
                        if recording.interrupted { Text("录制中断，文件已保留。").font(.caption).foregroundStyle(.orange) }
                        // Borderless: in a List row, plain buttons all fire when the row is tapped,
                        // so opening a video used to add it to Photos again each time.
                        HStack {
                            ShareLink(items: recording.shareURLs) { Label("视频 + 日志", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.borderless)
                            Spacer()
                            if savedNow.contains(recording.id) || recording.isSavedToPhotos {
                                Label("已在照片中", systemImage: "checkmark").foregroundStyle(.secondary)
                            } else {
                                Button("存到照片", systemImage: "photo") {
                                    saving = true
                                    Task {
                                        do {
                                            try await recording.saveToPhotos()
                                            savedNow.insert(recording.id)
                                            message = "视频已添加到照片。"
                                        } catch { message = error.localizedDescription }
                                        saving = false
                                    }
                                }
                                .buttonStyle(.borderless)
                                .disabled(saving)
                            }
                        }.font(.caption)
                    }.padding(.vertical, 6)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PL.ground)
            .navigationTitle("已录比赛")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } } }
        }
        .tint(PL.neon)
        .preferredColorScheme(.dark)
    }
}

@MainActor
private struct RecordedMatchPlayer: View {
    @State private var player: AVPlayer
    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }
    var body: some View {
        VideoPlayer(player: player).onAppear { player.play() }.onDisappear { player.pause() }
            .navigationTitle("比赛视频").navigationBarTitleDisplayMode(.inline)
    }
}

// Observes the model at analysis rate: only the preview and its small diagnostic line live here.
// The video extends under safe areas; the text uses SwiftUI's safe area.
@MainActor
struct LivePreviewLayer: View {
    @ObservedObject var model: DockKitModel
    /// Distance from the top safe edge, below the HUD's top rows.
    var diagnosticTop: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            CameraPreview(session: model.camera.session, ballBox: model.ballBox,
                ballConfidence: model.ballConfidence, proposalBoxes: model.proposalBoxes,
                selectionLocation: model.selectionLocation, onSelectBall: model.handlePreviewTap,
                trail: model.ballTrail, anticipatedTarget: model.anticipatedTarget,
                showTrail: model.showBallTrail, imageSize: model.camera.imageSize,
                following: model.isFollowing, onRotation: model.camera.setPreviewRotation,
                onInterfaceOrientation: { _ in }, ballConfirmed: model.ballDrivesCamera, hybrid: model.useHybrid ? model.hybridDecision : nil,
                scoredProposals: model.scoredProposals, showDetections: model.showDetectionBoxes,
                showSkeletons: model.showSkeletons, showOrientations: model.showBodyOrientations,
                showDecision: model.showDecisionTarget, zoomFactor: model.camera.zoomFactor,
                onZoom: model.zoomCamera, pitchLines: model.pitchLines)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "×%.1f", model.camera.zoomFactor * (model.camera.isUltraWide ? 0.5 : 1))).plLabel(11, tracking: 0.1)
                if model.showDecisionTarget {
                    Text(visualDiagnostic).font(.caption2.monospacedDigit()).lineLimit(2)
                }
            }
            .foregroundStyle(PL.paper)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(PL.ground.opacity(0.55))
            .padding(.top, diagnosticTop).padding(.horizontal, 20)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var visualDiagnostic: String {
        if model.camera.isZooming { return "手动变焦 · 云台跟拍已暂停" }
        guard model.detectorReady else { return model.ballMessage }
        if model.detectionPerformance == "分析已中断" { return model.detectionPerformance }
        guard model.useHybrid, let decision = model.hybridDecision else { return model.detectionSummary }
        let ball = decision.selectedBall.map { String(format:" · 分数 %.0f %%",$0.confidence*100) } ?? ""
        return String(format:"%@%@ · 连续性 %.0f %% · 球权重 %.0f %%",
            decision.mode,ball,decision.reliability*100,decision.ballWeight*100)
    }
}
