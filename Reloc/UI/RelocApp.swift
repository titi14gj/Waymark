import AppIntents
import SwiftUI

@main
struct RelocApp: App {
    @ObservedObject private var viewModel = RelocViewModel.shared

    init() {
        rl_dvt_standby(UserDefaults.standard.bool(forKey: "dvtStandby"))
        #if targetEnvironment(simulator) && DEBUG
        if let tab = ProcessInfo.processInfo.environment["REVIEW_TAB"].flatMap(Int.init) {
            RelocViewModel.shared.selectedTab = tab
            if let m = ProcessInfo.processInfo.environment["REVIEW_MODE"].flatMap(LocationControlMode.init(rawValue:)) {
                RelocViewModel.shared.controlMode = m
            }
        }
        #endif
        RelocAppShortcuts.updateAppShortcutParameters()
        RelocViewModel.applyLayoutDirection(isRTL: RelocViewModel.shared.appLanguage.isRTL)
    }

    var body: some Scene {
        let isRTL = viewModel.appLanguage.isRTL
        WindowGroup {
            ContentView(viewModel: viewModel)
                .id(isRTL)
                .preferredColorScheme(viewModel.appearanceMode.colorScheme)
                .environment(\.locale, viewModel.appLanguage.locale)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .onAppear {
                    RelocViewModel.applyLayoutDirection(isRTL: isRTL)
                }
                .onOpenURL { url in
                    viewModel.handleIncomingURL(url)
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            MapPickerView(viewModel: viewModel, switchToConfig: { viewModel.selectedTab = 1 })
                .tabItem {
                    Label(L10n.tr("tab.location"), systemImage: "map")
                }
                .tag(0)

            PairingPanel(vm: viewModel)
                .tabItem { Label(L10n.tr("ui.connection"), systemImage: "antenna.radiowaves.left.and.right") }
                .tag(3)
            ProtocolLogsView(viewModel: viewModel)
                .tabItem {
                    Label(L10n.tr("tab.logs"), systemImage: "waveform.path.ecg")
                }
                .tag(2)
            ConfigurationView(viewModel: viewModel)
                .tabItem {
                    Label(L10n.tr("tab.settings"), systemImage: "gearshape")
                }
                .tag(1)

        }
        .onAppear {
            viewModel.processPendingInboxFiles()
        }
        .relocOnChange(of: scenePhase) { phase in
            if phase == .active {
                viewModel.processPendingInboxFiles()
            }
        }
        .alert(L10n.tr("common.alert.title"), isPresented: Binding(
            get: { viewModel.alertMessage != nil },
            set: { if !$0 { viewModel.alertMessage = nil } }
        )) {
            Button(L10n.tr("common.ok"), role: .cancel) {
                viewModel.alertMessage = nil
            }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
    }
}

import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Floating Picture-in-Picture (PiP) live guidance card displayed over iOS Settings during
/// on-device Remote Pairing. Works inside the single main app bundle without needing a
/// separate Widget Extension provisioning profile.
@MainActor
final class PairingPiPPresenter: NSObject, ObservableObject {
    static let shared = PairingPiPPresenter()

    @Published private(set) var isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    private var hostView: PairingBufferHostView?
    private var pipController: AVPictureInPictureController?
    private var possibleObserver: NSKeyValueObservation?
    private var refreshTimer: Timer?
    private var dismissTimer: Timer?

    private var stepIndex: Int = 1
    private var headline: String = "准备设备配对…"
    private var subtitle: String = "请保持本机网络回环已开启"
    private var pin: String?
    private var countdownSeconds: Int?
    private var mode: Mode = .pairing
    private var outcome: Outcome = .inProgress
    private var deadline: Date = Date().addingTimeInterval(300)
    private var frameCounter: Int64 = 0
    private var wantsAutoStart = false
    private var pixelBufferPool: CVPixelBufferPool?

    enum Mode {
        case pairing
        case locationRefresh
    }

    enum Outcome {
        case inProgress
        case succeeded
        case failed
    }

    private override init() {
        super.init()
    }

    func startSession(deadline: Date) {
        dismissTimer?.invalidate()
        dismissTimer = nil

        self.mode = .pairing
        self.deadline = deadline
        self.stepIndex = 1
        self.headline = "准备本机配对服务…"
        self.subtitle = "正在启动 Bonjour 配对广播"
        self.pin = nil
        self.countdownSeconds = nil
        self.outcome = .inProgress
        self.wantsAutoStart = true

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isSupported = false
            return
        }
        isSupported = true

        configureAudioSession()
        ensureControllerAttached()
        enqueueCurrentFrame()
        startRefreshTimer()

        // Try starting PiP once the system marks it possible (short warmup).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.tryStartPiPIfDesired()
        }
    }

