import Combine
import AVFoundation
import DockKit
import Foundation
import UIKit
import os

private let eventLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PitchLens", category: "Events")

@MainActor
final class DockKitModel: ObservableObject {
    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
    }

    let camera = CameraController()
    @Published private(set) var accessoryName: String?
    @Published private(set) var hardware = "—"
    @Published private(set) var firmware = "—"
    @Published private(set) var connectionMessage = "等待 Osmo 连接"
    @Published private(set) var motorStatus: MotorController.Status = .unprepared
    @Published private(set) var telemetry = "未收到遥测数据"
    @Published private(set) var limitsDescription = "—"
    @Published private(set) var logs: [LogEntry] = []
    @Published var speed = 0.20 {
        didSet {
            let bounded = speed.isFinite ? min(0.30, max(0.05, speed)) : 0.20
            if speed != bounded { speed = bounded; return }
            UserDefaults.standard.set(speed, forKey: "pitchlens.motorSpeed")
            appendLog(String(format: "最高速度：%.2f rad/s", speed))
            logRecordingConfiguration()
        }
    }
    @Published var pulseSeconds = 0.4
    // Osmo axis calibration confirmed by the user with both cameras.
    @Published var invertYaw = true { didSet { Self.save(invertYaw, "invertYaw"); logRecordingConfiguration() } }
    @Published var invertPitch = true { didSet { Self.save(invertPitch, "invertPitch"); logRecordingConfiguration() } }
    @Published private(set) var isFollowing = false
    @Published private(set) var isChangingCamera = false
    @Published private(set) var detectorReady = false
    @Published private(set) var ballBox: CGRect?
    @Published private(set) var ballConfidence: Double?
    @Published private(set) var proposalBoxes: [CGRect] = []
    @Published private(set) var scoredProposals: [BallCandidateRecord] = []
    @Published private(set) var hybridDecision: HybridDecision?
    /// What currently steers the camera, published only when it changes (the recording HUD observes it).
    enum CameraDriver: Equatable { case none, ball, players }
    @Published private(set) var cameraDriver = CameraDriver.none
    /// Mode chosen on the home screen; logged with the recording configuration.
    @Published private(set) var session: SessionSetup?
    // Pitch calibration: centre spot and both goals marked on the preview (full pitch, camera on the touchline).
    enum CalibrationStep: Equatable {
        case idle, leftGoal, rightGoal, review
        /// Behind a goal (« une moitié ») the marks are the camera's own goal, then the far one.
        func instruction(behindGoal: Bool) -> String {
            switch self {
            case .idle: ""
            case .leftGoal: behindGoal ? "1/2 — 点你这边球门的底部" : "1/2 — 点左边球门的底部"
            case .rightGoal: behindGoal ? "2/2 — 点对面球门的底部" : "2/2 — 点右边球门的底部"
            case .review: "球场线对得上吗？"
            }
        }
        var marking: Bool { self == .leftGoal || self == .rightGoal }
    }
    @Published private(set) var calibrationStep = CalibrationStep.idle
    /// Accepted calibration, used to ignore people off the pitch and to stop the pan beyond the goals.
    @Published private(set) var pitchCalibration: PitchCalibration?
    @Published private(set) var pendingCalibration: PitchCalibration?
    @Published private(set) var calibrationMessage = ""
    /// Projected pitch markings, normalized image coordinates; empty when hidden.
    @Published private(set) var pitchLines: [[CGPoint]] = []
    let attitude = CameraAttitude()
    private var calibrationRays: [PitchVector3] = []
    /// When the markings started to appear, for the drawing animation.
    private var pitchRevealStart: Double?
    private var calibrationWaitTask: Task<Void, Never>?
    private var pitchLinesTask: Task<Void, Never>?
    private var pitchFilterCounts = (kept: 0, removed: 0)
    /// The accepted pitch removed nearly every player for 10 s: it is still drawn but no longer filters.
    @Published private(set) var pitchFilterSuspended = false
    private var nearlyEmptyPitchWindows = 0
    /// Short message about the pitch shown on the filming screen (cleared when a calibration starts).
    @Published private(set) var pitchNotice: String?
    private var lastPitchFilterLog = -Double.infinity
    @Published private(set) var hybridPerformance = "等待球员分析"
    @Published var useHybrid = true {
        didSet {
            guard useHybrid != oldValue else { return }
            Self.save(useHybrid, "useHybrid")
            stop(message: "模式已更改，请重新开始跟拍")
            hybridPolicy.reset(); hybridDecision = nil; hybridReference = nil
            camera.setHybridEnabled(useHybrid)
            recordingWriter?.append("trackingMode", at: ProcessInfo.processInfo.systemUptime,
                value: ["mode": useHybrid ? "hybrid" : "ball"])
            logRecordingConfiguration()
        }
    }
    @Published var showDetectionBoxes = true { didSet { Self.save(showDetectionBoxes, "showDetectionBoxes") } }
    @Published var showSkeletons = true { didSet { Self.save(showSkeletons, "showSkeletons") } }
    @Published var showBodyOrientations = true { didSet { Self.save(showBodyOrientations, "showBodyOrientations") } }
    @Published var showDecisionTarget = true { didSet { Self.save(showDecisionTarget, "showDecisionTarget") } }
    @Published var hybridAcquire = 0.70 { didSet { Self.save(hybridAcquire, "hybridAcquire") } }
    @Published var hybridRetain = 0.25 { didSet { Self.save(hybridRetain, "hybridRetain") } }
    // Experimental, not validated on device: off leaves the hybrid ball reliability unchanged.
    @Published var hybridConfidenceWeighting = false {
        didSet {
            guard hybridConfidenceWeighting != oldValue else { return }
            Self.save(hybridConfidenceWeighting, "hybridConfidenceWeighting")
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off leaves the player-guided framing unchanged.
    @Published var hybridStayWithGroup = false {
        didSet {
            guard hybridStayWithGroup != oldValue else { return }
            Self.save(hybridStayWithGroup, "hybridStayWithGroup")
            logRecordingConfiguration()
        }
    }
    private var hybridPolicy = HybridCameraPolicy()
    private var hybridReference: UUID?
    private var lastHybridLog = -Double.infinity
    @Published private(set) var selectionLocation: BallTrailPoint?
    @Published private(set) var ballMessage = "正在加载球识别模型…"
    @Published private(set) var followMessage = "跟拍已停止"
    @Published private(set) var followVelocity = MotorVelocity.zero
    @Published private(set) var detectionDiagnostic = "等待第一次分析"
    @Published private(set) var detectionPerformance = "正在测量分析速度…"
    @Published private(set) var ballTrail: [BallTrailPoint] = []
    @Published var showBallTrail = true { didSet { Self.save(showBallTrail, "showBallTrail") } }
    @Published private(set) var ballMotionDescription = "等待画面速度数据"
    @Published var deadZone = 0.005 { didSet { Self.save(deadZone, "deadZone"); logRecordingConfiguration() } }
    @Published var confidenceThreshold = 0.25 {
        didSet {
            Self.save(confidenceThreshold, "confidenceThreshold")
            logRecordingConfiguration()
            if useLocalSearchWindow { applyLocalSearchWindow() }
        }
    }
    // Experimental, not validated on device: off keeps whole-frame analysis unchanged.
    @Published var useLocalSearchWindow = false {
        didSet {
            guard useLocalSearchWindow != oldValue else { return }
            Self.save(useLocalSearchWindow, "useLocalSearchWindow")
            applyLocalSearchWindow(); logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off passes every candidate unchanged.
    @Published var ignoreStaticCandidates = false {
        didSet {
            guard ignoreStaticCandidates != oldValue else { return }
            Self.save(ignoreStaticCandidates, "ignoreStaticCandidates")
            camera.setStaticCandidateFilter(enabled: ignoreStaticCandidates)
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off leaves auto exposure at the device default.
    @Published var useShortExposure = false {
        didSet {
            guard useShortExposure != oldValue else { return }
            Self.save(useShortExposure, "useShortExposure")
            camera.setShortExposure(useShortExposure)
            logRecordingConfiguration()
        }
    }
    // Experimental, not validated on device: off never changes the tracking command.
    @Published var useAngleLimits = false {
        didSet {
            guard useAngleLimits != oldValue else { return }
            Self.save(useAngleLimits, "useAngleLimits")
            logRecordingConfiguration()
        }
    }
    /// Stand angles (radians) recorded by the user. Not persisted: cleared on every (re)connection,
    /// because DockKit does not document an absolute reference for angularPositions.
    @Published private(set) var leftYawLimit: Double?
    @Published private(set) var rightYawLimit: Double?
    @Published private(set) var lowPitchLimit: Double?
    @Published private(set) var standPosition: (pitch: Double, yaw: Double)?
    enum AngleLimitSide { case left, right, low }
    // Experimental, not validated on device: off leaves the zoom to the user only.
    @Published var useAutoZoom = false {
        didSet {
            guard useAutoZoom != oldValue else { return }
            Self.save(useAutoZoom, "useAutoZoom")
            if !useAutoZoom, let base = autoZoomBase { camera.rampAutoZoom(to: base, force: true) }
            autoZoomBase = nil
            logRecordingConfiguration()
        }
    }
    private var autoZoom = AutoZoomPolicy()
    /// The user's wide zoom; nil until the next automatic step re-reads it (after a pinch or camera change).
    private var autoZoomBase: CGFloat?
    // Off by default: the manual « À revoir » button does not depend on it.
    @Published var autoHighlights = false {
        didSet {
            guard autoHighlights != oldValue else { return }
            Self.save(autoHighlights, "autoHighlights")
            highlightDetector.reset()
            logRecordingConfiguration()
        }
    }
    private var highlightDetector = HighlightDetector()
    private var highlights: [HighlightMarker] = []
    @Published private(set) var highlightCount = 0
    @Published private(set) var diagnosticSnapshot: BallDiagnosticSnapshot?
    @Published private(set) var diagnosticImage: UIImage?
    @Published private(set) var isCapturing = false
    @Published private(set) var captureMessage = ""
    enum RecordingState { case idle, starting, recording, stopping }
    @Published private(set) var recordingState = RecordingState.idle
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var recordingMessage = ""
    @Published private(set) var recordings: [MatchRecording] = MatchRecording.stored()
    var isRecordingMatch: Bool { recordingState != .idle }
    var canRecord: Bool { isActive && camera.isRunning && !isChangingCamera && !camera.isSwitchingCamera && !isCapturing && !isRecordingMatch }
    private var recordingWriter: MatchLogWriter?
    private var recordingID: String?
    private var recordingDirectory: URL?
    private var recordingStartedAt = Date()
    private var recordingStartPTS: Double?
    private var recordingStartedHostTime: Double?
    private var recordingRotation = 90
    private var recordingFacing = "back"
    private var recordingSessionLabel: String?
    private var recordingHasAudio = false
    private var recordingInterrupted = false
    private var recordingTimer: Task<Void, Never>?
    private var recordingBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lastAnalysisArrival: TimeInterval?
    @Published var anticipateBall = true {
        didSet { Self.save(anticipateBall, "anticipateBall"); refreshAnticipatedTarget(); logRecordingConfiguration() }
    }
    @Published var anticipationSeconds = 0.03 {
        didSet { Self.save(anticipationSeconds, "anticipationSeconds"); refreshAnticipatedTarget(); logRecordingConfiguration() }
    }
    @Published private(set) var anticipatedTarget: BallTrailPoint?
    private var observation = BallObservationState()
    @Published private(set) var detectionSummary = "识别模型等待中"
    private var latestTrackedBall: TrackedBall?
    private var freshnessTask: Task<Void, Never>?
    private var lastDetectionLog = -Double.infinity
    private var policy = BallFollowPolicy()
    private var latestTarget: BallTarget?
    private var followTask: Task<Void, Never>?
    private var lastDetectionTime: TimeInterval?
    private var detectorError: String?

    private var controller: MotorController?
    private var accessory: DockAccessory?
    private var observer: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var cameraTask: Task<Void, Never>?
    private var epoch = UUID()
    private var isActive = false
    private var cameraObservation: AnyCancellable?

    // Osmo remote takeover: trigger (DockKit tracking toggled by the accessory), joystick, DockKit errors.
    private enum RemotePause: Equatable { case trigger, recovery }
    private var remotePause: RemotePause?
    private var remotePauseSince: TimeInterval = 0
    private var resumeRequestedAt: TimeInterval?
    private var reclaimTicks = 0
    private var releaseTicks = 0
    private var lastTriggerResumeAt = -Double.infinity
    private var lastDriftLog = -Double.infinity
    private let journal = JournalFile()
    private var triggerWatchEnabled = true
    /// Consecutive automatic retries after DockKit errors; reset once following runs again.
    private var recoveryAttempts = 0
    private var lastKeepAlive = -Double.infinity
    private var lastIdleRetry = -Double.infinity
    private var panLeash = PlayerPanLeash()
    private var lastLeashLog = -Double.infinity
    /// Following was on when a pinch started: it resumes when the zoom ends.
    private var resumeAfterZoom = false
    private var motionHistory: [(time: TimeInterval, pitch: Double, yaw: Double)] = []
    private var commandHistory: [(time: TimeInterval, speed: Double)] = []
    private var eventsTask: Task<Void, Never>?
    private var listenStartedAt: TimeInterval = 0

    var canMove: Bool {
        isActive && accessory != nil && controller != nil && camera.isRunning
            && !isChangingCamera && !camera.isSwitchingCamera && !camera.isZooming
            && motorStatus == .ready && !isFollowing
    }
    var canFollow: Bool { canMove && detectorReady }
    /// Overlay state only: the shown ball is the one steering the camera (hybrid) or a confirmed track.
    var ballDrivesCamera: Bool {
        useHybrid ? (hybridDecision.map { $0.selectedBall != nil && $0.ballWeight >= 0.5 } ?? false) : latestTrackedBall != nil
    }
    var followStartBlocker: String? {
        if !isActive { return "App 未激活" }
        if accessory == nil || controller == nil { return "请通过 DockKit 连接 Osmo" }
        if !camera.isRunning { return "等待相机" }
        if isChangingCamera || camera.isSwitchingCamera { return "正在切换摄像头…" }
        if motorStatus == .preparing || motorStatus == .stopping { return "正在准备云台控制…" }
        if motorStatus != .ready { return "请开启手动控制" }
        if !detectorReady { return "等待识别模型" }
        return nil
    }

    init() {
        Self.restorePresetBackup()
        if UserDefaults.standard.object(forKey: "pitchlens.motorSpeed") != nil {
            let saved = UserDefaults.standard.double(forKey: "pitchlens.motorSpeed")
            speed = saved.isFinite ? min(0.30, max(0.05, saved)) : 0.20
        }
        // Property observers do not run here; camera-side settings are applied explicitly below.
        let defaults = UserDefaults.standard
        func flag(_ key: String) -> Bool? { defaults.object(forKey: "pitchlens." + key) as? Bool }
        func value(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            (defaults.object(forKey: "pitchlens." + key) as? Double).flatMap { $0.isFinite ? min(range.upperBound, max(range.lowerBound, $0)) : nil }
        }
        if let raw = defaults.string(forKey: "pitchlens.detectorProfile"), let profile = BallDetectorProfile(rawValue: raw) {
            camera.setDetectorProfile(profile)
        }
        useHybrid = flag("useHybrid") ?? useHybrid
        useLocalSearchWindow = flag("useLocalSearchWindow") ?? useLocalSearchWindow
        ignoreStaticCandidates = flag("ignoreStaticCandidates") ?? ignoreStaticCandidates
        useShortExposure = flag("useShortExposure") ?? useShortExposure
        hybridConfidenceWeighting = flag("hybridConfidenceWeighting") ?? hybridConfidenceWeighting
        hybridStayWithGroup = flag("hybridStayWithGroup") ?? hybridStayWithGroup
        useAngleLimits = flag("useAngleLimits") ?? useAngleLimits
        useAutoZoom = flag("useAutoZoom") ?? useAutoZoom
        autoHighlights = flag("autoHighlights") ?? autoHighlights
        showBallTrail = flag("showBallTrail") ?? showBallTrail
        showDetectionBoxes = flag("showDetectionBoxes") ?? showDetectionBoxes
        showSkeletons = flag("showSkeletons") ?? showSkeletons
        showBodyOrientations = flag("showBodyOrientations") ?? showBodyOrientations
        showDecisionTarget = flag("showDecisionTarget") ?? showDecisionTarget
        anticipateBall = flag("anticipateBall") ?? anticipateBall
        invertYaw = flag("invertYaw") ?? invertYaw
        invertPitch = flag("invertPitch") ?? invertPitch
        confidenceThreshold = value("confidenceThreshold", 0.15...0.75) ?? confidenceThreshold
        deadZone = value("deadZone", 0...0.05) ?? deadZone
        anticipationSeconds = value("anticipationSeconds", 0...0.06) ?? anticipationSeconds
        hybridAcquire = value("hybridAcquire", 0.50...0.95) ?? hybridAcquire
        hybridRetain = value("hybridRetain", 0.10...0.40) ?? hybridRetain
        camera.setHybridEnabled(useHybrid)
        camera.setStaticCandidateFilter(enabled: ignoreStaticCandidates)
        camera.setShortExposure(useShortExposure)
        applyLocalSearchWindow()
        camera.onUnavailable = { [weak self] in
            guard let self, self.isActive else { return }
            self.appendLog("相机不可用，已请求停止。")
            self.clearBallObservation()
            self.resetDetectionMetrics()
            self.detectorReady = false
            self.stop(message: "相机被中断，请重新开始跟拍")
            self.stopRecording(interrupted: true)
        }
        camera.onDetection = { [weak self] frame in self?.receive(frame) }
        camera.onGeometryChange = { [weak self] in
            guard let self else { return }
            self.clearBallObservation()
            self.resetDetectionMetrics()
            self.detectorReady = false
            self.ballMessage = "等待新的分析…"
            if self.isFollowing {
                self.stop(message: "方向或模型已更改，请重新开始跟拍")
            }
        }
        cameraObservation = camera.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        appendLog("iOS \(Self.osVersion)，DockKit 诊断就绪。")
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        attitude.start()
        freshnessTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }
                self.expireStaleObservation()
                self.superviseRemote()
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        motorStatus = .unprepared
        let token = UUID()
        epoch = token
        let previousController = controller
        cameraTask = Task { [weak self] in
            guard let self else { return }
            await self.camera.start()
        }
        observer = Task { [weak self] in
            // Let the old connection's final zero finish before adopting another.
            await previousController?.waitUntilIdle()
            guard let self, self.epoch == token, !Task.isCancelled else { return }
            self.controller = nil
            self.connectionMessage = "等待 Osmo — 请用 NFC 完成 DockKit 配对"
            await self.listen(token: token)
        }
    }

    /// Subscribes to DockKit dock/undock events. Restarted by `superviseRemote` while no Osmo shows up.
    private func listen(token: UUID) async {
            listenStartedAt = ProcessInfo.processInfo.systemUptime
            self.appendLog("正在监听 DockKit 连接。")
            do {
                for await event in try DockAccessoryManager.shared.accessoryStateChanges {
                    guard self.epoch == token, !Task.isCancelled else { break }
                    self.appendLog("DockKit 状态：\(event.state)")
                    if event.state == .docked, let newAccessory = event.accessory {
                        if self.accessory == newAccessory { self.handleRedock(); continue }
                        await self.detach()
                        guard self.epoch == token, !Task.isCancelled else { break }
                        self.attach(newAccessory)
                    } else if event.state == .undocked,
                              event.accessory == nil || event.accessory == self.accessory {
                        await self.detach()
                        guard self.epoch == token else { break }
                        self.connectionMessage = "Osmo 已断开"
                    }
                }
                if self.epoch == token, !Task.isCancelled {
                    await self.detach()
                    self.connectionMessage = "DockKit 监听结束，正在重新连接"
                }
            } catch {
                guard self.epoch == token, !Task.isCancelled else { return }
                await self.detach()
                guard self.epoch == token else { return }
                self.connectionMessage = "DockKit 连接失败"
                self.appendLog("失败：DockKit 监听出错 \(error)")
            }
    }

    func suspend() {
        guard isActive else { return }
        isActive = false
        attitude.stop()
        // The motion reference restarts with a new arbitrary heading: the pitch would be turned
        // somewhere else (18 Nov: every player « off the pitch » for 10 minutes after an NFC pairing).
        if pitchCalibration != nil || calibrationStep != .idle {
            clearCalibration()
            pitchNotice = "已退出 App，球场标定已清除，需要时请重新标定。"
        }
        stopRecording(interrupted: true)
        cancelFollowing(message: isFollowing ? "App 被中断，请重新开始跟拍" : followMessage)
        freshnessTask?.cancel()
        freshnessTask = nil
        clearBallObservation()
        resetDetectionMetrics()
        detectorReady = false
        epoch = UUID()
        motorStatus = .closed
        observer?.cancel()
        observer = nil
        telemetryTask?.cancel()
        telemetryTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        clearRemote()
        cameraTask?.cancel()
        camera.stop()
        controller?.close()
        accessory = nil
        accessoryName = nil
        connectionMessage = "会话已暂停"
        appendLog("App 未激活，已取消指令并请求停止。")
    }

    func reconnect() {
        suspend()
        activate()
    }

    func prepareManualControl() { cancelFollowing(); controller?.prepareManualControl() }
    func stop(message: String = "跟拍已停止") {
        clearRemote()
        cancelFollowing(message: message)
        controller?.stop()
    }
    func enableSystemTracking() {
        guard isActive, camera.isRunning else { return }
        cancelFollowing()
        controller?.enableSystemTracking()
    }

    /// Suivre button: starts following, or first takes the motors back when the Osmo or a DockKit
    /// error left them (the follow starts by itself once control is back). Returns a blocker to show.
    func requestFollowing() -> String? {
        if canFollow { startFollowing(); return nil }
        let recoverable: [MotorController.Status] = [.failed, .systemTracking, .unprepared]
        if isActive, accessory != nil, let controller, camera.isRunning, !isFollowing,
           !isChangingCamera, !camera.isSwitchingCamera, !camera.isZooming, recoverable.contains(motorStatus) {
            appendLog("跟拍：重新获取云台控制（状态 \(motorStatus.rawValue)）。")
            remotePause = nil
            controller.prepareManualControl()
            resumeRequestedAt = ProcessInfo.processInfo.systemUptime
            followMessage = "正在重新获取云台控制…"
            return nil
        }
        return followStartBlocker ?? "请重试"
    }

    func startFollowing() {
        guard canFollow else {
            followMessage = followStartBlocker ?? "跟拍已在进行"
            appendLog("跟拍未开始：\(followMessage)")
            return
        }
        guard controller?.startFollowing() == true else {
            followMessage = "启动被拒绝，请重新开启手动控制"
            appendLog(followMessage)
            return
        }
        isFollowing = true
        logRecordingConfiguration()
        policy.reset()
        panLeash.reset()
        appendLog(useHybrid ? "混合跟拍已开始：持续跟球，丢球时由球员位置和朝向接替。" : "跟球已开始：对准中心，限制加速度，丢球即停。")
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isFollowing, self.isActive, self.camera.isRunning else { return }
                self.followTick()
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    private func cancelFollowing(message: String = "跟拍已停止") {
        followTask?.cancel()
        followTask = nil
        isFollowing = false
        logRecordingConfiguration()
        policy.reset()
        followVelocity = .zero
        followMessage = message
    }

    private func receive(_ frame: BallDetectionFrame) {
        lastDetectionTime = frame.capturedAt
        let now = ProcessInfo.processInfo.systemUptime
        lastAnalysisArrival = now
        let age = now - frame.capturedAt
        // Record outcome at the end of every path, including stale/error results.
        defer {
            if let writer = recordingWriter {
                let outcome: String
                if frame.error != nil { outcome = "detector_error" }
                else if !age.isFinite || age < 0 || age > policy.maximumAge { outcome = "stale_or_invalid_time" }
                else if useHybrid {
                    outcome = hybridDecision?.target == nil ? "hybrid_waiting" : ((hybridDecision?.ballWeight ?? 0) >= 0.5 ? "hybrid_ball" : "hybrid_players")
                }
                else if latestTrackedBall != nil { outcome = "accepted" }
                else if observation.status == .rejected { outcome = "spatial_rejection" }
                else if observation.status == .confirming { outcome = "confirming" }
                else if frame.candidates.contains(where: { $0.confidence >= frame.profile.floor }) { outcome = "below_follow_threshold_or_outside_selected_region" }
                else { outcome = "no_raw_proposal_above_display_floor" }
                let boxes = frame.candidates.filter {
                    [$0.x, $0.y, $0.width, $0.height, $0.confidence].allSatisfy(\.isFinite)
                }.map { RecordedBallBox(x: $0.x, y: $0.y, width: $0.width, height: $0.height, confidence: $0.confidence) }
                writer.append("analysis", at: frame.capturedAt, value: RecordingAnalysis(
                    frame: LiveFrameRecord(frame: frame, now: now, threshold: confidenceThreshold,
                        outcome: outcome, manuallySelected: selectionLocation != nil),
                    proposals: boxes, trackedX: useHybrid ? hybridDecision?.ballPoint?.x : latestTrackedBall?.x,
                    trackedY: useHybrid ? hybridDecision?.ballPoint?.y : latestTrackedBall?.y,
                    pitchCommand: followVelocity.pitch, yawCommand: followVelocity.yaw,
                    following: isFollowing, maximumSpeed: speed))
            }
        }
        let frequency = frame.analysesPerSecond.map { String(format: "每秒 %.1f 次分析", $0) } ?? "正在测量分析速度…"
        detectionPerformance = String(format: "%@ · 分析 %.0f ms · 延迟 %.0f ms", frequency, frame.latency * 1000, age * 1000)
        let shutter = frame.captureTelemetry.exposureSeconds.map { String(format: " · 曝光 %.0f ms", $0 * 1000) } ?? ""
        detectionDiagnostic = "相机" + shutter + " · 丢弃帧 \(frame.captureTelemetry.droppedFrames)"
        let score = frame.scoreDescription.map { "球分数 \($0)" } ?? "无球分数"
        detectionDiagnostic += "\n" + String(format: "%@ · %@\n画面 %.0f × %.0f · 旋转 %d° · %@\n分析 %.0f ms · 时延 %.0f ms\n%d 个候选 · %@ · 阈值 %.0f %%\n候选物体：%@",
            frame.profile.title, frequency, frame.imageSize.width, frame.imageSize.height,
            frame.rotationAngle, frame.pixelFormatDescription, frame.latency * 1000, age * 1000, frame.candidateCount,
            score, confidenceThreshold * 100, frame.otherObjects.isEmpty ? "aucun" : frame.otherObjects)
        if useHybrid {
            if let people = frame.hybridPeople {
                detectionDiagnostic += String(format: "\n球员：%d · 时延 %.0f ms · %@",
                    people.people.count, (now-people.timestamp)*1000, people.error ?? "分析可用")
            } else { detectionDiagnostic += "\n球员：等待分析" }
        }
        if now - lastDetectionLog >= 2 {
            lastDetectionLog = now
            appendLog("识别：\(detectionDiagnostic.replacingOccurrences(of: "\n", with: "; "))")
        }
        if let error = frame.error {
            detectorReady = false
            clearBallObservation()
            detectionPerformance = "识别模型不可用"
            ballMessage = "识别模型不可用：\(error)"
            if detectorError != error { appendLog("失败：识别模型出错 \(error)"); detectorError = error }
            if isFollowing { stop(message: "识别模型出错，解决后请重新开始跟拍") }
            return
        }
        detectorError = nil
        detectorReady = true
        guard age.isFinite, age >= 0, age <= policy.maximumAge else {
            clearBallObservation()
            ballMessage = String(format: "画面无法用于跟拍 · 时延 %.0f ms", age * 1000)
            detectionSummary = String(format: "%@ · 画面太旧：%.0f ms", frame.profile.title, age * 1000)
            if isFollowing { followTick() }
            return
        }
        if useHybrid {
            if hybridReference != frame.hybridReferenceID {
                hybridPolicy.reset(); hybridReference = frame.hybridReferenceID
            }
            hybridPolicy.acquireReliability = hybridAcquire
            hybridPolicy.retainReliability = hybridRetain
            hybridPolicy.confidenceWeighting = hybridConfidenceWeighting
            // The user's threshold slider is the hybrid ball floor (library default 0.10).
            hybridPolicy.minimumBallConfidence = confidenceThreshold
            hybridPolicy.stayWithGroup = hybridStayWithGroup
            hybridDecision = hybridPolicy.update(candidates: ballsOnPitch(frame.candidates, at: frame.capturedAt), people: peopleOnPitch(peopleInPlay(frame.hybridPeople)),
                cameraCenter: frame.hybridCameraCenter, motionValid: frame.hybridMotionValid,
                timestamp: frame.capturedAt, now: now,
                imageAspectRatio: frame.imageSize.width / max(1, frame.imageSize.height))
            if let people = frame.hybridPeople {
                hybridPerformance = people.error ?? String(format: "球员/姿态 %.0f ms · 时延 %.0f ms",
                    people.analysisMilliseconds, (now - people.timestamp) * 1000)
            }
            let zoomed = useAutoZoom ? updateAutoZoom(timestamp: frame.capturedAt) : nil
            if let hybridDecision, frame.capturedAt - lastHybridLog >= 0.2 {
                recordingWriter?.append("hybridDecision", at: frame.capturedAt, value: hybridDecision)
                if let zoomed { recordingWriter?.append("autoZoom", at: frame.capturedAt, value: zoomed) }
                lastHybridLog = frame.capturedAt
            }
        }
        observation.update(candidates: ballsOnPitch(frame.candidates, at: frame.capturedAt), timestamp: frame.capturedAt,
                           now: now, minimumConfidence: confidenceThreshold,
                           displayMinimumConfidence: frame.profile.floor)
        let tracked = observation.trackedBall
        proposalBoxes = frame.candidates.filter { $0.confidence >= frame.profile.floor }
            .sorted { $0.confidence > $1.confidence }.prefix(12).map {
                CGRect(x: $0.x - $0.width / 2, y: $0.y - $0.height / 2, width: $0.width, height: $0.height)
            }
        scoredProposals = frame.candidates.filter { $0.confidence >= frame.profile.floor }.map(BallCandidateRecord.init)
        publishRawDetection()
        ballTrail = observation.points
        latestTrackedBall = tracked
        if let tracked {
            let accepted = tracked.detection
            latestTarget = BallTarget(x: tracked.x, y: tracked.y, confidence: accepted.confidence,
                                      timestamp: tracked.timestamp)
            ballMotionDescription = String(format: "画面速度（平滑）：水平 %+.0f %%/s · 垂直 %+.0f %%/s",
                                           tracked.velocityX * 100, tracked.velocityY * 100)
            ballMessage = String(format: "跟踪球 %.0f %% · 分析 %.0f ms", accepted.confidence * 100, frame.latency * 1000)
        } else {
            latestTarget = nil
            ballMotionDescription = "等待确认球的位置后计算速度"
            switch observation.status {
            case .rejected: ballMessage = "忽略了不合理的跳变，等待球的位置"
            case .confirming: ballMessage = "正在多帧确认球…"
            default: ballMessage = frame.box == nil ? "模型没有识别到球" : "没有超过阈值的确认位置"
            }
        }
        let rawScore: String
        if let raw = observation.rawDetection { rawScore = String(format: "原始 %.0f %%", raw.confidence * 100) }
        else if observation.selectionLocation != nil { rawScore = "选定目标不在画面中" }
        else { rawScore = "原始：没有球" }
        let trackingStatus: String
        if tracked != nil { trackingStatus = "跟踪已确认" }
        else if observation.status == .rejected { trackingStatus = "跳变已拒绝" }
        else if observation.status == .confirming { trackingStatus = "confirmation…" }
        else { trackingStatus = "等待跟踪" }
        detectionSummary = "\(frame.profile.title) · \(rawScore) · \(trackingStatus)"
        refreshAnticipatedTarget(now: now)
        if useHybrid, let decision = hybridDecision {
            ballTrail = decision.trail.map { BallTrailPoint(x: $0.x, y: $0.y, timestamp: frame.capturedAt) }
            if let accepted = decision.selectedBall {
                ballBox = CGRect(x: accepted.x - accepted.width / 2, y: accepted.y - accepted.height / 2,
                                 width: accepted.width, height: accepted.height)
                ballConfidence = accepted.confidence
            }
            detectionSummary = String(format: "%@ · 连续性 %.0f %% · 球 %.0f %%", decision.mode,
                decision.reliability * 100, decision.ballWeight * 100)
        }
        if autoHighlights, recordingState == .recording {
            // Camera-compensated in hybrid mode, so panning with the ball is not "speed".
            let ball: HybridVector? = useHybrid
                ? hybridDecision.flatMap { decision in
                    decision.measured && decision.ballWeight >= 0.85
                        ? decision.ballPoint.map { $0 + frame.hybridCameraCenter - HybridVector(0.5, 0.5) } : nil }
                : tracked.map { HybridVector($0.x, $0.y) }
            if let kind = highlightDetector.update(timestamp: frame.capturedAt, ball: ball) {
                addHighlight(kind, at: frame.capturedAt)
            }
        }
        let driver: CameraDriver = useHybrid
            ? (hybridDecision.map { $0.target == nil ? .none : ($0.ballWeight >= 0.5 ? .ball : .players) } ?? .none)
            : (latestTrackedBall != nil ? .ball : .none)
        if cameraDriver != driver { cameraDriver = driver }
        // Only a newly accepted measurement can supply a nonzero motor target.
        if isFollowing { followTick() }
    }

    /// One policy step per hybrid analysis while following; the device ramps smoothly.
    private func updateAutoZoom(timestamp: Double) -> RecordingAutoZoom? {
        guard isFollowing, let decision = hybridDecision, camera.isRunning,
              !camera.isZooming, !camera.isSwitchingCamera, !isChangingCamera else { return nil }
        if autoZoomBase == nil {
            let base = max(1, camera.zoomFactor)
            autoZoomBase = base
            autoZoom = AutoZoomPolicy(maximum: min(2, Double(camera.maximumZoom / base)))
        }
        guard let base = autoZoomBase else { return nil }
        let ball = decision.measured && decision.reliability >= 0.7 ? decision.ballPoint : nil
        let relative = autoZoom.step(timestamp: timestamp, ball: ball,
                                     feet: decision.people.map(\.foot), focus: decision.target)
        camera.rampAutoZoom(to: base * CGFloat(relative))
        return RecordingAutoZoom(factor: Double(base) * relative, base: Double(base),
                                 relative: relative, reason: autoZoom.reason)
    }

    func markHighlight() {
        addHighlight(.manual, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Times use the host clock, like videoStartPTS: time - videoStartPTS is the video position.
    private func addHighlight(_ kind: HighlightMarker.Kind, at timestamp: Double) {
        guard recordingState == .recording, let start = recordingStartPTS ?? recordingStartedHostTime,
              timestamp.isFinite else { return }
        let marker = HighlightMarker(time: max(0, timestamp - start), kind: kind)
        highlights.append(marker)
        highlightCount = highlights.count
        recordingWriter?.append("highlight", at: timestamp, value: marker)
        writeHighlights()
        appendLog(String(format: "回看标记：%@，第 %.1f 秒", marker.label, marker.time))
    }

    private func writeHighlights() {
        guard let directory = recordingDirectory else { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(highlights).write(to: directory.appendingPathComponent("highlights.json"), options: .atomic)
    }

    var hasAngleLimits: Bool { (leftYawLimit != nil && rightYawLimit != nil) || lowPitchLimit != nil }

    func setAngleLimit(_ side: AngleLimitSide) {
        guard let position = standPosition else { return }
        switch side {
        case .left: leftYawLimit = position.yaw
        case .right: rightYawLimit = position.yaw
        case .low: lowPitchLimit = position.pitch
        }
        appendLog(String(format: "角度限位：%@ 设为 %.1f°", side == .left ? "gauche" : side == .right ? "droite" : "basse",
                         (side == .low ? position.pitch : position.yaw) * 180 / .pi))
    }

    func clearAngleLimits(reason: String = "角度限位已清除。") {
        let had = leftYawLimit != nil || rightYawLimit != nil || lowPitchLimit != nil
        leftYawLimit = nil; rightYawLimit = nil; lowPitchLimit = nil
        if had { appendLog(reason) }
    }

    /// Outward velocity only is reduced, from the last reported stand angles. The last report is
    /// used even when old: a still stand may not stream positions, and blocking would trap it.
    private func limitedVelocity(_ raw: MotorVelocity) -> MotorVelocity {
        // Automatic zoom magnifies the image error; scale the command back so the motor gain stays the same.
        var velocity = raw
        if useAutoZoom, let base = autoZoomBase, camera.zoomFactor > base {
            let scale = Double(base / camera.zoomFactor)
            velocity = MotorVelocity(pitch: raw.pitch * scale, yaw: raw.yaw * scale)
        }
        var yaw = velocity.yaw, pitch = velocity.pitch
        if useAngleLimits, hasAngleLimits, let position = standPosition {
            if let left = leftYawLimit, let right = rightYawLimit {
                yaw = AngleLimits.clampYaw(velocity: yaw, yaw: position.yaw, limits: (left, right))
            }
            if let low = lowPitchLimit {
                // The follow policy lowers the camera with a positive error times this sign.
                pitch = AngleLimits.clampPitch(velocity: pitch, pitch: position.pitch, lowLimit: low,
                                               downSign: invertPitch ? -1 : 1)
            }
        }
        yaw = calibratedYaw(yaw)
        yaw = leashedYaw(yaw)
        return MotorVelocity(pitch: pitch, yaw: yaw)
    }

    /// Hybrid following: a pan driven by the players alone stays near the last ball direction
    /// (see PlayerPanLeash). Needs the phone's motion sensors; free without them.
    private func leashedYaw(_ yaw: Double) -> Double {
        guard useHybrid, isFollowing, let axis = attitude.axis() else { return yaw }
        let now = ProcessInfo.processInfo.systemUptime
        let ballDriving = (hybridDecision?.ballWeight ?? 0) >= 0.85 && hybridDecision?.ballPoint != nil
        let yawSign = invertYaw ? -1.0 : 1.0
        let rate = -yawSign * yaw
        let limited = panLeash.limit(azimuthRate: rate, azimuth: axis.azimuth, ballDriving: ballDriving, now: now)
        if abs(limited) < abs(rate) - 1e-6, now - lastLeashLog >= 3, let range = panLeash.range(now: now) {
            lastLeashLog = now
            appendLog(String(format: "按球员转动被限制在距最后一次看到球 %.0f° 以内。", range * 180 / .pi))
        }
        return -yawSign * limited
    }

    private func publishRawDetection() {
        selectionLocation = observation.selectionLocation
        ballBox = observation.rawDetection.map {
            CGRect(x: $0.x - $0.width / 2, y: $0.y - $0.height / 2, width: $0.width, height: $0.height)
        }
        ballConfidence = observation.rawDetection?.confidence
    }

    private func controlTarget(now: TimeInterval) -> BallTarget? {
        guard let tracked = latestTrackedBall else { return nil }
        if anticipateBall {
            return tracked.target(now: now, lead: anticipationSeconds)
        }
        return latestTarget
    }

    private func refreshAnticipatedTarget(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard anticipateBall, let tracked = latestTrackedBall, tracked.hasVelocity,
              let target = tracked.target(now: now, lead: anticipationSeconds) else {
            anticipatedTarget = nil
            return
        }
        anticipatedTarget = BallTrailPoint(x: target.x, y: target.y, timestamp: tracked.timestamp)
    }

    private func clearBallObservation() {
        hybridPolicy.reset(); hybridDecision = nil; hybridReference = nil
        scoredProposals = []
        latestTarget = nil
        latestTrackedBall = nil
        anticipatedTarget = nil
        ballBox = nil
        ballConfidence = nil
        proposalBoxes = []
        selectionLocation = nil
        observation.reset()
        detectionSummary = "识别模型等待中"
        ballTrail = []
        ballMotionDescription = "等待画面速度数据"
        if cameraDriver != .none { cameraDriver = .none }
    }

    private func resetDetectionMetrics() {
        lastAnalysisArrival = nil
        lastDetectionTime = nil
        detectionPerformance = "正在测量分析速度…"
        detectionDiagnostic = "等待第一次分析"
    }

    // Expire the overlay even when motor following is stopped or capture stalls.
    private func expireStaleObservation() {
        let now = ProcessInfo.processInfo.systemUptime
        observation.expire(now: now)
        if !useHybrid { publishRawDetection() }
        if let time = lastDetectionTime, now - time > policy.maximumAge {
            clearBallObservation()
            ballMessage = "识别中断，等待新画面"
        }
        if !useHybrid && ballTrail != observation.points { ballTrail = observation.points }
        if let target = latestTarget, now - target.timestamp > policy.maximumAge {
            clearBallObservation()
            ballMessage = "识别中断，等待新画面"
        }
        refreshAnticipatedTarget(now: now)
        if let arrival = lastAnalysisArrival, now - arrival > 1 {
            detectionPerformance = "分析已中断"
        }
    }

    func selectBall(_ point: CGPoint) {
        guard camera.isRunning, !isChangingCamera, !camera.isSwitchingCamera else { return }
        if useHybrid { hybridPolicy.selectBall(HybridVector(point.x, point.y)); hybridDecision = nil }
        observation.selectBall(x: point.x, y: point.y)
        latestTarget = nil; latestTrackedBall = nil; anticipatedTarget = nil
        ballTrail = []; policy.reset()
        publishRawDetection()
        detectionSummary = "已选定球 · 等待确认"
        if isFollowing { followTick() }
    }

    func clearBallSelection() {
        clearBallObservation()
        policy.reset()
        if isFollowing { followTick() }
    }

    func setDetectorProfile(_ profile: BallDetectorProfile) {
        camera.setDetectorProfile(profile)
        UserDefaults.standard.set(profile.rawValue, forKey: "pitchlens.detectorProfile")
        appendLog("模型：\(profile.title) · \(profile.description)")
        logRecordingConfiguration()
    }

    func setCameraFacing(_ facing: CameraFacing) async {
        guard !isRecordingMatch else { recordingMessage = "请先停止录像再切换摄像头。"; return }
        guard facing != camera.facing, !isChangingCamera, !camera.isSwitchingCamera else { return }
        isChangingCamera = true
        defer { isChangingCamera = false }
        stop(message: "摄像头已更改，请重新开始跟拍")
        autoZoomBase = nil
        await controller?.waitUntilIdle()
        guard isActive else { return }
        await camera.setFacing(facing)
        appendLog("摄像头：\(camera.facing.title)")
    }

    func startRecording() {
        guard canRecord else { return }
        recordingState = .starting
        recordingDuration = 0
        recordingMessage = "正在准备录制…"
        recordingInterrupted = false
        recordingStartPTS = nil
        recordingHasAudio = false
        recordingStartedHostTime = nil
        recordingStartedAt = Date()
        recordingRotation = camera.rotationAngle
        recordingFacing = camera.facing.rawValue
        recordingSessionLabel = session?.summary
        highlights = []; highlightCount = 0; highlightDetector.reset()
        let id = UUID().uuidString
        recordingID = id
        Task { [weak self] in
            guard let self else { return }
            do {
                let directory = try MatchRecording.rootDirectory().appendingPathComponent(id, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                self.recordingDirectory = directory
                self.recordingWriter = try MatchLogWriter(url: directory.appendingPathComponent("events.jsonl"))
                self.recordingWriter?.append("configuration", at: ProcessInfo.processInfo.systemUptime,
                    value: self.recordingConfiguration)
                self.recordingWriter?.append("trackingMode", at: ProcessInfo.processInfo.systemUptime,
                    value: ["mode": self.useHybrid ? "hybrid" : "ball"])
                if let pitch = self.pitchCalibration {
                    self.recordingWriter?.append("pitchCalibration", at: ProcessInfo.processInfo.systemUptime, value: pitch)
                }
                let initial = MatchRecording(id: id, startedAt: self.recordingStartedAt, durationSeconds: 0,
                    directory: directory, hasAudio: false, interrupted: true,
                    error: "录制在完成前中断，文件可能不完整。",
            sessionLabel: self.recordingSessionLabel)
                try self.writeRecordingReport(initial, logs: MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil))
                let delegate = MovieRecordingDelegate(onStart: { [weak self] pts in
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingID == id else { return }
                        // Same host clock as the analysis timestamps (see BallDetector.captureSession).
                        let pts = pts.map { self.camera.hostSeconds(captureSeconds: $0) }
                        self.recordingStartPTS = pts
                        if let pts { self.recordingWriter?.setVideoStartPTS(pts) }
                        self.recordingStartedHostTime = ProcessInfo.processInfo.systemUptime
                        self.writeRecoveryReport(id: id)
                        if self.recordingState == .stopping { self.camera.stopMovie(); return }
                        self.recordingState = .recording
                        self.recordingMessage = "正在录制"
                        self.appendLog("视频已开始，初始时间戳 \(pts.map { String(format: "%.6f", $0) } ?? "无")。")
                        self.recordingTimer = Task { [weak self] in
                            while !Task.isCancelled {
                                guard let self, self.recordingState == .recording,
                                      let began = self.recordingStartedHostTime else { return }
                                self.recordingDuration = ProcessInfo.processInfo.systemUptime - began
                                if Int(self.recordingDuration) % 10 == 0 { self.writeRecoveryReport(id: id) }
                                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            }
                        }
                    }
                }, onFinish: { [weak self] error, successful in
                    Task { @MainActor [weak self] in await self?.finishRecording(id: id, error: error, successful: successful) }
                })
                let hasAudio = try await self.camera.startMovie(to: directory.appendingPathComponent("match.mov"), delegate: delegate)
                guard self.recordingID == id else { return }
                self.recordingHasAudio = hasAudio
                self.writeRecoveryReport(id: id)
                if self.recordingState == .stopping { self.camera.stopMovie() }
            } catch {
                await self.finishRecording(id: id, error: error.localizedDescription, successful: false)
            }
        }
    }

    func stopRecording(interrupted: Bool = false) {
        guard isRecordingMatch else { return }
        recordingInterrupted = recordingInterrupted || interrupted
        recordingState = .stopping
        recordingMessage = "正在保存视频…"
        recordingTimer?.cancel()
        if recordingBackgroundTask == .invalid {
            recordingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "完成比赛录制") { [weak self] in
                Task { @MainActor [weak self] in self?.camera.stopMovie() }
            }
        }
        camera.stopMovie()
    }

    private var recordingConfiguration: RecordingConfiguration {
        RecordingConfiguration(profile: camera.detectorProfile.description, speedRadiansPerSecond: speed,
            confidenceThreshold: confidenceThreshold, centerTolerance: deadZone,
            anticipationSeconds: anticipateBall ? anticipationSeconds : 0, following: isFollowing,
            invertYaw: invertYaw, invertPitch: invertPitch,
            localSearchWindow: useLocalSearchWindow ? true : nil,
            ignoreStaticCandidates: ignoreStaticCandidates ? true : nil,
            shortExposure: useShortExposure ? true : nil,
            hybridConfidenceWeighting: hybridConfidenceWeighting ? true : nil,
            hybridBallFloor: useHybrid ? confidenceThreshold : nil,
            hybridStayWithGroup: hybridStayWithGroup ? true : nil,
            angleLimits: useAngleLimits ? true : nil,
            autoZoom: useAutoZoom ? true : nil,
            autoHighlights: autoHighlights ? true : nil,
            sessionMode: session?.mode.rawValue, matchFormat: session?.matchFormat,
            coverage: session?.coverage?.rawValue, cityStade: session?.cityStade)
    }

    // MARK: Session presets

    /// Settings a preset changed, with the values it set: on exit each one is restored only if
    /// the user did not change it meanwhile. Persisted so a killed app restores them at launch.
    private struct PresetBackup: Codable {
        var useHybrid: Bool, stayWithGroup: Bool
        var presetHybrid: Bool, presetStayWithGroup: Bool
    }
    private static let presetBackupKey = "pitchlens.presetBackup"

    func beginSession(_ setup: SessionSetup) {
        endSession(restoreLens: false)
        session = setup
        let ultraWide = setup.prefersUltraWide
        Task { await camera.setUltraWide(ultraWide) }
        if ultraWide { appendLog("会话：已请求超广角镜头（0.5x）。") }
        if let preset = setup.preset {
            let backup = PresetBackup(useHybrid: useHybrid, stayWithGroup: hybridStayWithGroup,
                presetHybrid: preset.useHybrid, presetStayWithGroup: preset.stayWithGroup)
            if let data = try? JSONEncoder().encode(backup) { UserDefaults.standard.set(data, forKey: Self.presetBackupKey) }
            useHybrid = preset.useHybrid
            hybridStayWithGroup = preset.stayWithGroup
        }
        appendLog("会话：\(setup.summary)\(setup.preset.map { " · 混合模式 \($0.useHybrid ? "是" : "否")，跟住人群 \($0.stayWithGroup ? "是" : "否")" } ?? " · 设置未变")")
        logRecordingConfiguration()
    }

    func endSession(restoreLens: Bool = true) {
        clearCalibration()
        pitchNotice = nil
        if restoreLens { Task { await camera.setUltraWide(false) } }
        if let data = UserDefaults.standard.data(forKey: Self.presetBackupKey),
           let backup = try? JSONDecoder().decode(PresetBackup.self, from: data) {
            UserDefaults.standard.removeObject(forKey: Self.presetBackupKey)
            if useHybrid == backup.presetHybrid { useHybrid = backup.useHybrid }
            if hybridStayWithGroup == backup.presetStayWithGroup { hybridStayWithGroup = backup.stayWithGroup }
            appendLog("会话结束：已恢复高级设置。")
        }
        if session != nil { session = nil; logRecordingConfiguration() }
    }

    /// At launch (observers do not run in init): restore stored settings left by an interrupted session.
    private static func restorePresetBackup() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: presetBackupKey),
              let backup = try? JSONDecoder().decode(PresetBackup.self, from: data) else { return }
        defaults.removeObject(forKey: presetBackupKey)
        if (defaults.object(forKey: "pitchlens.useHybrid") as? Bool ?? true) == backup.presetHybrid {
            defaults.set(backup.useHybrid, forKey: "pitchlens.useHybrid")
        }
        if (defaults.object(forKey: "pitchlens.hybridStayWithGroup") as? Bool ?? false) == backup.presetStayWithGroup {
            defaults.set(backup.stayWithGroup, forKey: "pitchlens.hybridStayWithGroup")
        }
    }

    /// UI events worth keeping in the shared log (font fallback, navigation).
    func note(_ message: String) { appendLog(message) }

    private func applyLocalSearchWindow() {
        camera.setLocalSearchWindow(enabled: useLocalSearchWindow, followThreshold: confidenceThreshold)
    }

    private func logRecordingConfiguration() {
        recordingWriter?.append("configuration", at: ProcessInfo.processInfo.systemUptime, value: recordingConfiguration)
    }

    private func writeRecoveryReport(id: String) {
        guard recordingID == id, let directory = recordingDirectory else { return }
        let recoverable = MatchRecording(id: id, startedAt: recordingStartedAt, durationSeconds: recordingDuration,
            directory: directory, hasAudio: recordingHasAudio, interrupted: true,
            error: "录制在完成前中断，文件可能不完整。",
            sessionLabel: recordingSessionLabel)
        try? writeRecordingReport(recoverable, logs: MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil))
    }

    private func writeRecordingReport(_ recording: MatchRecording, logs: MatchLogSummary) throws {
        let report = MatchRecordingReport(recording: recording,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
            camera: recordingFacing, videoRotation: recordingRotation, videoStartPTS: recordingStartPTS,
            logs: logs, notes: [
                "Video and audio are written independently of the Vision inference queue.",
                "Since build 45, analysis timestamps and videoStartPTS use the host clock (seconds since boot), converted from the capture clock; subtract videoStartPTS to align boxes with the video. With audio the video follows the microphone clock, so the alignment can drift by about 0.1 s over 30 min.",
                "Logs contain received analyses, not a detection for every encoded video frame. Boxes use normalized centers and the per-frame upright rotation.",
                "hybridDecision events include continuity, ball weight, selected target, player skeletons and orientation hypotheses. They are limited to 5 events per second and keep their capture timestamps.",
                "Recording orientation is fixed at start; preview orientation may change. Compressed video pixels may differ from original analyzed camera pixels.",
                "Disk writes are streamed with a bounded queue; dropped log events are counted. No recording is uploaded automatically."
            ])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: recording.reportURL, options: .atomic)
    }

    private func finishRecording(id: String, error: String?, successful: Bool) async {
        guard recordingID == id else { return }
        // Claim this completion before awaiting to prevent duplicate callbacks.
        recordingID = nil
        recordingState = .stopping
        recordingTimer?.cancel(); recordingTimer = nil
        appendLog(error.map { "视频结束：\($0)" } ?? "视频已停止。")
        writeHighlights()
        let summary = await recordingWriter?.finish() ?? MatchLogSummary(writtenEvents: 0, droppedEvents: 0, error: nil)
        recordingWriter = nil
        if let directory = recordingDirectory {
            let asset = AVURLAsset(url: directory.appendingPathComponent("match.mov"))
            let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
            let audioTracks = try? await asset.loadTracks(withMediaType: .audio)
            let measured = duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? recordingDuration
            let recording = MatchRecording(id: id, startedAt: recordingStartedAt, durationSeconds: measured,
                directory: directory, hasAudio: audioTracks.map { !$0.isEmpty } ?? recordingHasAudio,
                interrupted: recordingInterrupted || !successful || error != nil, error: error ?? summary.error,
                sessionLabel: recordingSessionLabel)
            do {
                try writeRecordingReport(recording, logs: summary)
                recordings = MatchRecording.stored()
                recordingMessage = successful ? "视频和日志已保存\(recording.hasAudio ? "（有声音）" : "（无声音）")。"
                    : "录制中断：\(error ?? "请查看日志")。文件已保留。"
                if let error = summary.error { recordingMessage += " 日志不完整：\(error)" }
            } catch { recordingMessage = "视频已保留，最终日志不完整：\(error.localizedDescription)" }
        }
        recordingDirectory = nil
        recordingState = .idle
        if recordingBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(recordingBackgroundTask)
            recordingBackgroundTask = .invalid
        }
    }

    func captureDiagnosticFrame() async {
        guard !isCapturing, !isRecordingMatch else { return }
        stop()
        isCapturing = true
        captureMessage = "正在截取分析画面…"
        defer { isCapturing = false }
        do {
            let snapshot = try await camera.captureDiagnosticFrame()
            diagnosticSnapshot = snapshot
            diagnosticImage = UIImage(contentsOfFile: snapshot.imageURL.path)
            captureMessage = "截图已保存，画面和分析结果来自同一时刻。"
            appendLog("Capture diagnostic : \(snapshot.frame.profile.title), angle \(snapshot.frame.rotationAngle)°, score \(snapshot.frame.confidence), fichier \(snapshot.imageURL.lastPathComponent).")
        } catch {
            captureMessage = error.localizedDescription
            appendLog("失败：诊断截图出错 \(error)")
        }
    }

    private func followTick() {
        let now = ProcessInfo.processInfo.systemUptime
        policy.deadZone = deadZone
        policy.maximumSpeed = speed
        policy.minimumConfidence = useHybrid ? 0 : confidenceThreshold
        policy.invertYaw = invertYaw
        policy.invertPitch = invertPitch
        let hybridTarget = useHybrid ? hybridDecision?.motorTarget(now: now) : nil
        let fresh = useHybrid ? hybridTarget != nil : (latestTarget.map { now - $0.timestamp <= policy.maximumAge && $0.confidence >= confidenceThreshold } ?? false)
        if !fresh && !useHybrid {
            latestTarget = nil
            latestTrackedBall = nil
            anticipatedTarget = nil
            if let time = lastDetectionTime, now - time > policy.maximumAge { ballMessage = "识别中断，速度归零" }
        }
        let target = useHybrid ? hybridTarget : (fresh ? controlTarget(now: now) : nil)
        let velocity = limitedVelocity(policy.velocity(for: target, now: now))
        followVelocity = velocity
        commandHistory.append((now, hypot(velocity.pitch, velocity.yaw)))
        commandHistory.removeAll { now - $0.time > 3 }
        recordingWriter?.append("motorCommand", at: now,
            value: RecordingMotorCommand(pitch: velocity.pitch, yaw: velocity.yaw, maximumSpeed: speed))
        let tolerance = min(0.10, max(0, deadZone))
        let centered = target.map {
            abs($0.x - 0.5) <= tolerance && abs($0.y - 0.5) <= tolerance
        } ?? false
        if useHybrid {
            followMessage = fresh ? (hybridDecision?.mode ?? "混合跟拍") : "近期没有线索，停止转动"
        } else if !fresh {
            followMessage = "丢球，停止转动"
        } else {
            followMessage = centered ? "球已居中" : (anticipateBall ? "预判后重新居中" : "平滑地把球居中")
        }
        if controller?.updateFollowingVelocity(velocity) != true {
            cancelFollowing(message: "指令被拒绝，请重新开启手动控制")
            appendLog(followMessage)
        }
    }

    func zoomCamera(_ factor: CGFloat, state: UIGestureRecognizer.State) {
        guard camera.isRunning, !isChangingCamera else { return }
        if state == .began {
            // 18 Nov 2026: a pinch at 14:03 stopped following for 2 min 20 s. It now resumes after the gesture.
            resumeAfterZoom = isFollowing || resumeRequestedAt != nil
            stop(message: resumeAfterZoom ? "手动变焦中，手势结束后恢复跟拍" : "手动变焦")
            clearBallObservation(); detectorReady = false
            camera.beginZoom()
        }
        guard camera.isZooming else { return }
        camera.setZoom(factor)
        if state == .ended || state == .cancelled || state == .failed {
            camera.endZoom { [weak self] actual in
                guard let self else { return }
                self.clearBallObservation(); self.detectorReady = false
                // The pinch overrides automatic zoom; its result is the new wide base.
                self.autoZoomBase = nil
                self.appendLog(String(format: "手动变焦 %.2fx，等待新的分析。",actual))
                if self.resumeAfterZoom {
                    self.resumeAfterZoom = false
                    self.resumeRequestedAt = ProcessInfo.processInfo.systemUptime
                }
            }
        }
    }

    enum Direction { case left, right, up, down }

    func move(_ direction: Direction) {
        guard canMove else { return }
        let yawSign = invertYaw ? -1.0 : 1.0
        let pitchSign = invertPitch ? -1.0 : 1.0
        let velocity: MotorVelocity
        switch direction {
        case .left: velocity = MotorVelocity(yaw: -speed * yawSign)
        case .right: velocity = MotorVelocity(yaw: speed * yawSign)
        case .up: velocity = MotorVelocity(pitch: -speed * pitchSign)
        case .down: velocity = MotorVelocity(pitch: speed * pitchSign)
        }
        controller?.pulse(velocity, duration: .milliseconds(Int64(pulseSeconds * 1_000)))
    }

    var diagnosticText: String {
        let header = "PitchLens DockKit\niOS: \(Self.osVersion)\n云台：\(accessoryName ?? "无")\n硬件：\(hardware)\n固件：\(firmware)\n限位：\(limitsDescription)\n遥测：\(telemetry)\n识别：\(ballMessage)\n跟拍：\(followMessage)\n中心容差：\(deadZone)，阈值：\(confidenceThreshold)，速度：\(speed)\n"
        return header + logs.map { "\($0.date.formatted(date: .omitted, time: .standard)) \($0.message)" }.joined(separator: "\n")
    }

    private func attach(_ accessory: DockAccessory) {
        self.accessory = accessory
        accessoryName = accessory.identifier.name
        hardware = accessory.hardwareModel ?? "未提供"
        firmware = accessory.firmwareVersion ?? "未提供"
        connectionMessage = "Osmo 已连接"
        standPosition = nil
        clearAngleLimits(reason: "新连接：角度限位已清除，需要重新设置。")
        appendLog(String(format: "监听 %.1f 秒后连接成功：", ProcessInfo.processInfo.systemUptime - listenStartedAt)
                  + "\(accessory.identifier.name)，型号 \(hardware)，固件 \(firmware)。")
        triggerWatchEnabled = true
        do {
            let limits = try accessory.limits
            limitsDescription = "pitch: \(String(describing: limits.pitch)); yaw: \(String(describing: limits.yaw))"
            appendLog("云台报告的限位：\(limitsDescription)")
        } catch {
            limitsDescription = "不可用"
            appendLog("无法读取限位：\(error)")
        }
        let newController = MotorController(transport: DockKitTransport(accessory: accessory))
        let connectionEpoch = epoch
        newController.onStatus = { [weak self] status in
            guard let self, self.epoch == connectionEpoch else { return }
            self.motorStatus = status
            if status == .failed {
                if self.isFollowing || self.remotePause != nil || self.resumeRequestedAt != nil {
                    self.resumeRequestedAt = nil
                    self.remotePause = .recovery
                    self.remotePauseSince = ProcessInfo.processInfo.systemUptime
                }
                self.cancelFollowing(message: "DockKit 出错，请查看日志")
            } else if status == .closed {
                self.cancelFollowing(message: self.isFollowing ? "指令已暂停，请重新开始跟拍" : self.followMessage)
            }
        }
        newController.onLog = { [weak self] message in self?.appendLog(message) }
        controller = newController
        newController.prepareManualControl()
        observeMotion(accessory, token: connectionEpoch)
    }

    private func detach() async {
        clearRemote()
        cancelFollowing(message: isFollowing ? "Osmo 已断开，请重新开始跟拍" : followMessage)
        clearBallObservation()
        telemetryTask?.cancel()
        telemetryTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        let previous = controller
        previous?.close()
        accessory = nil
        accessoryName = nil
        motorStatus = .unprepared
        telemetry = "未收到遥测数据"
        standPosition = nil
        clearAngleLimits(reason: "Osmo 已断开：角度限位已清除。")
        await previous?.waitUntilIdle()
        // A foreground transition may have already replaced this controller.
        if controller === previous { controller = nil }
    }

    private func observeMotion(_ accessory: DockAccessory, token: UUID) {
        telemetry = "等待遥测数据"
        telemetryTask = Task { [weak self] in
            do {
                var lastLog = Date.distantPast
                for await state in try accessory.motionStates {
                    guard let self, self.epoch == token, self.accessory == accessory,
                          !Task.isCancelled else { break }
                    let position = state.angularPositions
                    let velocity = state.angularVelocities
                    if position.x.isFinite, position.y.isFinite {
                        self.standPosition = (position.x, position.y)
                        let now = ProcessInfo.processInfo.systemUptime
                        self.motionHistory.append((now, position.x, position.y))
                        self.motionHistory.removeAll { now - $0.time > 3 }
                    }
                    self.telemetry = String(format: "角度：俯仰 %.1f° / 偏航 %.1f°\n速度：俯仰 %.3f / 偏航 %.3f rad/s",
                                            position.x * 180 / .pi, position.y * 180 / .pi, velocity.x, velocity.y)
                    if let error = state.error { self.appendLog("遥测出错：\(error)") }
                    if Date().timeIntervalSince(lastLog) >= 1 {
                        self.appendLog("遥测：\(self.telemetry.replacingOccurrences(of: "\n", with: "; "))")
                        lastLog = Date()
                    }
                }
            } catch {
                guard let self, self.epoch == token, self.accessory == accessory,
                      !Task.isCancelled else { return }
                self.telemetry = "此云台不支持遥测"
                self.appendLog("失败：遥测出错 \(error)")
            }
        }
    }

    private func observeEvents(_ accessory: DockAccessory, token: UUID) {
        eventsTask = Task { [weak self] in
            do {
                for await event in try accessory.accessoryEvents {
                    guard let self, self.epoch == token, self.accessory == accessory, !Task.isCancelled else { break }
                    self.appendLog("Osmo 事件：\(event)")
                }
            } catch {
                guard let self, self.epoch == token, !Task.isCancelled else { return }
                self.appendLog("无法获取 Osmo 事件：\(error)")
            }
        }
    }

    private func clearRemote() {
        remotePause = nil
        resumeRequestedAt = nil
        recoveryAttempts = 0
    }

    /// The Osmo announced itself again while attached: commands usually fail until it does it once
    /// more, so a pending retry runs now and a failed motor is taken back.
    private func handleRedock() {
        appendLog("DockKit 重新发现 Osmo，重新获取控制。")
        guard let controller else { return }
        if remotePause == .recovery { remotePauseSince = -Double.infinity }
        else if motorStatus == .failed || motorStatus == .unprepared, resumeRequestedAt == nil {
            lastIdleRetry = ProcessInfo.processInfo.systemUptime
            controller.prepareManualControl()
        }
    }

    /// Net angle travelled by the stand over the last `window` seconds (radians), nil without fresh telemetry.
    private func measuredTravel(now: TimeInterval, window: TimeInterval) -> Double? {
        guard let last = motionHistory.last, now - last.time < 0.4,
              let first = motionHistory.first(where: { $0.time >= now - window }),
              last.time - first.time >= window * 0.6 else { return nil }
        // Telemetry angles jump by 360° (pitch −355° for +5°): compare wrapped differences.
        return hypot(PlayerPanLeash.wrapped(last.pitch - first.pitch), PlayerPanLeash.wrapped(last.yaw - first.yaw))
    }

    /// Runs every 100 ms. The Osmo can take over: its trigger toggles DockKit tracking (seen as
    /// system tracking switched back on), its joystick moves the stand beyond what the app commanded,
    /// and a DockKit error stops the commands. Following pauses, then resumes on its own.
    private func superviseRemote() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isActive else { return }
        guard let controller, accessory != nil else {
            clearRemote()
            return
        }
        // Trigger watch (polling DockKit's system tracking state) and the Osmo event stream are off:
        // with them on (builds 40–41) the Osmo undocked by itself about 6 s after each connection.
        // Joystick: journal only for now (a pause on this signal stopped following for nothing).
        if isFollowing, now - lastDriftLog >= 2, let travel = measuredTravel(now: now, window: 0.6) {
            let commanded = commandHistory.filter { $0.time >= now - 0.6 }.reduce(0) { $0 + $1.speed * 0.1 }
            if travel - commanded > 8 * .pi / 180 {
                lastDriftLog = now
                appendLog(String(format: "云台偏差：实际转了 %.1f°，指令要求 %.1f°（0.6 秒内）。",
                                 travel * 180 / .pi, commanded * 180 / .pi))
            }
        }
        // After an error the Osmo often re-announces itself (« Docked ») and refuses commands
        // (notSupportedByDevice) for 1 to 25 s, then accepts them again (18 Nov 2026): retry
        // without limit, every 1 to 3 s, until following runs again or the user pauses.
        if remotePause == .recovery, now - remotePauseSince >= min(3, Double(max(1, recoveryAttempts))) {
            remotePause = nil
            recoveryAttempts += 1
            appendLog(recoveryAttempts == 1 ? "跟拍中 DockKit 出错：正在重新获取控制并恢复跟拍。"
                                            : "Osmo 还没准备好：第 \(recoveryAttempts) 次重试。")
            followMessage = "Osmo 正在重连，跟拍会自动恢复"
            controller.prepareManualControl()
            resumeRequestedAt = now
        }
        // Not following: take control back quietly, so the arrows and the next « Suivre » work.
        if motorStatus == .failed, remotePause == nil, resumeRequestedAt == nil, now - lastIdleRetry >= 3 {
            lastIdleRetry = now
            controller.prepareManualControl()
        }
        if motorStatus == .ready, !isFollowing, now - lastKeepAlive >= 1, controller.keepAlive() {
            lastKeepAlive = now
        }
        if let requested = resumeRequestedAt {
            if isFollowing {
                resumeRequestedAt = nil
                recoveryAttempts = 0
            } else if canFollow {
                resumeRequestedAt = nil
                recoveryAttempts = 0
                startFollowing()
            } else if now - requested > 5 {
                resumeRequestedAt = nil
                followMessage = "无法恢复：\(followStartBlocker ?? "云台状态") ；请点「跟拍」"
                appendLog(followMessage)
            }
        }
    }

    private static func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: "pitchlens." + key)
    }

    private func appendLog(_ message: String) {
        eventLogger.info("\(message, privacy: .public)")
        recordingWriter?.append("event", at: ProcessInfo.processInfo.systemUptime, value: message)
        journal.write(message)
        logs.append(LogEntry(message: message))
        if logs.count > 250 { logs.removeFirst(logs.count - 250) }
    }

    private static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

