import Foundation

public struct ProtocolEvent: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let name: String
    public let detail: String
    public let isError: Bool

    public init(timestamp: Date = Date(), name: String, detail: String, isError: Bool = false) {
        self.timestamp = timestamp
        self.name = name
        self.detail = detail
        self.isError = isError
    }
}

public struct SessionSnapshot: Equatable, Sendable {
    public var isRunning: Bool = false
    public var mode: SessionMode = .send
    public var linkReady: Bool = false
    public var identified: Bool = false
    public var authenticated: Bool = false
    public var activeSentences: [UInt16] = []
    public var packetsAcknowledged: Int = 0
    public var lastError: String? = nil

    public init() {}
}

public enum SessionMode: String, Sendable {
    case probe
    case send
}

public struct SessionConfiguration: Sendable {
    public var mode: SessionMode
    public var intervalSeconds: TimeInterval
    /// 0 means run continuously until stopped manually.
    public var durationSeconds: TimeInterval

    public init(
        mode: SessionMode = .send,
        intervalSeconds: TimeInterval = 1.0,
        durationSeconds: TimeInterval = 0
    ) {
        self.mode = mode
        self.intervalSeconds = max(1.0, intervalSeconds)
        self.durationSeconds = max(0, durationSeconds)
    }
}

/// Thread-safe holder for live target coordinates while a session is streaming.
public final class LiveLocationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TargetLocation

    public init(_ initial: TargetLocation) {
        self.current = initial
    }

    public func get() -> TargetLocation {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func set(_ location: TargetLocation) {
        lock.lock()
        current = location
        lock.unlock()
    }
}

/// Runs iAP2 / MFi / NMEA through a software-only local accessory endpoint, hardened for
/// multi-hour continuous background operation (monotonic clocks, zero busy-wait polling,
/// background micro-jitter, and endless capped exponential backoff for transient disruptions).
public final class AccessoryLocationSession {
    public typealias EventCallback = @Sendable (ProtocolEvent) -> Void
    public typealias SnapshotCallback = @Sendable (SessionSnapshot) -> Void

    public let id: UUID
    private let queue = DispatchQueue(label: "com.reloc.session", qos: .userInitiated)
    private let stateLock = NSLock()
    private let sleepCondition = NSCondition()
    private var cancelled = false
    private var wakeReconnectRequested = false
    private var runGeneration: UInt64 = 0



    private var coreLocationConfirmed = false
    private var microJitterEnabled = false
    private var fastBurstUntil: TimeInterval = 0
    private var pendingKalmanReset = false
    private var burstMotionPacketsRemaining = 0
    private var pendingReconnectReason: String?
    private var fallbackRealLocation: TargetLocation?
    private var telemetrySynthesizer = NMEATelemetrySynthesizer()