    func startLocationRefreshGuide() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil

        self.mode = .locationRefresh
        self.deadline = Date().addingTimeInterval(180)
        self.stepIndex = 1
        self.headline = "① 关闭系统「定位服务」"
        self.subtitle = "关闭后将自动开始 5 秒倒计时，无需手动计时"
        self.pin = nil
        self.countdownSeconds = nil
        self.outcome = .inProgress
        self.wantsAutoStart = true

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isSupported = false
            return
        }
        isSupported = true

        configureAudioSession()
        ensureControllerAttached()
        enqueueCurrentFrame()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.tryStartPiPIfDesired()
        }
    }

    func updateLocationRefresh(step: Int, headline: String, subtitle: String, countdown: Int? = nil) {
        if self.mode == .locationRefresh,
           self.outcome == .inProgress,
           self.stepIndex == step,
           self.headline == headline,
           self.subtitle == subtitle,
           self.countdownSeconds == countdown {
            return
        }
        self.mode = .locationRefresh
        self.stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        self.pin = nil
        self.countdownSeconds = countdown
        self.outcome = .inProgress
        enqueueCurrentFrame()
    }

    func finishLocationRefresh(succeeded: Bool, message: String, headline: String? = nil) {
        self.mode = .locationRefresh
        self.outcome = succeeded ? .succeeded : .failed
        self.stepIndex = succeeded ? 3 : self.stepIndex
        self.headline = headline ?? (succeeded ? "外设定位已 100% 生效" : "定位刷新已取消")
        self.subtitle = message
        self.pin = nil
        self.countdownSeconds = nil
        self.wantsAutoStart = false
        enqueueCurrentFrame()

        dismissTimer?.invalidate()
        let dTimer = Timer(timeInterval: succeeded ? 3.5 : 2.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.teardown()
            }
        }
        RunLoop.main.add(dTimer, forMode: .common)
        dismissTimer = dTimer
    }

    func update(step: Int, headline: String, subtitle: String, pin: String? = nil) {
        self.stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        self.pin = pin
        self.outcome = .inProgress
        enqueueCurrentFrame()
    }

    func finish(succeeded: Bool, message: String) {
        self.outcome = succeeded ? .succeeded : .failed
        self.stepIndex = succeeded ? 3 : self.stepIndex
        self.headline = succeeded ? "配对成功 · 记录已保存" : "配对未完成"
        self.subtitle = message
        self.pin = nil
        self.wantsAutoStart = false
        enqueueCurrentFrame()

        dismissTimer?.invalidate()
        let dTimer = Timer(timeInterval: succeeded ? 3.5 : 4.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.teardown()
            }
        }
        RunLoop.main.add(dTimer, forMode: .common)
        dismissTimer = dTimer
    }

    func togglePiP() {
        guard let pip = pipController else {
            ensureControllerAttached()
            enqueueCurrentFrame()
            wantsAutoStart = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.tryStartPiPIfDesired()
            }
            return
        }
        if pip.isPictureInPictureActive {
            wantsAutoStart = false
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        } else {
            wantsAutoStart = true
            enqueueCurrentFrame()
        }
    }

    func teardown() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        wantsAutoStart = false

        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        possibleObserver?.invalidate()
        possibleObserver = nil
        pipController = nil
        hostView?.removeFromSuperview()
        hostView = nil
        pixelBufferPool = nil
        isActive = false
        isPossible = false
        if !RelocViewModel.shared.snapshot.isRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Setup & Frame Rendering

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // If BackgroundKeepAlive already activated `.playback`, avoid changing mode or re-activating
        // on the main thread (which stalls mediaserverd and causes PiP launch stutter).
        if session.category == .playback {
            return
        }
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func ensureControllerAttached() {
        guard let window = Self.activeKeyWindow() else { return }

        if hostView == nil {
            let view = PairingBufferHostView(frame: CGRect(x: 16, y: 120, width: 320, height: 112))
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.alpha = 0.02 // Must stay non-zero & attached in window hierarchy for PiP eligibility
            window.addSubview(view)
            hostView = view
        } else if hostView?.superview == nil {
            window.addSubview(hostView!)
        }

        guard let displayLayer = hostView?.displayLayer else { return }
        displayLayer.videoGravity = .resizeAspect

        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.requiresLinearPlayback = true
            possibleObserver = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor in
                    self?.isPossible = possible
                    if possible {
                        self?.tryStartPiPIfDesired()
                    }
                }
            }
            pipController = controller
        }
    }

    private func tryStartPiPIfDesired() {
        guard wantsAutoStart, let pip = pipController else { return }
        if !pip.isPictureInPictureActive && pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.enqueueCurrentFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func enqueueCurrentFrame() {
        guard let displayLayer = hostView?.displayLayer else { return }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
        }
        guard let buffer = renderSampleBuffer() else { return }
        renderer.enqueue(buffer)
    }

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelBufferPool {
            return pixelBufferPool
        }
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let bufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess else { return nil }
        pixelBufferPool = pool
        return pool
    }

    private func renderSampleBuffer() -> CMSampleBuffer? {
        let width = 640
        let height = 224

        var pixelBuffer: CVPixelBuffer?
        let status: CVReturn
        if let pool = ensurePixelBufferPool(width: width, height: height) {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        } else {
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
            ]
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pixelBuffer
            )
        }
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Flip coordinates so UIKit/NSString drawing is upright
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        UIGraphicsPushContext(ctx)
        drawCard(in: CGRect(x: 0, y: 0, width: width, height: height))
        UIGraphicsPopContext()

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &formatDesc
        ) == noErr, let format = formatDesc else { return nil }

        frameCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }
        return sb
    }

    private func drawCard(in rect: CGRect) {
        // Dark sleek surface gradient
        let bgColors: [CGColor]
        switch outcome {
        case .inProgress:
            bgColors = [
                UIColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 1).cgColor,
            ]
        case .succeeded:
            bgColors = [
                UIColor(red: 0.05, green: 0.22, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.13, blue: 0.10, alpha: 1).cgColor,
            ]
        case .failed:
            bgColors = [
                UIColor(red: 0.24, green: 0.08, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.14, green: 0.05, blue: 0.06, alpha: 1).cgColor,
            ]
        }

        if let ctx = UIGraphicsGetCurrentContext(),
           let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        }

        // Top accent bar
        let accentColor: UIColor
        switch outcome {
        case .inProgress:
            accentColor = pin != nil
                ? UIColor(red: 0.98, green: 0.67, blue: 0.16, alpha: 1)
                : UIColor(red: 0.30, green: 0.56, blue: 1.0, alpha: 1)
        case .succeeded:
            accentColor = UIColor(red: 0.16, green: 0.82, blue: 0.54, alpha: 1)
        case .failed:
            accentColor = UIColor(red: 0.96, green: 0.34, blue: 0.34, alpha: 1)
        }
        accentColor.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: rect.width, height: 6))

        // Header badge: "向标 · 设备配对"
        let dotRect = CGRect(x: 24, y: 26, width: 12, height: 12)
        UIBezierPath(ovalIn: dotRect).fill()

        let headerText = (mode == .locationRefresh ? "向标 · 一键触发定位" : "向标 · 设备配对指引") as NSString
        headerText.draw(
            at: CGPoint(x: 46, y: 20),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 21, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.88),
            ]
        )

        // Right countdown or step pill
        if outcome == .inProgress {
            let statusBadge: NSString
            if mode == .locationRefresh {
                statusBadge = String(format: "步骤 %d/3 · 实时监测", stepIndex) as NSString
            } else {
                let remaining = max(0, Int(deadline.timeIntervalSinceNow.rounded()))
                statusBadge = String(format: "%02d:%02d  步骤 %d/3", remaining / 60, remaining % 60, stepIndex) as NSString
            }
            let size = statusBadge.size(withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
            ])
            statusBadge.draw(
                at: CGPoint(x: rect.width - size.width - 24, y: 22),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: accentColor,
                ]
            )
        }

        // Subtle divider
        UIColor.white.withAlphaComponent(0.12).setFill()
        UIRectFill(CGRect(x: 24, y: 58, width: rect.width - 48, height: 1.5))

        if let pin, !pin.isEmpty {
            // Giant 6-digit PIN layout
            let formatted = Self.formatPin(pin) as NSString
            let pinAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 78, weight: .bold),
                .foregroundColor: UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1),
            ]
            let pinSize = formatted.size(withAttributes: pinAttrs)
            formatted.draw(
                at: CGPoint(x: (rect.width - pinSize.width) / 2, y: 70),
                withAttributes: pinAttrs
            )

            let hint = "请在「系统设置」弹窗中输入以上 6 位配对码" as NSString
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 21, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.78),
            ]
            let hintSize = hint.size(withAttributes: hintAttrs)
            hint.draw(
                at: CGPoint(x: (rect.width - hintSize.width) / 2, y: 170),
                withAttributes: hintAttrs
            )
        } else if mode == .locationRefresh, let secs = countdownSeconds {
            let text = (secs > 0 ? "\(secs) 秒" : "现在重新打开！") as NSString
            let bigAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: secs > 0 ? 68 : 48, weight: .bold),
                .foregroundColor: secs > 0
                    ? UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1)
                    : UIColor(red: 0.16, green: 0.86, blue: 0.56, alpha: 1),
            ]
            let bigSize = text.size(withAttributes: bigAttrs)
            text.draw(
                at: CGPoint(x: (rect.width - bigSize.width) / 2, y: secs > 0 ? 72 : 84),
                withAttributes: bigAttrs
            )

            let hint = subtitle as NSString
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 21, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
            ]
            let hintSize = hint.size(withAttributes: hintAttrs)
            hint.draw(
                at: CGPoint(x: (rect.width - hintSize.width) / 2, y: 170),
                withAttributes: hintAttrs
            )
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail

            (headline as NSString).draw(
                in: CGRect(x: 24, y: 76, width: rect.width - 48, height: 42),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
            )

            let subPara = NSMutableParagraphStyle()
            subPara.lineSpacing = 4
            (subtitle as NSString).draw(
                in: CGRect(x: 24, y: 126, width: rect.width - 48, height: 76),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.76),
                    .paragraphStyle: subPara,
                ]
            )
        }
    }

    static func formatPin(_ pin: String) -> String {
        let digits = pin.filter { !$0.isWhitespace }
        guard digits.count == 6 else { return pin }
        return "\(digits.prefix(3))  \(digits.suffix(3))"
    }

    private static func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first
    }
}

