#if os(tvOS)
import AVFoundation
import AVKit
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration, .hdr), .serialized)
@MainActor
struct MPVTVDisplayMatchingTests {

    fileprivate final class DisplayManager: NSObject {

        var matchingEnabled = true
        var switching = false
        var startsSwitchOnAssignment = false
        var assignments: [AVDisplayCriteria?] = []
    }

    @Test
    func `paused preparation uses real AVKit criteria and notification adapters`() async throws {
        let manager = DisplayManager()
        manager.startsSwitchOnAssignment = true
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, manager: manager, state: .loading, isPaused: true)
        #expect(manager.assignments.isEmpty)
        let wait = Task { await coordinator.prepare(timeout: .seconds(3)) }
        try await eventually("pre-playback AVKit criteria") { manager.preferredDisplayCriteria != nil }
        manager.switching = true
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchStart, object: manager)
        #expect(coordinator.isDisplayModeSwitchInProgress)
        manager.switching = false
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchEnd, object: manager)
        #expect(await wait.value == .switchCompleted)
        update(coordinator, manager: manager, state: .paused)
        #expect(manager.assignments.count == 1)
    }

    @Test
    func `frame rate and late Dolby validation reach the actual criteria setter`() throws {
        let manager = DisplayManager()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, manager: manager)

        #expect(manager.assignments.count == 1)

        let first = try #require(manager.preferredDisplayCriteria)

        update(coordinator, manager: manager, state: .seeking)
        update(coordinator, manager: manager, state: .paused)

        #expect(manager.assignments.count == 1)
        update(coordinator, manager: manager, fps: 24)

        #expect(manager.assignments.count == 2)
        #expect(manager.preferredDisplayCriteria !== first)

        update(coordinator, manager: manager, fps: 24, dolbyVision: .init(
            effectiveProfile: 8,
            effectiveBaseLayerCompatibilityID: 1,
            nativeValidation: .validated
        ))

        #expect(manager.assignments.count == 3)
        coordinator.detach()

        #expect(manager.preferredDisplayCriteria == nil)
        #expect(manager.assignments.count == 4)
    }

    @Test
    func `mode switch and settings notifications resume deferred matching`() {
        let manager = DisplayManager()
        let coordinator = MPVDisplayMatchingCoordinator()
        var switches: [MPVDisplayMatchingCoordinator.ModeSwitch] = []
        coordinator.displayModeSwitchDidChange = { switches.append($0) }
        defer { coordinator.detach() }
        update(coordinator, manager: manager)
        manager.switching = true
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchStart, object: manager)
        update(coordinator, manager: manager, fps: 60)

        #expect(manager.assignments.count == 1)
        #expect(switches == [.switching])
        manager.switching = false
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchEnd, object: manager)

        #expect(manager.assignments.count == 2)
        #expect(switches == [.switching, .idle])
        manager.matchingEnabled = false
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchSettingsChanged, object: manager)

        #expect(manager.preferredDisplayCriteria == nil)
        manager.matchingEnabled = true
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchSettingsChanged, object: manager)

        #expect(manager.preferredDisplayCriteria != nil)
        #expect(manager.assignments.count == 4)
    }

    @Test
    func `shared display notifications release the window display pause`() {
        let manager = DisplayManager()
        let sharedDisplaySender = NSObject()
        let coordinator = MPVDisplayMatchingCoordinator()
        var switches: [MPVDisplayMatchingCoordinator.ModeSwitch] = []
        coordinator.displayModeSwitchDidChange = { switches.append($0) }
        defer { coordinator.detach() }
        update(coordinator, manager: manager)
        manager.switching = true
        // A media refresh can observe the switch even when its start notification
        // came from a shared display object rather than the window's manager.
        update(coordinator, manager: manager, fps: 60)
        #expect(switches == [.switching])
        manager.switching = false
        NotificationCenter.default.post(name: .AVDisplayManagerModeSwitchEnd, object: sharedDisplaySender)
        #expect(switches == [.switching, .idle])
        #expect(manager.assignments.count == 2)
    }

    @Test
    func `surface handoff retains criteria until the current owner detaches`() {
        let manager = DisplayManager()
        let old = MPVDisplayMatchingCoordinator()
        let current = MPVDisplayMatchingCoordinator()

        defer { old.detach()
            current.detach()
        }

        update(old, manager: manager)
        update(current, manager: manager)
        old.detach()

        #expect(manager.assignments.count == 1)
        #expect(manager.preferredDisplayCriteria != nil)
        update(current, manager: manager, state: .stopped)
        #expect(manager.assignments.count == 1)
        current.detach()

        #expect(manager.assignments.count == 2)
        #expect(manager.preferredDisplayCriteria == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func `same format replacement never clears display criteria`(stop: Bool, lateTiming: Bool) throws {
        let manager = DisplayManager()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, manager: manager)
        try #require(manager.assignments.count == 1)
        if stop {
            update(coordinator, manager: manager, state: .stopped)
        }
        update(coordinator, manager: manager, fps: nil, state: .loading, generation: 2)
        if lateTiming {
            update(coordinator, manager: manager, fps: nil, state: .ready, generation: 2)
        }
        update(coordinator, manager: manager, state: .playing, generation: 2)
        #expect(manager.assignments.map { $0 != nil } == [true])
        #expect(coordinator.content?.refreshRate == Float(24000.0 / 1001))
    }

    private func update(
        _ coordinator: MPVDisplayMatchingCoordinator,
        manager: any MPVAVDisplayManaging,
        fps: Double? = 24000.0 / 1001,
        state: MPVPlaybackState = .playing,
        isPaused: Bool? = nil,
        dolbyVision: MPVDolbyVisionStatus = .unknown,
        generation: UInt64 = 1
    ) {
        coordinator.update(
            target: MPVTVDisplayMatchingTarget(manager: manager),
            media: .init(
                videoCodec: "hevc",
                dimensions: .init(width: 3840, height: 1606),
                framesPerSecond: fps,
                hdr: .init(source: .init(
                    primaries: "bt.2020",
                    transferFunction: .pq,
                    dolbyVisionProfile: 8,
                    dolbyVisionLevel: 6,
                    dolbyVisionBaseLayerCompatibilityID: 1
                ))
            ),
            mediaGeneration: generation,
            playbackRate: 1,
            state: state,
            isActive: true,
            outputUsesHDR: true,
            videoOutput: .sampleBuffer,
            dolbyVisionStatus: dolbyVision,
            isPaused: isPaused
        )
    }
}

extension MPVTVDisplayMatchingTests.DisplayManager: MPVAVDisplayManaging {

    var isDisplayCriteriaMatchingEnabled: Bool {
        matchingEnabled
    }

    var isDisplayModeSwitchInProgress: Bool {
        switching
    }

    var preferredDisplayCriteria: AVDisplayCriteria? {
        get { assignments.last ?? nil }
        set {
            assignments.append(newValue)
            if newValue != nil, startsSwitchOnAssignment {
                switching = true
            }
        }
    }
}
#endif
