import AVFoundation
import Foundation
import Testing

@testable import HaishinKit

@Suite(.disabled(if: TestEnvironment.isCI))
struct MediaMixerTests {
    @Test func videoConfiguration() async throws {
        let mixer = MediaMixer()
        await #expect(throws: (MediaMixer.Error).self) {
            try await mixer.configuration(video: 0) { _ in }
        }
        try await mixer.attachVideo(AVCaptureDevice.default(for: .video), track: 0) { unit in
            #expect(throws: (any Error).self) {
                try unit.setFrameRate(60)
            }
        }
        try await mixer.configuration(video: 0) { _ in }
    }

    @Test func release() async {
        weak var weakMixer: MediaMixer?
        _ = await {
            let mixer = MediaMixer(captureSessionMode: .manual)
            await mixer.startRunning()
            try? await Task.sleep(nanoseconds: 1)
            await mixer.stopRunning()
            try? await Task.sleep(nanoseconds: 1)
            weakMixer = mixer
        }()
        #expect(weakMixer == nil)
    }

    @Test func release_with_multimode() async {
        weak var weakMixer: MediaMixer?
        _ = await {
            let mixer = MediaMixer(captureSessionMode: .multi)
            await mixer.startRunning()
            try? await Task.sleep(nanoseconds: 1)
            await mixer.stopRunning()
            try? await Task.sleep(nanoseconds: 1)
            weakMixer = mixer
        }()
        #expect(weakMixer == nil)
    }

    @Test func currentFrameRate() async throws {
        let mixer = MediaMixer()
        try await mixer.setFrameRate(60)
        #expect(await mixer.frameRate == 60)
    }
}

#if os(iOS)
/// The interruption handler is called directly: posting `AVAudioSession.interruptionNotification`
/// would reach every observer in the test process (e.g. VideoCodec), not just this mixer.
@Suite struct MediaMixerAudioInterruptionTests {
    @Test func began_detachesTheAudio() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        #expect(await mixer.isAudioInterrupted == false)

        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        #expect(await mixer.isAudioInterrupted)
    }

    @Test func endedWithShouldResume_attachesTheAudioAgain() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        await mixer.didAudioSessionInterruption(Self.interruption(.ended, options: .shouldResume))

        #expect(await mixer.isAudioInterrupted == false)
    }

    @Test func endedWithoutShouldResume_keepsTheAudioDetached() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        await mixer.didAudioSessionInterruption(Self.interruption(.ended))

        #expect(await mixer.isAudioInterrupted)
    }

    @Test func resumeWithoutInterruption_changesNothing() async {
        let mixer = MediaMixer(captureSessionMode: .manual)

        #expect(await mixer.resumeInterruptedAudio() == .notInterrupted)
        #expect(await mixer.isAudioInterrupted == false)
    }

    @Test func resumeAfterBeganWithoutEnded_attachesTheAudioAgain() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        #expect(await mixer.resumeInterruptedAudio() == .resumed)
        #expect(await mixer.isAudioInterrupted == false)
        #expect(await mixer.resumeInterruptedAudio() == .notInterrupted)
    }

    @Test func interruptionStateOutlivesStop() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.startRunning()
        await mixer.didAudioSessionInterruption(Self.interruption(.began))
        await mixer.stopRunning()

        #expect(await mixer.isAudioInterrupted)
        #expect(await mixer.resumeInterruptedAudio() == .resumed)
    }

    @Test func detachingTheAudioDeviceKeepsTheInterruption() async throws {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        try await mixer.attachAudio(nil)

        #expect(await mixer.isAudioInterrupted)
    }

    @Test(.enabled(if: AVCaptureDevice.default(for: .audio) != nil, "needs a microphone"))
    func attachingAnAudioDeviceDuringAnInterruption_resumesTheAudio() async throws {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        try await mixer.attachAudio(AVCaptureDevice.default(for: .audio))

        #expect(await mixer.isAudioInterrupted == false)
        #expect(await mixer.resumeInterruptedAudio() == .notInterrupted)
    }

    @Test func endedWithShouldResumeAfterRequestedResume_keepsTheAudioResumed() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))
        #expect(await mixer.resumeInterruptedAudio() == .resumed)

        await mixer.didAudioSessionInterruption(Self.interruption(.ended, options: .shouldResume))

        #expect(await mixer.isAudioInterrupted == false)
    }

    @Test func endedWithoutShouldResumeAfterRequestedResume_keepsTheAudioResumed() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.didAudioSessionInterruption(Self.interruption(.began))
        #expect(await mixer.resumeInterruptedAudio() == .resumed)

        await mixer.didAudioSessionInterruption(Self.interruption(.ended))

        #expect(await mixer.isAudioInterrupted == false)
    }

    @Test func resumeOfARunningManualMixer_doesNotWaitForACaptureSession() async {
        let mixer = MediaMixer(captureSessionMode: .manual)
        await mixer.startRunning()
        await mixer.didAudioSessionInterruption(Self.interruption(.began))

        #expect(await mixer.resumeInterruptedAudio() == .resumed)
        #expect(await mixer.isAudioInterrupted == false)
        await mixer.stopRunning()
    }

    private static func interruption(
        _ type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions = []
    ) -> Notification {
        var userInfo: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended {
            userInfo[AVAudioSessionInterruptionOptionKey] = options.rawValue
        }
        return Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: userInfo)
    }
}
#endif