// MARK: Pitch calibration

extension DockKitModel {
    /// Back camera with motion sensors: the only setup where the image direction is known.
    var canCalibrate: Bool { attitude.isAvailable && camera.facing == .back && camera.fieldOfView > 0 }

    /// Match on one half: the camera stands behind a goal, so the marks are its goal then the far one.
    var calibratesBehindGoal: Bool { session?.coverage == .half }

    func cameraPose(at time: Double? = nil) -> CameraPose? {
        let size = camera.imageSize
        guard let axis = attitude.axis(at: time),
              let focal = CameraPose.focal(longSideFieldOfViewDegrees: camera.fieldOfView, zoom: Double(camera.zoomFactor),
                                           width: size.width, height: size.height) else { return nil }
        return CameraPose(axis: axis, focal: focal, width: size.width, height: size.height)
    }

    func beginCalibration() {
        guard canCalibrate else {
            calibrationMessage = "无法标定：需要后置摄像头和运动传感器。"
            return
        }
        if isFollowing { stop(message: "正在标定") }
        calibrationRays = []
        pendingCalibration = nil
        pitchRevealStart = nil
        pitchNotice = nil
        calibrationStep = .leftGoal
        calibrationMessage = calibratesBehindGoal
            ? "你面前的球门：点两根门柱之间的中点、球门接触地面的位置。不要移动位置。"
            : "点两根门柱之间的中点、球门接触地面的位置。不要移动位置。"
        startPitchLines()
        appendLog(calibratesBehindGoal ? "开始标定球场（球门后机位）。" : "开始标定球场。")
    }