extension PairingPiPPresenter: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = false
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.isActive = false
        }
    }
}

extension PairingPiPPresenter: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor in
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

private final class PairingBufferHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

import Foundation

import SwiftUI
import UIKit

private final class DevicePairingContext {
    weak var owner: DevicePairingCoordinator?
    let session: UUID

    init(owner: DevicePairingCoordinator, session: UUID) {
        self.owner = owner
        self.session = session
    }
}

private let devicePairingEventCallback: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { pointer, context in
    guard let pointer, let context else { return }
    let text = String(cString: pointer)
    DispatchQueue.main.async {
        let box = Unmanaged<DevicePairingContext>.fromOpaque(context).takeUnretainedValue()
        let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        box.owner?.receive(event, session: box.session)
        if ["completed", "failed", "cancelled"].contains(event["type"] as? String ?? "") {
            Unmanaged<DevicePairingContext>.fromOpaque(context).release()
        }
    }
}

/// On-device iOS 27 Remote Pairing responder with PiP floating live guide and background keep-alive.
@MainActor
final class DevicePairingCoordinator: NSObject, ObservableObject, @preconcurrency NetServiceDelegate {
    static let shared = DevicePairingCoordinator()

    @Published private(set) var isRunning = false
    @Published private(set) var stepIndex = 0 // 0=idle, 1=broadcasting, 2=connected/pin, 3=completed
    @Published private(set) var status = "尚未开始设备配对"
    @Published private(set) var pin: String?
    @Published private(set) var error: String?

