@preconcurrency import AVFoundation

#if canImport(UIKit)
import UIKit
#endif

/// An actor that mixies audio and video for streaming.
public final actor MediaMixer {
    static let defaultFrameRate: Float64 = 60

    /// The error domain codes.
    public enum Error: Swift.Error {
        /// The mixer failed to failed to attach device.
        case failedToAttach(_ error: any Swift.Error)
        /// The mixer missing a device of track.
        case deviceNotFound
    }

    /// An enumeration defines the capture session mode used for video/audio input.
    public enum CaptureSessionMode: String, Codable, Sendable {
        /// Uses a standard `AVCaptureSession`
        case single
        /// Uses an `AVCaptureMultiCamSession`
        case multi
        /// Does not use a `AVCaptureSession`. Set this when using ReplayKit, as AVCaptureSession is not required.
        case manual

        func makeSession() -> (any CaptureSessionConvertible) {
            switch self {
            case .single:
                let session = CaptureSession()
                session.isMultiCamSessionEnabled = false
                return session
            case .multi:
                let session = CaptureSession()
                session.isMultiCamSessionEnabled = true
                return session
            case .manual:
                return NullCaptureSession()
            }
        }
    }

    /// The offscreen rendering object.
    @ScreenActor
    public private(set) lazy var screen = Screen()

    /// The capture session mode.
    public let captureSessionMode: CaptureSessionMode

    /// The feature to mix multiple audio tracks. For example, it is possible to mix .appAudio and .micAudio from ReplayKit.
    public let isMultiTrackAudioMixingEnabled: Bool

    /// The dynamic range mode.
    public private(set) var dynamicRangeMode: DynamicRangeMode = .sdr

    #if os(iOS) || os(tvOS)
    /// The AVCaptureMultiCamSession enabled.
    @available(tvOS 17.0, *)
    public var isMultiCamSessionEnabled: Bool {
        session.isMultiCamSessionEnabled
    }
    #endif

    #if os(iOS) || os(macOS) || os(tvOS)
    /// The device torch indicating wheter the turn on(TRUE) or not(FALSE).
    public var isTorchEnabled: Bool {
        videoIO.isTorchEnabled
    }

    /// The sessionPreset for the AVCaptureSession.
    @available(tvOS 17.0, *)
    public var sessionPreset: AVCaptureSession.Preset {
        session.sessionPreset
    }
    #endif

    /// The audio monitoring enabled or not.
    public var isMonitoringEnabled: Bool {
        audioIO.isMonitoringEnabled
    }

    /// The audio mixer settings.
    public var audioMixerSettings: AudioMixerSettings {
        audioIO.mixerSettings
    }

    /// The video mixer settings.
    public var videoMixerSettings: VideoMixerSettings {
        videoIO.mixerSettings
    }

    /// The audio input formats.
    public var audioInputFormats: [UInt8: AVAudioFormat] {
        audioIO.inputFormats
    }

    /// The video input formats.
    public var videoInputFormats: [UInt8: CMFormatDescription] {
        videoIO.inputFormats
    }

    /// The output frame rate.
    public private(set) var frameRate = MediaMixer.defaultFrameRate

    /// The AVCaptureSession is in a running state or not.
    @available(tvOS 17.0, *)
    public var isCapturing: Bool {
        session.isCapturing
    }

    /// The interrupts events is occured or not.
    public var isInterputted: AsyncStream<Bool> {
        session.isInturreped
    }

    #if os(iOS) || os(macOS)
    /// The video orientation for stream.
    public var videoOrientation: AVCaptureVideoOrientation {
        videoIO.videoOrientation
    }
    #endif

    public private(set) var isRunning = false

    /// A camera frame for the offscreen screen, with the settings it arrived under.
    private struct ScreenInput: @unchecked Sendable {
        let track: UInt8
        let sampleBuffer: CMSampleBuffer
        let isOffscreen: Bool
        let isMainTrack: Bool
    }

    /// Camera frames in flight to the screen: a few per track at most (the screen keeps the newest three anyway).
    private static let screenInputBuffering = 8

    #if os(iOS) || os(tvOS) || os(visionOS)
    /// The result of ``resumeInterruptedAudio()``.
    public enum AudioInterruptionResumeResult: Sendable, Equatable {
        /// No audio session interruption keeps the audio capture detached.
        case notInterrupted
        /// The audio devices are attached to the capture session again.
        case resumed
        /// The capture session did not take every audio device back; the audio stays interrupted.
        case failedToAttach
        /// The audio devices are attached again, but the running mixer's capture session did not
        /// start; the audio stays interrupted.
        case captureNotRunning
    }

    /// True while an audio session interruption keeps audio from being captured.
    ///
    /// `.began` detaches the microphone so video keeps running during a call. Only `.ended` with
    /// `.shouldResume` attaches it again, and iOS does not promise that end. Until then no audio samples
    /// reach the outputs. The state outlives `stopRunning()`; ``resumeInterruptedAudio()`` and
    /// attaching an audio device end it once the microphone is attached and the capture session of a
    /// running mixer runs. With the `.manual` capture session mode nothing is detached; the state only
    /// follows the interruption.
    public private(set) var isAudioInterrupted = false
    /// The last resume failure that was logged as a warning, so a retrying app does not repeat it.
    private var loggedAudioResumeFailure: String?
    #endif

    private var outputs: [any MediaMixerOutput] = []
    private var screenInput: AsyncStream<ScreenInput>.Continuation?
    private var subscriptions: [Task<Void, Never>] = []
    private var isInBackground = false
    /// The capture session keeps its running intent after a failed start, so runtime errors that
    /// every start repeats are bounded here.
    private var runtimeErrorRestartPolicy = CaptureRuntimeErrorRestartPolicy()
    private var didWarnRuntimeErrorRestartsUsedUp = false
    /// Changes on every real `startCapturing()` / `stopCapturing()`: a delayed runtime-error restart
    /// of an earlier capture run is dropped.
    private var captureRunGeneration = 0
    private lazy var audioIO = AudioCaptureUnit(session, isMultiTrackAudioMixingEnabled: isMultiTrackAudioMixingEnabled)
    private lazy var videoIO = VideoCaptureUnit(session)
    private lazy var session: (any CaptureSessionConvertible) = captureSessionMode.makeSession()
    @ScreenActor
    private lazy var displayLink = DisplayLinkChoreographer()

    /// Creates a new instance.
    ///
    /// - Parameters:
    ///   - captureSessionMode: Specifies the capture session mode.
    ///   - multiTrackAudioMixingEnabled: Specifies the feature to mix multiple audio tracks. For example, it is possible to mix .appAudio and .micAudio from ReplayKit.
    public init(
        captureSessionMode: CaptureSessionMode = .single,
        multiTrackAudioMixingEnabled: Bool = false
    ) {
        self.captureSessionMode = captureSessionMode
        self.isMultiTrackAudioMixingEnabled = multiTrackAudioMixingEnabled
    }

    /// Attaches a video device.
    ///
    /// If you want to use the multi-camera feature, please make create a MediaMixer with a multiCamSession mode for iOS.
    /// ```swift
    /// let mixer = MediaMixer(captureSessionMode: .multi)
    /// ```
    @available(tvOS 17.0, *)
    public func attachVideo(_ device: AVCaptureDevice?, track: UInt8 = 0, configuration: VideoDeviceConfigurationBlock? = nil) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try videoIO.attachVideo(track, device: device, configuration: configuration)
                continuation.resume()
            } catch {
                continuation.resume(throwing: Error.failedToAttach(error))
            }
        }
    }

    /// Configurations for a video device.
    @available(tvOS 17.0, *)
    public func configuration(video track: UInt8, configuration: VideoDeviceConfigurationBlock) throws {
        guard let unit = videoIO.devices[track] else {
            throw Error.deviceNotFound
        }
        try configuration(unit)
    }

    #if os(iOS) || os(macOS) || os(tvOS)
    /// Attaches an audio device.
    ///
    /// - Attention: You can perform multi-microphone capture by specifying as follows on macOS. Unfortunately, it seems that only one microphone is available on iOS.
    ///
    /// ```swift
    /// let mixer = MediaMixer(multiTrackAudioMixingEnabled: true)
    ///
    /// var audios = AVCaptureDevice.devices(for: .audio)
    /// if let device = audios.removeFirst() {
    ///    mixer.attachAudio(device, track: 0)
    /// }
    /// if let device = audios.removeFirst() {
    ///    mixer.attachAudio(device, track: 1)
    /// }
    /// ```
    @available(tvOS 17.0, *)
    public func attachAudio(_ device: AVCaptureDevice?, track: UInt8 = 0, configuration: AudioDeviceConfigurationBlock? = nil) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try audioIO.attachAudio(track, device: device, configuration: configuration)
                #if os(iOS) || os(tvOS)
                // Attaching a device is the app taking the audio back: it ends the interruption
                // only as a resume does, with every device attached and capture running. A failure
                // keeps the interruption (and is logged), so the app's next resume retries.
                if isAudioInterrupted && device != nil && resumeAudioCapture() == .resumed {
                    logger.info("Audio resumed after system interruption on attaching a device.")
                }
                #endif
                continuation.resume()
            } catch {
                continuation.resume(throwing: Error.failedToAttach(error))
            }
        }
    }

    /// Configurations for an audio device.
    @available(tvOS 17.0, *)
    public func configuration(audio track: UInt8, configuration: AudioDeviceConfigurationBlock) throws {
        guard let unit = audioIO.devices[track] else {
            throw Error.deviceNotFound
        }
        try configuration(unit)
    }

    /// Sets the device torch indicating wheter the turn on(TRUE) or not(FALSE).
    public func setTorchEnabled(_ torchEnabled: Bool) {
        videoIO.isTorchEnabled = torchEnabled
    }

    /// Sets the sessionPreset for the AVCaptureSession.
    @available(tvOS 17.0, *)
    public func setSessionPreset(_ sessionPreset: AVCaptureSession.Preset) {
        session.sessionPreset = sessionPreset
    }
    #endif

    #if os(iOS) || os(macOS)
    /// Sets the video orientation for stream.
    public func setVideoOrientation(_ videoOrientation: AVCaptureVideoOrientation) {
        videoIO.videoOrientation = videoOrientation
        // https://github.com/shogo4405/HaishinKit.swift/issues/190
        if videoIO.isTorchEnabled {
            videoIO.isTorchEnabled = true
        }
    }
    #endif

    /// Appends a CMSampleBuffer.
    /// - Parameters:
    ///   - sampleBuffer:The sample buffer to append.
    ///   - track: Track number used for mixing
    public func append(_ sampleBuffer: CMSampleBuffer, track: UInt8 = 0) {
        switch sampleBuffer.formatDescription?.mediaType {
        case .audio?:
            audioIO.append(track, buffer: sampleBuffer)
        case .video?:
            videoIO.append(track, buffer: sampleBuffer)
        default:
            break
        }
    }

    /// Sets the video mixier settings.
    public func setVideoMixerSettings(_ settings: VideoMixerSettings) {
        let mode = self.videoMixerSettings.mode
        if mode != settings.mode {
            setVideoRenderingMode(settings.mode)
        }
        videoIO.mixerSettings = settings
        Task { @ScreenActor in
            screen.videoTrackScreenObject.track = settings.mainTrack
        }
    }

    /// Sets the output frame rate of the mixer.
    ///
    /// This is distinct from the camera capture rate, which can be configured separately as shown below.
    /// ```swift
    /// try? await mixer.configuration(video: 0) { video in
    ///     try? video.setFrameRate(fps)
    /// }
    /// ```
    public func setFrameRate(_ frameRate: Float64) throws {
        switch videoMixerSettings.mode {
        case .passthrough:
            if #available(tvOS 17.0, *) {
                try videoIO.devices.first?.value.setFrameRate(frameRate)
            }
        case .offscreen:
            Task { @ScreenActor in
                displayLink.preferredFramesPerSecond = Int(frameRate)
            }
        }
        self.frameRate = frameRate
    }

    /// Sets the dynamic range mode.
    ///
    /// Warnings: It takes some time for changes to be applied to the camera device, so it’s better not to modify it dynamically during a live stream.
    public func setDynamicRangeMode(_ dynamicRangeMode: DynamicRangeMode) throws {
        guard self.dynamicRangeMode != dynamicRangeMode else {
            return
        }
        Task { @ScreenActor in
            screen.dynamicRangeMode = dynamicRangeMode
        }
        videoIO.dynamicRangeMode = dynamicRangeMode
        self.dynamicRangeMode = dynamicRangeMode
    }

    /// Sets the audio mixer settings.
    public func setAudioMixerSettings(_ settings: AudioMixerSettings) {
        audioIO.mixerSettings = settings
    }

    /// Sets the audio monitoring enabled or not.
    public func setMonitoringEnabled(_ monitoringEnabled: Bool) {
        audioIO.isMonitoringEnabled = monitoringEnabled
    }

    /// Starts capturing from input devices.
    ///
    /// Internally, it is called either when the view is attached or just before publishing. In other cases, please call this method if you want to manually start the capture.
    @available(tvOS 17.0, *)
    public func startCapturing() {
        guard !session.isRunning else {
            session.startRunningIfNeeded()
            return
        }
        // A new capture run starts a new series of runtime-error restarts.
        captureRunGeneration &+= 1
        runtimeErrorRestartPolicy = CaptureRuntimeErrorRestartPolicy()
        didWarnRuntimeErrorRestartsUsedUp = false
        session.startRunning()
        let synchronizationClock = session.synchronizationClock
        Task { @ScreenActor in
            screen.synchronizationClock = synchronizationClock
        }
        Task {
            for await runtimeError in session.runtimeError {
                await sessionRuntimeErrorOccured(runtimeError)
            }
        }
    }

    /// Stops capturing from input devices.
    @available(tvOS 17.0, *)
    public func stopCapturing() {
        guard session.isRunning else {
            return
        }
        session.stopRunning()
        captureRunGeneration &+= 1
        runtimeErrorRestartPolicy = CaptureRuntimeErrorRestartPolicy()
        didWarnRuntimeErrorRestartsUsedUp = false
        Task { @ScreenActor in
            screen.synchronizationClock = nil
        }
    }

    /// Appends an AVAudioBuffer.
    /// - Parameters:
    ///   - audioBuffer:The audio buffer to append.
    ///   - when: The audio time to append.
    ///   - track: Track number used for mixing.
    public func append(_ audioBuffer: AVAudioBuffer, when: AVAudioTime, track: UInt8 = 0) {
        audioIO.append(track, buffer: audioBuffer, when: when)
    }

    /// Configurations for the AVCaptureSession.
    /// - Attention: Internally, there is no need for developers to call beginConfiguration() and func commitConfiguration() as they are called automatically.
    @available(tvOS 17.0, *)
    public func configuration(_ lambda: @Sendable (_ session: AVCaptureSession) throws -> Void) rethrows {
        try session.configuration(lambda)
    }

    /// Adds an output observer.
    public func addOutput(_ output: some MediaMixerOutput) {
        guard !outputs.contains(where: { $0 === output }) else {
            return
        }
        outputs.append(output)
    }

    /// Removes an output observer.
    public func removeOutput(_ output: some MediaMixerOutput) {
        if let index = outputs.firstIndex(where: { $0 === output }) {
            outputs.remove(at: index)
        }
    }

    private func setVideoRenderingMode(_ mode: VideoMixerSettings.Mode) {
        guard isRunning else {
            return
        }
        switch mode {
        case .passthrough:
            Task { @ScreenActor in
                displayLink.stopRunning()
            }
        case .offscreen:
            Task { @ScreenActor in
                displayLink.preferredFramesPerSecond = await Int(frameRate)
                displayLink.startRunning()
                for await updateFrame in displayLink.updateFrames {
                    guard let buffer = screen.makeSampleBuffer(updateFrame) else {
                        continue
                    }
                    for output in await self.outputs where await output.videoTrackId == UInt8.max {
                        output.mixer(self, didOutput: buffer)
                    }
                }
            }
        }
    }

    #if os(iOS) || os(tvOS) || os(visionOS)
    private func setInBackground(_ isInBackground: Bool) {
        self.isInBackground = isInBackground
        if !isInBackground {
            // A return to the foreground starts a new series of runtime-error restarts, as the
            // warning says: the base restarted after every runtime error.
            runtimeErrorRestartPolicy = CaptureRuntimeErrorRestartPolicy()
            didWarnRuntimeErrorRestartsUsedUp = false
        }
        guard #available(tvOS 17.0, *), !session.isMultitaskingCameraAccessEnabled else {
            return
        }
        if isInBackground {
            videoIO.suspend()
        } else {
            videoIO.resume()
            session.startRunningIfNeeded()
        }
    }

    /// Attaches the audio capture again after an audio session interruption that ended without
    /// `.shouldResume` or did not end at all.
    ///
    /// The mixer never activates the `AVAudioSession` itself: the app decides when to take the audio
    /// back (for example once it is active and no call or other audio would be cut) and calls
    /// `AVAudioSession.sharedInstance().setActive(true)` before this method. Without an active session
    /// the attached microphone delivers no samples.
    @available(tvOS 17.0, *)
    @discardableResult
    public func resumeInterruptedAudio() -> AudioInterruptionResumeResult {
        guard isAudioInterrupted else {
            return .notInterrupted
        }
        let result = resumeAudioCapture()
        if result == .resumed {
            logger.info("Audio resumed after system interruption on request.")
        }
        return result
    }

    /// Attaches the suspended audio devices and, for a running mixer in the foreground, makes sure the
    /// capture session runs. Ends the interruption only when both hold.
    @available(tvOS 17.0, *)
    private func resumeAudioCapture() -> AudioInterruptionResumeResult {
        if case .rejected(let parts) = audioIO.resumeCapture() {
            warnAudioResumeFailure("Audio capture could not be attached again after the system interruption: the capture session rejected the \(parts.joined(separator: ", ")).")
            return .failedToAttach
        }
        // In the background the system stops capture; it runs again when the app returns.
        // `session.isRunning` is the capture intent (`startCapturing()` / `stopCapturing()`).
        if session.isRunning && captureSessionMode != .manual && !isInBackground {
            session.startRunningIfNeeded()
            guard session.isCapturing else {
                warnAudioResumeFailure("Audio capture is attached again after the system interruption, but the capture session is not running.")
                return .captureNotRunning
            }
        }
        isAudioInterrupted = false
        loggedAudioResumeFailure = nil
        return .resumed
    }

    private func warnAudioResumeFailure(_ message: String) {
        guard message != loggedAudioResumeFailure else {
            return
        }
        loggedAudioResumeFailure = message
        logger.warn(message)
    }

    @available(tvOS 17.0, *)
    func didAudioSessionInterruption(_ notification: Notification) {
        guard
            let userInfo = notification.userInfo,
            let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        switch type {
        case .began:
            // video capture continues even while an incoming call is ringing.
            audioIO.suspend()
            isAudioInterrupted = true
            loggedAudioResumeFailure = nil
            session.startRunningIfNeeded()
            logger.info("Audio suspended due to system interruption. \(Self.describe(userInfo)) inBackground=\(isInBackground)")
        case .ended:
            let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue ?? 0)
            guard options.contains(.shouldResume) else {
                logger.info("Audio interruption ended without shouldResume. audioInterrupted=\(isAudioInterrupted) \(Self.describe(userInfo))")
                return
            }
            guard isAudioInterrupted else {
                logger.info("Audio interruption ended, audio already resumed.")
                return
            }
            if resumeAudioCapture() == .resumed {
                logger.info("Audio resumed after system interruption")
            }
        default: ()
        }
    }

    private static func describe(_ userInfo: [AnyHashable: Any]) -> String {
        userInfo.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
    }
    #endif

    /// Restarts the capture session after a runtime error, bounded by `runtimeErrorRestartPolicy`.
    ///
    /// Only a capture session that should run and does not is restarted (and counted): an error
    /// queued behind a restart that already worked, or one after `stopCapturing()`, changes nothing.
    @available(tvOS 17.0, *)
    private func restartCaptureAfterRuntimeError(_ error: AVError, onlyInForeground: Bool) async {
        guard needsRuntimeErrorRestart(onlyInForeground: onlyInForeground) else {
            return
        }
        guard let delay = runtimeErrorRestartPolicy.nextRestartDelay(now: Self.monotonicSeconds()) else {
            if !didWarnRuntimeErrorRestartsUsedUp {
                didWarnRuntimeErrorRestartsUsedUp = true
                logger.warn("Capture session not restarted after runtime error \(error.errorCode): it already had \(CaptureRuntimeErrorRestartPolicy.maxRestarts) restarts in a row. A runtime error after \(Int(CaptureRuntimeErrorRestartPolicy.quietPeriod)) s without a restart, a return to the foreground or startCapturing() starts it again.")
            }
            return
        }
        didWarnRuntimeErrorRestartsUsedUp = false
        if 0 < delay {
            let captureRun = captureRunGeneration
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            // Stop (and a new capture run), a return to the foreground or another restart may
            // have settled it meanwhile; a skipped restart is not counted.
            guard captureRun == captureRunGeneration,
                  needsRuntimeErrorRestart(onlyInForeground: onlyInForeground) else {
                return
            }
        }
        runtimeErrorRestartPolicy.recordRestart(now: Self.monotonicSeconds())
        logger.info("Restarting the capture session after runtime error \(error.errorCode) (restart \(runtimeErrorRestartPolicy.restartsInARow) in a row).")
        session.startRunningIfNeeded()
    }

    @available(tvOS 17.0, *)
    private func needsRuntimeErrorRestart(onlyInForeground: Bool) -> Bool {
        session.isRunning && !session.isCapturing && !(onlyInForeground && isInBackground)
    }

    /// Seconds of a clock that keeps counting while the device sleeps, so a locked phone's sleep
    /// counts towards the policy's quiet period.
    private static func monotonicSeconds() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    @available(tvOS 17.0, *)
    private func sessionRuntimeErrorOccured(_ error: AVError) async {
        switch error.code {
        #if os(iOS) || os(tvOS) || os(visionOS)
        case .mediaServicesWereReset:
            await restartCaptureAfterRuntimeError(error, onlyInForeground: false)
        #endif
        #if os(iOS) || os(tvOS) || os(macOS)
        case .unsupportedDeviceActiveFormat:
            guard let device = error.device, let format = device.videoFormat(
                width: session.sessionPreset.width ?? Int32.max,
                height: session.sessionPreset.height ?? Int32.max,
                frameRate: frameRate,
                isMultiCamSupported: session.isMultiCamSessionEnabled
            ), device.activeFormat != format else {
                return
            }
            do {
                try device.lockForConfiguration()
                device.activeFormat = format
                if format.isFrameRateSupported(frameRate) {
                    device.activeVideoMinFrameDuration = CMTime(value: 100, timescale: CMTimeScale(100 * frameRate))
                    device.activeVideoMaxFrameDuration = CMTime(value: 100, timescale: CMTimeScale(100 * frameRate))
                }
                device.unlockForConfiguration()
                session.startRunningIfNeeded()
            } catch {
                logger.warn(error)
            }
        #endif
        case .unknown:
            // AVFoundationErrorDomain Code=-11800 "The operation could not be completed"
            if error.errorCode == -11800 && !isInBackground {
                await restartCaptureAfterRuntimeError(error, onlyInForeground: true)
            }
        default:
            break
        }
    }
}