    /// From the home screen: the camera may still be starting, so wait for it (5 s at most).
    func beginCalibrationWhenReady() {
        calibrationWaitTask?.cancel()
        calibrationWaitTask = Task { [weak self] in
            for _ in 0..<50 {
                guard let self, !Task.isCancelled else { return }
                if self.canCalibrate { self.beginCalibration(); return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            self?.beginCalibration()  // reports why it is unavailable
        }
    }

    /// Taps go to the calibration while it runs, otherwise to the ball selection.
    func handlePreviewTap(_ point: CGPoint) {
        switch calibrationStep {
        case .leftGoal, .rightGoal: markCalibrationPoint(point)
        case .review: break
        case .idle: selectBall(point)
        }
    }

    private func markCalibrationPoint(_ point: CGPoint) {
        guard let pose = cameraPose() else {
            calibrationMessage = "手机方向未知，请稍后再试。"
            return
        }
        let ray = pose.ray(HybridVector(Double(point.x), Double(point.y)))
        guard PitchCalibration.ground(ray) != nil else {
            calibrationMessage = "这个点在地平线以上，请点地面。"
            return
        }
        calibrationRays.append(ray)
        if calibrationRays.count == 1 {
            calibrationStep = .rightGoal
            calibrationMessage = calibratesBehindGoal
                ? "已记录你这边的球门。原地对准对面球门，点它底部的中点（需要时可以放大）。"
                : "已记录左边球门。原地转向另一个球门。"
        } else { finishMarks() }
    }

    private func finishMarks() {
        let halfMode = calibratesBehindGoal
        guard calibrationRays.count == 2,
              let pitch = PitchCalibration.fromGoals(calibrationRays[0], calibrationRays[1], preferBehindGoal: halfMode) else {
            calibrationRays = []
            calibrationStep = .leftGoal
            calibrationMessage = halfMode
                ? "这两个点无法构成球场，请从你这边的球门重新开始。"
                : "这两个点无法构成球场，请从左边球门重新开始。"
            appendLog("球场标定失败：两个点不一致。")
            return
        }
        // The model follows the goals' directions, not the menu: behind a goal or on a touchline.
        let behindGoal = pitch.behindGoal
        pendingCalibration = pitch
        pitchRevealStart = ProcessInfo.processInfo.systemUptime
        calibrationStep = .review
        calibrationMessage = behindGoal
            ? "宽度是按长度估算的：请检查边线，然后确认。"
            : (halfMode ? "相机在边线：宽度根据你的位置测得。检查线条后确认。"
                        : "转动手机看到整个球场后确认。")
        let (length, width) = behindGoal ? (2 * pitch.halfWidth, 2 * pitch.halfLength) : (2 * pitch.halfLength, 2 * pitch.halfWidth)
        appendLog(String(format: "标定结果（%@）：长 %.1f，宽 %.1f（以相机高度为单位），球门顺序 %@。",
                         behindGoal ? "球门后" : "边线", length, width, pitch.goalsInOrder ? "oui" : "non"))
        refreshPitchLines()
    }

    func acceptCalibration() {
        guard let pitch = pendingCalibration else { return }
        pitchCalibration = pitch
        pendingCalibration = nil
        calibrationStep = .idle
        calibrationMessage = ""
        pitchFilterCounts = (0, 0)
        pitchFilterSuspended = false
        nearlyEmptyPitchWindows = 0
        pitchNotice = nil
        recordingWriter?.append("pitchCalibration", at: ProcessInfo.processInfo.systemUptime, value: pitch)
        appendLog("标定已确认：忽略场外人员，镜头不会转过球门。")
        refreshPitchLines()
    }

    /// Leaves the marking; a calibration accepted before stays in use.
    func cancelCalibration() {
        calibrationWaitTask?.cancel()
        calibrationRays = []
        pendingCalibration = nil
        calibrationStep = .idle
        calibrationMessage = ""
        if pitchCalibration == nil { stopPitchLines() } else { refreshPitchLines() }
    }

    /// The user removes the pitch: following goes on without it.
    func removeCalibration() {
        clearCalibration()
        pitchNotice = nil
    }

    func clearCalibration() {
        let had = pitchCalibration != nil || calibrationStep != .idle
        cancelCalibration()
        pitchCalibration = nil
        pitchFilterSuspended = false
        nearlyEmptyPitchWindows = 0
        stopPitchLines()
        if had { appendLog("球场标定已清除。") }
    }

    private func startPitchLines() {
        pitchLinesTask?.cancel()
        pitchLinesTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshPitchLines()
                do { try await Task.sleep(for: .milliseconds(66)) } catch { return }
            }
        }
    }