    private var service: NetService?
    private var handle: UInt64 = 0
    private var session: UUID?
    private var cancelReason: String?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var onSaveRecord: ((Data, Data, String) throws -> Void)?
    private let pip = PairingPiPPresenter.shared
    private let keepAlive = BackgroundKeepAlive()

    func start(existingRequest: [String: String] = [:], onSaveRecord: @escaping (Data, Data, String) throws -> Void) {
        guard !isRunning else { return }
        #if targetEnvironment(simulator)
        error = "设备端配对需要 iOS 27 或更新版本的真实 iPhone。"
        status = error ?? ""
        return
        #else
        guard #available(iOS 27.0, *) else {
            error = "当前系统请导入已有的配对文件；设备端直接配对需要 iOS 27。"
            status = error ?? ""
            return
        }

        self.onSaveRecord = onSaveRecord
        let id = UUID()
        session = id
        isRunning = true
        stepIndex = 1
        pin = nil
        error = nil
        cancelReason = nil
        status = "正在准备本机配对服务…"

        let deadline = Date().addingTimeInterval(300)
        keepAlive.prepareForSession()
        pip.startSession(deadline: deadline)

        do {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: existingRequest), as: UTF8.self)
            background = UIApplication.shared.beginBackgroundTask(withName: "Reloc Device Pairing") { [weak self] in
                Task { @MainActor in
                    self?.cancel(reason: "系统结束了后台配对时间，请返回向标 重试。")
                }
            }
            let context = Unmanaged.passRetained(DevicePairingContext(owner: self, session: id)).toOpaque()
            handle = json.withCString { rl_device_pairing_start($0, devicePairingEventCallback, context) }
            if handle == 0 {
                Unmanaged<DevicePairingContext>.fromOpaque(context).release()
                finish(error: "无法启动设备配对服务。")
            }
        } catch {
            finish(error: error.localizedDescription)
        }
        #endif
    }

    func toggleFloatingGuide() {
        pip.togglePiP()
    }

    func cancel(reason: String? = nil) {
        cancelReason = reason
        service?.stop()
        service = nil
        if handle != 0 {
            rl_device_pairing_cancel(handle)
        } else {
            finish(error: reason)
        }
    }

    fileprivate func receive(_ event: [String: Any], session id: UUID) {
        guard session == id else { return }
        switch event["type"] as? String {
        case "ready":
            guard let identifier = event["identifier"] as? String,
                  let port = event["port"] as? Int,
                  (1...65535).contains(port),
                  let txt = event["txt"] as? [String: String] else {
                cancel(reason: "配对服务返回了无效的广播参数。")
                return
            }
            let netService = NetService(
                domain: "local.",
                type: "_remotepairing-pairable-host._tcp.",
                name: identifier,
                port: Int32(port)
            )
            netService.delegate = self
            netService.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
            self.service = netService
            netService.publish()
            stepIndex = 1
            status = "请前往「设置 → 隐私与安全性 → 开发者模式」，在底部选择「与 Reloc 配对」。"
            pip.update(
                step: 1,
                headline: "① 设置 → 隐私与安全性 → 开发者模式",
                subtitle: "滑到底部点击「与 Reloc 配对」，配对码将显示在此处"
            )

        case "connected":
            stepIndex = 2
            status = "系统已连接，正在生成配对码…"
            pip.update(
                step: 2,
                headline: "② 系统已连接",
                subtitle: "正在协商安全通道并生成 6 位配对码…"
            )

        case "pin":
            guard let pin = event["pin"] as? String else { return }
            self.pin = pin
            stepIndex = 2
            status = "请在系统设置中输入以下 6 位配对码。"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            pip.update(
                step: 2,
                headline: "请输入配对码",
                subtitle: "请在系统设置弹窗中输入 6 位配对码",
                pin: pin
            )

        case "completed":
            guard let encoded = event["record"] as? String,
                  let record = Data(base64Encoded: encoded),
                  let irk = (event["host_irk"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  irk.count == 16,
                  let save = onSaveRecord else {
                finish(error: "系统未返回完整的配对记录。")
                return
            }
            let udid = event["udid"] as? String ?? ""
            do {
                try save(record, irk, udid)
                stepIndex = 3
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                finish(error: nil, succeeded: true)
                status = "配对记录已自动保存"
            } catch {
                finish(error: error.localizedDescription)
            }

        case "failed":
            finish(error: event["error"] as? String ?? "设备配对未完成。")

        case "cancelled":
            finish(error: cancelReason)

        default:
            break
        }
    }

    private func finish(error: String?, succeeded: Bool = false) {
        self.error = error
        status = error ?? (succeeded ? "配对记录已自动保存" : "配对已结束")
        isRunning = false
        stepIndex = succeeded ? 3 : 0
        pin = nil
        handle = 0
        session = nil
        onSaveRecord = nil
        service?.delegate = nil
        service?.stop()
        service = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        keepAlive.stop()
        let finalMessage = error ?? (succeeded ? "配对完成，可返回向标 开始定位" : "配对已结束")
        pip.finish(succeeded: succeeded, message: finalMessage)
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard sender === service else { return }
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        cancel(reason: "无法发布配对服务（错误码 \(code)），请在系统「设置 → 隐私与安全性 → 本地网络 / 區域網路」中允许向标 访问后重试。")
    }
}

import Security
enum PhoneRecord {
    static var query: [String: Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrAccount as String:"local-phone", kSecAttrService as String:Bundle.main.bundleIdentifier! + ".remote"]
    }
    static func read() -> Data? {
        var q=query
        q[kSecReturnData as String]=true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item)==errSecSuccess else { return nil }
        return item as? Data
    }
    static func save(_ data: Data) throws {
        let attrs: [String:Any] = [kSecValueData as String:data, kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var result=SecItemUpdate(query as CFDictionary,attrs as CFDictionary)
        if result == errSecItemNotFound { result=SecItemAdd(query.merging(attrs){_,n in n} as CFDictionary,nil) }
        guard result == errSecSuccess else { throw NSError(domain:NSOSStatusErrorDomain,code:Int(result)) }
    }
}