    public let locationBox: LiveLocationBox
    private let trajectoryDriver: TrajectoryDriver?
    private let joystickDriver: JoystickDriver?
    private let onEvent: EventCallback
    private let onSnapshot: SnapshotCallback
    private let onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)?
    private let onJoystickProgress: (@Sendable (JoystickProgress) -> Void)?
    private let onAuthenticated: (@Sendable () -> Void)?
    private let onLocationRequested: (@Sendable () -> Void)?
    private let onLocationStopped: (@Sendable () -> Void)?
    private let onSubscriptionRestarted: (@Sendable () -> Void)?
    private let onReconnecting: (@Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        initialLocation: TargetLocation,
        microJitterEnabled: Bool = false,
        trajectoryDriver: TrajectoryDriver? = nil,
        joystickDriver: JoystickDriver? = nil,
        onEvent: @escaping EventCallback,
        onSnapshot: @escaping SnapshotCallback,
        onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)? = nil,
        onJoystickProgress: (@Sendable (JoystickProgress) -> Void)? = nil,
        onAuthenticated: (@Sendable () -> Void)? = nil,
        onLocationRequested: (@Sendable () -> Void)? = nil,
        onLocationStopped: (@Sendable () -> Void)? = nil,
        onSubscriptionRestarted: (@Sendable () -> Void)? = nil,
        onReconnecting: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.locationBox = LiveLocationBox(initialLocation)
        self.microJitterEnabled = microJitterEnabled
        self.trajectoryDriver = trajectoryDriver
        self.joystickDriver = joystickDriver
        self.onEvent = onEvent
        self.onSnapshot = onSnapshot
        self.onTrajectoryProgress = onTrajectoryProgress
        self.onJoystickProgress = onJoystickProgress
        self.onAuthenticated = onAuthenticated
        self.onLocationRequested = onLocationRequested
        self.onLocationStopped = onLocationStopped
        self.onSubscriptionRestarted = onSubscriptionRestarted
        self.onReconnecting = onReconnecting
    }

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Returns the live expected target coordinate (moving trajectory/joystick point when active,
    /// otherwise the static target coordinate) for accurate CoreLocation lock verification.
    public func currentComparisonLocation() -> TargetLocation {
        trajectoryDriver?.currentTargetLocation()
            ?? joystickDriver?.currentTargetLocation()
            ?? locationBox.get()
    }

    public func isTrajectoryWaitingForLock() -> Bool {
        trajectoryDriver?.isWaitingForLock()
            ?? joystickDriver?.isWaitingForLock()
            ?? false
    }

    /// Updates whether iOS CoreLocation has confirmed `isSimulatedBySoftware == true` for the target.
    public func markCoreLocationConfirmed(_ confirmed: Bool) {
        stateLock.lock()
        coreLocationConfirmed = confirmed
        stateLock.unlock()
        if confirmed {
            if trajectoryDriver?.releaseStartLock() == true {
                emitEvent("trajectory_lock_released")
            }
            if joystickDriver?.releaseStartLock() == true {
                emitEvent("joystick_lock_released")
            }
        } else {
            if trajectoryDriver?.holdForRelock() == true {
                emitEvent("trajectory_held_for_relock")
            }
            if joystickDriver?.holdForRelock() == true {
                emitEvent("joystick_held_for_relock")
            }
        }
    }

    public func setTrajectoryPaused(_ paused: Bool) {
        trajectoryDriver?.setPaused(paused)
        stateLock.lock()
        stateLock.unlock()
    }

    public func setTrajectorySpeed(_ mps: Double) {
        trajectoryDriver?.setTargetSpeed(mps)
    }

    public func setTrajectoryPreset(_ preset: RouteTransportPreset) {
        trajectoryDriver?.setPreset(preset)
    }

    public func setTrajectoryLoopMode(_ mode: RouteLoopMode) {
        trajectoryDriver?.setLoopMode(mode)
    }

    public func setTrajectoryRealisticMotion(_ enabled: Bool) {
        trajectoryDriver?.setRealisticMotionEnabled(enabled)
        joystickDriver?.setRealisticMotionEnabled(enabled)
    }

    public func setTrajectoryBriefStops(_ enabled: Bool) {
        trajectoryDriver?.setBriefStopsEnabled(enabled)
    }

    public func setJoystickVector(magnitude: Double, headingDegrees: Double?) {
        let shouldNudge = joystickDriver?.setInput(magnitude: magnitude, headingDegrees: headingDegrees) ?? false
        if shouldNudge {
            stateLock.lock()
            stateLock.unlock()
        }
    }

    public func setJoystickSpeed(_ mps: Double) {
        joystickDriver?.setMaxSpeed(mps)
    }

    public func setJoystickCruiseLocked(_ locked: Bool) {
        joystickDriver?.setCruiseLocked(locked)
        stateLock.lock()
        stateLock.unlock()
    }

    public func updateJoystickAltitude(_ altitude: Double) {
        joystickDriver?.updateAltitude(altitude)
    }

    /// Toggles stationary sub-meter GPS micro-jitter directly on the session thread (no main-thread timer).
    public func setMicroJitterEnabled(_ enabled: Bool) {
        stateLock.lock()
        microJitterEnabled = enabled
        stateLock.unlock()
    }

    /// Stores the most recent known internal real location so stop-time accuracy degradation
    /// can gently hand control back to `locationd` indoors without user intervention.
    public func setFallbackRealLocation(_ location: TargetLocation?) {
        stateLock.lock()
        fallbackRealLocation = location
        stateLock.unlock()
    }

    /// Requests a temporary high-cadence NMEA acquisition burst (5 Hz)
    /// so `locationd` locks onto the external accessory GPS as rapidly as possible.
    public func triggerFastBurst(seconds: TimeInterval = 15.0) {
        stateLock.lock()
        fastBurstUntil = max(fastBurstUntil, Self.monotonicNow + seconds)
        stateLock.unlock()
    }

    /// Wakes the streaming loop immediately on coordinate change, optionally emitting a brief
    /// void-fix pulse and micro-motion burst to reset `locationd`'s Kalman filter.
    public func notifyLocationUpdated(resetKalman: Bool = true, burstSeconds: TimeInterval = 10.0) {
        stateLock.lock()
        coreLocationConfirmed = false
        if resetKalman {
            pendingKalmanReset = true
            burstMotionPacketsRemaining = max(burstMotionPacketsRemaining, 2)
        }
        fastBurstUntil = max(fastBurstUntil, Self.monotonicNow + burstSeconds)
        stateLock.unlock()
    }

    /// Requests a clean iAP2 link reset & immediate reconnect (e.g. if `0xFFFA` or lock stalls).
    public func requestLinkReconnect(reason: String) {
        stateLock.lock()
        pendingReconnectReason = reason
        stateLock.unlock()
        wakeBackoffSleep()
    }

    /// Interrupts any exponential reconnect backoff immediately (e.g. when returning to foreground).
    public func wakeForImmediateReconnect() {
        wakeBackoffSleep()
    }

    private func wakeBackoffSleep() {
        sleepCondition.lock()
        wakeReconnectRequested = true
        sleepCondition.broadcast()
        sleepCondition.unlock()
    }

    private func consumeReconnectReason() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let reason = pendingReconnectReason
        pendingReconnectReason = nil
        return reason
    }

    private func isFastBurstActive(now: TimeInterval) -> Bool {
        stateLock.lock()
        let confirmed = coreLocationConfirmed
        let burstDeadline = fastBurstUntil
        stateLock.unlock()
        return !confirmed && now < burstDeadline
    }

    private func isConfirmedAndJitter() -> (confirmed: Bool, jitter: Bool) {
        stateLock.lock()
        let result = (coreLocationConfirmed, microJitterEnabled)
        stateLock.unlock()
        return result
    }

    private func isCancelled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    private func emitEvent(_ name: String, details: [String: Any] = [:], isError: Bool = false) {
        var payload = details
        payload["event"] = name
        let detailText: String
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let str = String(data: jsonData, encoding: .utf8) {
            detailText = str
        } else {
            detailText = "{\"event\":\"\(name)\"}"
        }
        onEvent(ProtocolEvent(name: name, detail: detailText, isError: isError))
    }

    private static let exclusive = NSLock()
    private var deadline: TimeInterval?
    private var interval: Int32 = 1000
    public func stop() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
    }

    public func start(configuration: SessionConfiguration, record: Data) {
        let worker = Thread { [self] in
            Self.exclusive.lock()
            defer { Self.exclusive.unlock() }
            guard !isCancelled() else { return }
            interval = Int32(min(1500, max(150, configuration.intervalSeconds * 1000)))
            if configuration.durationSeconds > 0 { deadline = Self.monotonicNow + configuration.durationSeconds }
            var snap = SessionSnapshot()
            snap.isRunning = true
            onSnapshot(snap)
            emitEvent("dvt_connecting")
            var failures = 0
            var lastFailure: TimeInterval?
            while !isCancelled(), deadline.map({ Self.monotonicNow < $0 }) ?? true {
                let error = record.withUnsafeBytes { bytes in
                    rl_dvt_run(bytes.bindMemory(to: UInt8.self).baseAddress,bytes.count,{ context,lat,lon,count in
                        guard let context, let lat, let lon else { return 0 }
                        let owner = Unmanaged<AccessoryLocationSession>.fromOpaque(context).takeUnretainedValue()
                        return owner.point(lat: lat,lon: lon,count: count)
                    },Unmanaged.passUnretained(self).toOpaque(), DVTOptions.directory, false)
                }
                snap = SessionSnapshot()
                guard let error else { emitEvent("dvt_closed"); break }
                let reason = String(cString:error)
                rl_string_free(error)
                if isCancelled() { return }
                let now = Self.monotonicNow
                if let lastFailure, now - lastFailure > 90 { failures = 0 }
                lastFailure = now
                let wait = DVTOptions.delay(reason:reason, failures:failures)
                guard let wait else {
                    snap.lastError=reason + (reason.contains("回环") || reason.contains("本机配对入口") ? " 可在配对页使用「无 Wi-Fi 建连」。" : "")
                    emitEvent("dvt_error",details:["reason":reason],isError:true)
                    break
                }
                failures += 1
                markCoreLocationConfirmed(false)
                onReconnecting?()
                snap.isRunning = true
                onSnapshot(snap)
                emitEvent("dvt_reconnect",details:["attempt":failures,"delay":wait,"reason":reason])
                for _ in 0..<(wait * 10) {
                    guard !isCancelled() else { return }
                    Thread.sleep(forTimeInterval:0.1)
                }
                triggerFastBurst(seconds:4)
            }
            snap.isRunning = false
            onSnapshot(snap)
        }
        worker.stackSize = 16 * 1024 * 1024
        worker.name = "Reloc.LocationSimulation"
        worker.start()
    }

    private func point(lat: UnsafeMutablePointer<Double>, lon: UnsafeMutablePointer<Double>, count: UInt64) -> Int32 {
        let now = Self.monotonicNow
        guard !isCancelled(), deadline.map({ now < $0 }) ?? true else { return 0 }
        if count > 0, let reason = consumeReconnectReason(), !isConfirmedAndJitter().0 {
            emitEvent("dvt_retry", details:["reason":reason])
            return -1
        }
        if count == 1 || count == 2 || count % 10 == 0 && count > 0 {
            var snap=SessionSnapshot()
            snap.isRunning=true
            snap.linkReady=true
            snap.identified=true
            snap.authenticated=true
            snap.activeSentences=[1]
            snap.packetsAcknowledged=Int(count)
            onSnapshot(snap)
            if count == 1 {
                emitEvent("dvt_location_sent")
                onAuthenticated?()
                onLocationRequested?()
            }
        }
        let (confirmed,jitter)=isConfirmedAndJitter()
        var target=locationBox.get()
        if let driver=trajectoryDriver {
            let step=driver.advance(toMonotonicTime:now,stationaryJitter:confirmed && jitter)
            target=step.location
            locationBox.set(target)
            onTrajectoryProgress?(step.progress)
        } else if let joy=joystickDriver {
            let step=joy.advance(toMonotonicTime:now,stationaryJitter:confirmed && jitter)
            target=step.location
            locationBox.set(target)
            onJoystickProgress?(step.progress)
        } else if confirmed && jitter { target=CoordinateTransform.applyMicroJitter(to:target) }
        lat.pointee=target.latitude
        lon.pointee=target.longitude
        if count == 0 || isFastBurstActive(now: now) { return 250 }
        return trajectoryDriver == nil && joystickDriver == nil ? interval : 200
    }
}

enum DVTOptions {
    static var directory: String? {
        guard UserDefaults.standard.bool(forKey:"dvtMount") else { return nil }
        return Bundle.main.resourceURL?.appendingPathComponent("DDI").path
    }
    static func delay(reason:String, failures:Int) -> Int? {
        let permanent = ["镜像：","配对记录校验","配对身份","清除模拟","坐标超出","正在处理上一个","定位服务异常退出"]
        guard failures < 2, !permanent.contains(where: {reason.contains($0)}) else { return nil }
        return failures == 0 ? 1 : 4
    }
}