    private func stopPitchLines() {
        pitchLinesTask?.cancel(); pitchLinesTask = nil
        pitchLines = []
    }

    /// Lines of the calibration under review, or of the accepted one, drawn from the current attitude.
    /// Each ground segment is subdivided so the parts behind the camera can be dropped.
    private func refreshPitchLines() {
        guard let pose = cameraPose() else {
            if !pitchLines.isEmpty { pitchLines = [] }
            return
        }
        var lines: [[CGPoint]] = []
        // A cross on each goal already marked, so the first tap stays visible while turning.
        for ray in calibrationStep.marking ? calibrationRays : [] {
            guard let ground = PitchCalibration.ground(ray),
                  let p = pose.project(PitchCalibration.direction(to: ground)) else { continue }
            let r = 0.018
            lines.append([CGPoint(x: p.x - r, y: p.y - r), CGPoint(x: p.x + r, y: p.y + r)])
            lines.append([CGPoint(x: p.x - r, y: p.y + r), CGPoint(x: p.x + r, y: p.y - r)])
        }
        guard let pitch = pendingCalibration ?? pitchCalibration else { pitchLines = lines; return }
        if pitchLinesTask == nil { startPitchLines() }
        // The markings draw themselves over 1.5 s after the second tap.
        let reveal = pitchRevealStart.map { min(1, (ProcessInfo.processInfo.systemUptime - $0) / 1.5) } ?? 1
        for full in pitch.markings() {
            let polyline = reveal >= 1 ? full : Array(full.prefix(max(2, Int(ceil(Double(full.count) * reveal)))))
            var current: [CGPoint] = []
            for (a, b) in zip(polyline, polyline.dropFirst()) {
                for k in 0..<16 {
                    let t = Double(k) / 16
                    let ground = a * (1 - t) + b * t
                    if let p = pose.project(PitchCalibration.direction(to: ground)), abs(p.x - 0.5) < 3, abs(p.y - 0.5) < 3 {
                        current.append(CGPoint(x: p.x, y: p.y))
                    } else if current.count > 1 { lines.append(current); current = [] } else { current = [] }
                }
            }
            if let last = polyline.last, let p = pose.project(PitchCalibration.direction(to: last)) {
                current.append(CGPoint(x: p.x, y: p.y))
            }
            if current.count > 1 { lines.append(current) }
        }
        pitchLines = lines
    }