struct PairingPanel: View {
    @ObservedObject var vm: RelocViewModel
    @ObservedObject private var pairing = DevicePairingCoordinator.shared
    @State private var ready = PhoneRecord.read() != nil
    @AppStorage("dvtStandby") private var standby = false
    @State private var cached = false
    @State private var checking = false
    @State private var checkResult = ""
    @AppStorage("dvtMount") private var autoMount = false
    @State private var stage: Int32 = 0
    @State private var guide = false
    @State private var needsInternet = false
    @State private var passed: Bool?
    private var stageText: String {
        switch stage {
        case 1: return "连接本机配对服务"
        case 2: return "正在检查开发者镜像"
        case 3: return "正在请求 Apple 签名并挂载镜像，请联网并留在前台"
        case 4: return "正在刷新开发者服务"
        case 5: return "正在验证定位服务"
        case 6: return "定位会话已连接"
        default: return checking ? "正在准备" : ""
        }
    }
    private func checkService(tunnelOnly: Bool = false) {
        guard !checking, !vm.snapshot.isRunning, !pairing.isRunning else { return }
        guard let data = PhoneRecord.read() else { ready = false; return }
        if tunnelOnly { standby = true }
        rl_dvt_standby(tunnelOnly || standby)
        checking = true
        passed = nil
        checkResult = ""
        needsInternet = false
        let reusing = rl_dvt_cached()
        let worker = Thread {
            func probe() -> String? {
                let error = data.withUnsafeBytes { bytes in
                    rl_dvt_run(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                               { _, _, _, _ in 0 }, nil, DVTOptions.directory, tunnelOnly)
                }
                guard let error else { return nil }
                defer { rl_string_free(error) }
                return String(cString:error)
            }
            var failure = probe()
            var usedCache = reusing
            if failure?.hasPrefix("复用连接时出错") == true {
                usedCache = false
                Thread.sleep(forTimeInterval:1)
                failure = probe()
            }
            let isCached = rl_dvt_cached()
            let success = usedCache ? "复用成功 · 定位服务已响应" : "新建成功 · 定位服务已响应"
            let next = tunnelOnly && failure == nil && isCached
            let result = failure ?? (next ? "本机隧道已保留。请关闭飞行模式，恢复蜂窝网络，再点下方验证。" : success + (isCached ? "，连接已保留。" : "。"))
            let ok = failure == nil
            DispatchQueue.main.async {
                cached = isCached
                needsInternet = next
                passed = ok
                checkResult = result + (tunnelOnly && !ok ? " 请先恢复蜂窝网络，确认 Anywhere 仍连接。" : "")
                checking = false
            }
        }
        worker.stackSize = 16 * 1024 * 1024
        worker.start()
    }
    private var busy: Bool {
        checking || pairing.isRunning || vm.snapshot.isRunning || stage != 0
    }
    @State private var showPairing = false
    @State private var confirmPairing = false
    private var summaryTitle: String {
        if vm.snapshot.isRunning { return "定位运行中" }
        if pairing.isRunning { return "正在配对" }
        if !ready { return "配对这台 iPhone" }
        if needsInternet { return "等待恢复联网" }
        if checking { return "正在检查连接" }
        if passed == false { return "连接未完成" }
        return cached ? "本机连接已保留" : "这台 iPhone 已配对"
    }
    private func pair() {
        passed = nil
        checkResult = ""
        needsInternet = false
        rl_dvt_standby(false)
        rl_dvt_standby(standby)
        cached = false
        pairing.start { data, _, _ in
            try PhoneRecord.save(data)
            ready = true
        }
    }
    private var deviceSection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: pairing.isRunning ? "iphone.radiowaves.left.and.right" : (passed == false ? "exclamationmark.triangle.fill" : (ready ? "checkmark.circle.fill" : "iphone")))
                    .font(.largeTitle).foregroundStyle(passed == false ? Color.orange : (ready ? Color.green : Color.accentColor))
                    .accessibilityHidden(true)
                Text(summaryTitle).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if pairing.isRunning {
                    Text(pairing.status).foregroundStyle(.secondary)
                    if let pin = pairing.pin {
                        Text(pin).font(.largeTitle.monospacedDigit().bold()).privacySensitive().textSelection(.enabled)
                    }
                    Button("显示或隐藏浮窗") { pairing.toggleFloatingGuide() }.buttonStyle(.bordered)
                    Button("取消配对",role:.cancel) { pairing.cancel() }.buttonStyle(.borderless)
                } else {
                    if !stageText.isEmpty {
                        HStack {
                            if stage != 6 { ProgressView() }
                            Text(stageText)
                        }.font(.subheadline)
                    } else if !checkResult.isEmpty {
                        Text(checkResult).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        Text(ready ? "保持本地回环开启。连接测试不会修改位置。" : "允许访问本地网络和使用画中画，然后按浮窗提示完成配对。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if vm.snapshot.isRunning {
                        Button("返回地图") { vm.selectedTab = 0 }.buttonStyle(.bordered)
                    } else if ready {
                        Button(needsInternet ? "已联网，验证定位服务" : "测试定位服务（不改位置）") { checkService() }
                            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large).disabled(busy)
                    } else {
                        Button("开始本机配对") { pair() }
                            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large).disabled(busy)
                    }
                }
                if let message = pairing.error { Text(message).font(.footnote).foregroundStyle(.red) }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth:.infinity).padding(.vertical,10)
        }
    }
    private var connectionSection: some View {
        Section {
            Toggle(isOn:$standby) {
                Label { Text("蜂窝待命") } icon: { SettingsIconBadge(systemName:"antenna.radiowaves.left.and.right",color:.green) }
            }
            .disabled(busy)
            .onChange(of: standby) { _, value in
                rl_dvt_standby(value)
                if !value { needsInternet = false; checkResult = ""; passed = nil }
                cached = rl_dvt_cached()
            }
            Toggle(isOn:$autoMount) {
                Label { Text("自动挂载开发者镜像") } icon: { SettingsIconBadge(systemName:"externaldrive.fill",color:.blue) }
            }.disabled(busy)
        } header: { Text("连接选项") }
          footer: {
              Text("蜂窝待命会在停止定位后保留本机连接。自动挂载仅在服务缺失时联网，向 Apple 提交镜像签名所需的设备信息。")
          }
    }
    private var mobileSection: some View {
        Section {
            DisclosureGroup(isExpanded:$guide) {
                Text("先在蜂窝网络下测试。若失败，可尝试以下步骤。飞行模式会暂时中断通话和数据。")
                Text("1. 打开 Anywhere 反射。开启飞行模式，关闭 Wi-Fi，确认 VPN 仍在运行。")
                Text("2. 点下方按钮，启用蜂窝待命并连接本机。")
                Button("建立本机隧道") { checkService(tunnelOnly:true) }.disabled(busy || !ready || cached)
                Text("3. 无论结果如何都请关闭飞行模式。联网后再测试定位服务。")
            } label: { Label("无 Wi-Fi 建连",systemImage:"wifi.slash") }
            DisclosureGroup(isExpanded:$showPairing) {
                Text("在系统设置中打开「隐私与安全性」→「开发者模式」，选择「与 Reloc 配对」，输入浮窗里的验证码。")
                if ready {
                    Button("重新配对") { confirmPairing = true }.disabled(busy)
                        .confirmationDialog("要重新配对这台 iPhone 吗？",isPresented:$confirmPairing,titleVisibility:.visible) {
                            Button("重新配对") { pair() }
                        } message: { Text("完成配对后将替换本机保存的配对记录。") }
                }
            } label: { Label("本机配对",systemImage:"iphone") }
        } header: { Text("帮助") }
    }
    var body: some View {
        NavigationStack {
            List {
                deviceSection
                connectionSection
                mobileSection
            }.navigationTitle(L10n.tr("ui.connection"))
            .task {
                while !Task.isCancelled {
                    cached = rl_dvt_cached()
                    stage = rl_dvt_stage()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}