extension MediaMixer: AsyncRunner {
    // MARK: AsyncRunner
    public func startRunning() async {
        guard !isRunning else {
            return
        }
        isRunning = true
        setVideoRenderingMode(videoMixerSettings.mode)
        if #available(tvOS 17.0, *) {
            startCapturing()
        }
        // One consumer on the screen's actor takes the camera frames in order (a task per frame cost a task and a hop
        // back here for the settings, 60 times a second).
        let (screenInputs, screenInput) = AsyncStream.makeStream(
            of: ScreenInput.self,
            bufferingPolicy: .bufferingNewest(Self.screenInputBuffering)
        )
        self.screenInput = screenInput
        // Holds the screen, not the mixer: a stopped mixer is released at once.
        Task { @ScreenActor [weak self] in
            guard let screen = self?.screen else {
                return
            }
            for await input in screenInputs where input.isOffscreen {
                screen.append(input.track, buffer: input.sampleBuffer)
                if input.isMainTrack {
                    screen.setVideoCaptureLatency(input.sampleBuffer.presentationTimeStamp)
                }
            }
        }
        Task {
            for await inputs in videoIO.inputs {
                let videoMixerSettings = self.videoMixerSettings
                screenInput.yield(ScreenInput(
                    track: inputs.0,
                    sampleBuffer: inputs.1,
                    isOffscreen: videoMixerSettings.mode == .offscreen,
                    isMainTrack: videoMixerSettings.mainTrack == inputs.0
                ))
                for output in outputs where await output.videoTrackId == inputs.0 {
                    output.mixer(self, didOutput: inputs.1)
                }
            }
            screenInput.finish()
        }
        Task {
            for await video in videoIO.output {
                for output in outputs where await output.videoTrackId == UInt8.max {
                    output.mixer(self, didOutput: video)
                }
            }
        }
        Task {
            for await audio in audioIO.output {
                for output in outputs where await output.audioTrackId == UInt8.max {
                    output.mixer(self, didOutput: audio.0, when: audio.1)
                }
            }
        }
        #if os(iOS) || os(tvOS) || os(visionOS)
        subscriptions.append(Task {
            for await _ in NotificationCenter.default.notifications(
                named: UIApplication.didEnterBackgroundNotification
            ) {
                setInBackground(true)
            }
        })
        subscriptions.append(Task {
            for await _ in NotificationCenter.default.notifications(
                named: UIApplication.willEnterForegroundNotification
            ) {
                setInBackground(false)
            }
        })
        if #available(tvOS 17.0, *) {
            subscriptions.append(Task {
                for await notification in NotificationCenter.default.notifications(
                    named: AVAudioSession.interruptionNotification,
                    object: AVAudioSession.sharedInstance()
                ) {
                    didAudioSessionInterruption(notification)
                }
            })
        }
        #endif
    }

    public func stopRunning() async {
        guard isRunning else {
            return
        }
        if #available(tvOS 17.0, *) {
            stopCapturing()
        }
        audioIO.finish()
        videoIO.finish()
        screenInput?.finish()
        screenInput = nil
        subscriptions.forEach { $0.cancel() }
        subscriptions.removeAll()
        // Wait for the task to finish to prevent memory leaks.
        await Task { @ScreenActor in
            displayLink.stopRunning()
            screen.reset()
        }.value
        isRunning = false
    }
}