    /// Tall bodies cut by the bottom of the image stand next to the camera (substitutes, spectators):
    /// on 18 Nov 2026 they pulled the players target away from the play, with or without a pitch.
    func peopleInPlay(_ snapshot: HybridPeopleSnapshot?) -> HybridPeopleSnapshot? {
        guard var snapshot else { return nil }
        snapshot.people.removeAll(where: \.isCutOffNearCamera)
        return snapshot
    }

    /// People whose feet fall outside the calibrated pitch (spectators, substitutes, the next pitch)
    /// are removed before the hybrid policy. Ankles are used when the pose found them.
    func peopleOnPitch(_ snapshot: HybridPeopleSnapshot?) -> HybridPeopleSnapshot? {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, var snapshot,
              let pose = cameraPose(at: snapshot.timestamp) else { return snapshot }
        let before = snapshot.people.count
        snapshot.people = snapshot.people.filter { person in
            let ankles = person.joints.count == 17 ? [person.joints[15], person.joints[16]].filter { $0.confidence >= 0.4 && $0.point.finite } : []
            let foot = ankles.isEmpty ? person.foot : ankles.map(\.point).reduce(.zero, +) / Double(ankles.count)
            return pitch.containsFoot(pose.ray(foot))
        }
        pitchFilterCounts.kept += snapshot.people.count
        pitchFilterCounts.removed += before - snapshot.people.count
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPitchFilterLog >= 5 {
            lastPitchFilterLog = now
            if pitchFilterCounts.kept + pitchFilterCounts.removed > 0 {
                appendLog("球场：忽略场外人员 \(pitchFilterCounts.removed) 次，保留 \(pitchFilterCounts.kept) 次（5 秒内）。")
                recordingWriter?.append("pitchFilter", at: snapshot.timestamp,
                    value: ["kept": pitchFilterCounts.kept, "removed": pitchFilterCounts.removed])
            }
            // Safety net: two windows in a row keeping under 10 % of many detections mean a wrong pitch
            // (badly placed, or turned after a restart), not an empty one. Following needs the players.
            let total = pitchFilterCounts.kept + pitchFilterCounts.removed
            nearlyEmptyPitchWindows = total >= 60 && pitchFilterCounts.kept * 10 < total ? nearlyEmptyPitchWindows + 1 : 0
            if nearlyEmptyPitchWindows >= 2 {
                pitchFilterSuspended = true
                pitchNotice = "已停用球场标定：它把几乎所有球员都排除了。请重新标定或清除。"
                appendLog("已停用球场标定：10 秒内保留的人不到 10%，过滤暂停。")
            }
            pitchFilterCounts = (0, 0)
        }
        return snapshot
    }

    /// Ball candidates whose contact point is behind the camera's own touchline (spare balls by the
    /// bench, a warm-up at the side) are dropped. Elsewhere an airborne ball may project off the pitch,
    /// so nothing else is filtered.
    func ballsOnPitch(_ candidates: [BallCandidate], at time: Double) -> [BallCandidate] {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, !candidates.isEmpty,
              let pose = cameraPose(at: time) else { return candidates }
        return candidates.filter { !pitch.isBehindNearTouchline(pose.ray(HybridVector($0.x, $0.y + $0.height / 2))) }
    }

    /// No pan beyond either goal (plus 4°). Turning left raises the azimuth; a left command is −yawSign.
    func calibratedYaw(_ yaw: Double) -> Double {
        guard let pitch = pitchCalibration, !pitchFilterSuspended, pitch.goalsInOrder, let axis = attitude.axis() else { return yaw }
        let margin = 4 * Double.pi / 180
        let yawSign = invertYaw ? -1.0 : 1.0
        let azimuthRate = -yawSign * yaw
        let limited = AngleLimits.clamp(velocity: azimuthRate, position: pitch.relativeAzimuth(axis.azimuth),
                                        lower: pitch.relativeAzimuth(pitch.rightAzimuth) - margin,
                                        upper: pitch.relativeAzimuth(pitch.leftAzimuth) + margin)
        return -yawSign * limited
    }
}

/// The session journal on disk (Documents/Logs, ten most recent launches), also when not filming.
@MainActor
final class JournalFile {
    private var handle: FileHandle?
    private let clock: DateFormatter

    init() {
        clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        let manager = FileManager.default
        guard let documents = try? manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return }
        let directory = documents.appendingPathComponent("Logs", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for file in old.dropFirst(9) { try? manager.removeItem(at: file) }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent("journal-\(name.string(from: Date())).txt")
        manager.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func write(_ message: String) {
        try? handle?.write(contentsOf: Data((clock.string(from: Date()) + " " + message + "\n").utf8))
    }
}
