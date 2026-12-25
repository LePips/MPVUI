import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit), .serialized)
struct MPVEngineEventTests {

    @Test
    func `advancing playlist retires only file local policy`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.expandedPlaylistEntries = [12 ... 13]
            engine.deferredPlaylistEndStatus = 0
            engine.fileLocalPlaybackPolicyOverrides = ["vid", "cache-pause-wait"]
            engine.desiredProperties = ["file-local-options/vid": "3", "file-local-options/cache-pause-wait": "7", "cache-secs": "18"]
            var start = mpv_event_start_file()
            start.playlist_entry_id = 13
            withUnsafeMutablePointer(to: &start) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_START_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }
            #expect(engine.fileLocalPlaybackPolicyOverrides.isEmpty)
            #expect(engine.desiredProperties == ["cache-secs": "18"])
        }
    }

    @Test(arguments: ["fatal", "pause", "seek", "overflow", "replace", "reconfigure"])
    func `interrupted startup discards clock evidence`(_ action: String) {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.hasPlaybackStarted = true
            engine.isPaused = false
            engine.initialAudioPTS = 0.1
            engine.audioStartupLoadTime = 1
            engine.nativeLoadStart = 1
            switch action {
            case "fatal": engine.publishFatalError(.clientUnavailable)

            case "pause":
                engine.isPaused = true
                engine.publishState(.buffering)

            case "replace": engine.resetMediaObservations()

            default:
                var event = mpv_event()
                event.event_id = switch action {
                case "seek": MPV_EVENT_SEEK
                case "overflow": MPV_EVENT_QUEUE_OVERFLOW
                default: MPV_EVENT_AUDIO_RECONFIG
                }
                engine.handleEvent(event)
            }
            #expect(engine.audioStartupLoadTime == nil)
            #expect(engine.initialAudioPTS == nil)
            if ["fatal", "seek", "overflow"].contains(action) {
                #expect(engine.nativeLoadStart == nil)
            }
        }
    }

    @Test
    func `accepted start clears Dolby Vision evidence from the previous item`() {
        let engine = MPVSession(configuration: .init(videoOutput: .sampleBuffer)) { _ in }
        defer { engine.close() }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.requestedPlaylistEntryID = 2
            engine.activePlaylistEntryID = 1

            let consumed = engine.dolbyVisionResolver.consume(log: .init(
                prefix: "vo/avfoundation",
                level: .info,
                message: "MPVUI_NATIVE_DOLBY_VISION_VALIDATED: profile7-to81=no session-profile=5 session-compatibility=0"
            ))
            #expect(consumed)

            var start = mpv_event_start_file()
            start.playlist_entry_id = 1

            withUnsafeMutablePointer(to: &start) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_START_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
                #expect(engine.dolbyVisionResolver.status(source: .unknown, backend: .sampleBuffer).nativeValidation == .validated)
                pointer.pointee.playlist_entry_id = 2
                engine.handleEvent(event)

                let status = engine.dolbyVisionResolver.status(source: .unknown, backend: .sampleBuffer)
                #expect(status.nativeValidation == .unknown)
                #expect(status.effectiveProfile == nil)
            }
        }
    }

    @Test(arguments: [true, false], [29.0, 29.9995, 30.0])
    func `EOF completes only seeks that reached the requested endpoint`(knownDuration: Bool, target: Double) async {
        let result = await endDuringSeek(to: .init(position: .seconds(target), precision: .exact), knownDuration: knownDuration)
        #expect((result != nil) == (knownDuration && target >= 29.999))
    }

    @Test(arguments: [false, true])
    func `EOF settles a forward keyframe seek after the native seek begins`(sawSeek: Bool) async {
        let destination = MPVSeekCoordinator.Destination(position: .seconds(29), precision: .keyframes, prefersFollowingKeyframe: true)
        let result = await endDuringSeek(to: destination, knownDuration: true, sawSeek: sawSeek)
        if sawSeek {
            #expect(result?.target == .seconds(29) && result?.position == .seconds(30))
        } else {
            #expect(result == nil)
        }
    }

    @Test(arguments: [false, true])
    func `a matching seek replaces the waiter while keeping the submitted restart`(cancelReplacement: Bool) async throws {
        let engine = MPVSession(configuration: .init(automaticallyPlays: false)) { _ in }
        defer { engine.close() }
        let target = MPVSeekCoordinator.Destination(position: .seconds(4), precision: .exact)
        engine.queue.sync {
            engine.currentGeneration = 7
            engine.mediaSource = .init(url: TestPaths.baselineMedia)
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            engine.lastSeekable = true
            engine.lastPosition = target.position
            engine.seeks.didSubmit(target, generation: 7)
        }
        let first = Task { try await engine.seekAndWait(to: target.position) }
        defer { first.cancel() }
        try await eventually("the first waiter joins the submitted seek") {
            engine.queue.sync { engine.seeks.waiter != nil && engine.seeks.queued == nil }
        }
        let replacement = Task { try await engine.seekAndWait(to: target.position) }
        defer { replacement.cancel() }
        await #expect(throws: CancellationError.self) { try await first.value }
        if cancelReplacement {
            replacement.cancel()
            await #expect(throws: CancellationError.self) { try await replacement.value }
        }
        engine.queue.sync {
            #expect(engine.seeks.queued == nil)
            var event = mpv_event()
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.seeks.inFlight?.destination == target)
            #expect((engine.seeks.waiter == nil) == cancelReplacement)
            event.event_id = MPV_EVENT_SEEK
            engine.handleEvent(event)
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.seeks.pendingDestination() == nil)
        }
        if !cancelReplacement {
            let result = try await replacement.value
            #expect(result.generation == 7 && result.target == target.position && result.position == target.position)
        }
    }

    @Test
    func `a matching timestamp cannot bypass precision direction generation or pending video realignment`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            engine.currentGeneration = 5
            engine.isFileLoaded = true
            engine.lastSeekable = true
            let target = MPVSeekCoordinator.Destination(position: .seconds(4), precision: .keyframes)
            let earlier = MPVSeekCoordinator.Destination(position: target.position, precision: .exact)
            var forward = target
            forward.prefersFollowingKeyframe = true
            for (current, generation) in [(earlier, UInt64(5)), (forward, 5), (target, 4)] {
                engine.seeks.didSubmit(current, generation: generation)
                engine.requestSeek(.absolute(target.position), precision: target.precision)
                #expect(engine.seeks.queued == target)
            }
            engine.seeks.didSubmit(target, generation: 5)
            engine.seeks.enqueue(target)
            engine.requestSeek(.absolute(target.position), precision: target.precision)
            #expect(engine.seeks.queued == target)
        }
    }

    @Test(arguments: [false, true])
    func `queued seeks survive an unrelated restart and report a later native rejection`(awaitsResult: Bool) async throws {
        let engine = MPVSession(configuration: .init(automaticallyPlays: false)) { _ in }
        defer { engine.close() }
        let first = MPVSeekCoordinator.Destination(position: .seconds(1), precision: .exact)
        let next = MPVSeekCoordinator.Destination(position: .seconds(4), precision: .keyframes)
        engine.queue.sync {
            // Model queued events from an item that mpv has already retired.
            // The idle native client will reject the next seek when it is dispatched.
            engine.createHandle()
            engine.drainEvents()
            engine.mediaSource = .init(url: TestPaths.baselineMedia)
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            engine.lastSeekable = true
            engine.seeks.didSubmit(first)
        }

        let waiter: Task<MPVSeekResult, any Error>?
        if awaitsResult {
            waiter = Task { try await engine.seekAndWait(to: next.position, precision: next.precision) }
        } else {
            waiter = nil
            try engine.sendSeek(.absolute(next.position), precision: next.precision)
        }
        defer { waiter?.cancel() }
        try await eventually("the newer seek waits for the outstanding native command") {
            engine.queue.sync { engine.seeks.queued == next }
        }

        engine.queue.sync {
            var event = mpv_event()
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.seeks.queued == next && engine.seeks.inFlight?.destination == first)

            event.event_id = MPV_EVENT_SEEK
            engine.handleEvent(event)
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.seeks.pendingDestination() == nil)
        }

        let code = MPV_ERROR_COMMAND.rawValue
        let message = engine.mpvErrorMessage(code)
        if let waiter {
            let error = MPVPlayerError.seekFailed(code: code, message: message)
            await #expect(throws: error) { try await waiter.value }
            #expect(engine.snapshot.error == error)
        } else {
            #expect(engine.snapshot.error == .commandFailed(context: "Seek", code: code, message: message))
        }
        #expect(engine.snapshot.state.error == nil)
    }

    @Test(arguments: ["cancel", "timeout", "fatal"])
    func `an interrupted queued seek cannot run after its predecessor restarts`(interruption: String) async throws {
        let session = MPVSession(configuration: .init(automaticallyPlays: false)) { _ in }
        defer { session.close() }
        let first = MPVSeekCoordinator.Destination(position: .seconds(1), precision: .exact)
        session.queue.sync {
            session.mediaSource = .init(url: TestPaths.baselineMedia)
            session.playbackRequestIsActive = true
            session.isFileLoaded = true
            session.hasPlaybackStarted = true
            session.lastSeekable = true
            session.seeks.didSubmit(first)
            session.seeks.didSeek()
        }
        let request = Task {
            try await session.seekAndWait(to: .seconds(5), timeout: interruption == "timeout" ? .milliseconds(200) : .seconds(8))
        }
        defer { request.cancel() }
        try await eventually("the later seek awaits the native restart") {
            session.queue.sync { session.seeks.queued?.position == .seconds(5) }
        }
        switch interruption {
        case "cancel":
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }

        case "fatal":
            session.queue.sync { session.publishFatalError(.clientCreationFailed) }
            await #expect(throws: MPVPlayerError.clientCreationFailed) { try await request.value }

        default:
            await #expect(throws: MPVPlayerError.seekTimedOut) { try await request.value }
        }
        session.queue.sync {
            #expect(session.seeks.waiter == nil && session.seeks.queued == nil)
            #expect(session.seeks.inFlight?.destination == (interruption == "fatal" ? nil : first))
            #expect(!session.advanceSeekOnRestart())
            #expect(session.seeks.pendingDestination() == nil)
        }
    }

    @Test(arguments: [false, true])
    func `a late restart or relative seek cannot use an expired request`(superseded: Bool) async {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }

        do {
            let _: MPVSeekResult = try await withCheckedThrowingContinuation { continuation in
                engine.queue.sync {
                    let target = MPVSeekCoordinator.Destination(position: .seconds(4), precision: .exact)
                    engine.playbackRequestIsActive = true
                    engine.isFileLoaded = true
                    engine.lastSeekable = true
                    engine.lastPosition = target.position
                    engine.seeks.replace(with: .init(
                        deadline: .now - .milliseconds(1),
                        generation: engine.currentGeneration,
                        destination: target,
                        cancellation: .init(),
                        continuation: continuation
                    ))
                    if superseded {
                        engine.seeks.didSubmit(.init(position: .seconds(1), precision: .exact))
                        engine.seeks.enqueue(target)
                        engine.requestSeek(.relative(.seconds(2)), precision: .exact)
                        #expect(engine.seeks.queued?.position == .seconds(3))
                    } else {
                        engine.seeks.didSubmit(target)
                        engine.seeks.didSeek()
                        var event = mpv_event()
                        event.event_id = MPV_EVENT_PLAYBACK_RESTART
                        engine.handleEvent(event)
                        #expect(engine.seeks.waiter == nil && engine.seeks.inFlight == nil)
                    }
                }
            }
            Issue.record("An expired seek completed successfully")
        } catch {
            #expect(error as? MPVPlayerError == .seekTimedOut)
        }
    }

    @Test
    func `metadata observations clear unavailable values and identify properties without borrowed names`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }

        engine.queue.sync {
            engine.playbackRequestIsActive = true

            func deliver(_ property: inout mpv_event_property, id: UInt64) {
                withUnsafeMutablePointer(to: &property) { pointer in
                    var event = mpv_event()
                    event.event_id = MPV_EVENT_PROPERTY_CHANGE
                    event.reply_userdata = id
                    event.data = UnsafeMutableRawPointer(pointer)
                    engine.handleEvent(event)
                }
            }

            let chapterID = UInt64(MPVSession.observedProperties.firstIndex(of: "chapter")! + 1)
            let durationID = UInt64(MPVSession.observedProperties.firstIndex(of: "duration")! + 1)
            var property = mpv_event_property()
            property.format = MPV_FORMAT_INT64

            for chapter: Int64 in [2, -1, 0] {
                var value = chapter

                withUnsafeMutablePointer(to: &value) { pointer in
                    property.data = UnsafeMutableRawPointer(pointer)
                    deliver(&property, id: chapterID)
                }

                #expect(engine.latestSnapshot.currentChapterIndex == (chapter < 0 ? nil : Int(chapter)))
            }

            property.format = MPV_FORMAT_NONE
            property.data = nil
            deliver(&property, id: chapterID)
            #expect(engine.latestSnapshot.currentChapterIndex == nil)

            for seconds in [4.25, Double.nan, .infinity, -2] {
                var value = seconds

                property.format = MPV_FORMAT_DOUBLE

                withUnsafeMutablePointer(to: &value) { pointer in
                    property.data = UnsafeMutableRawPointer(pointer)
                    deliver(&property, id: durationID)
                }

                #expect(engine.latestSnapshot.duration == (seconds == 4.25 ? .seconds(4.25) : .zero))
            }

            let before = engine.lifecycleDiagnostics.engineActivity.propertyChangeEvents

            property.format = MPV_FORMAT_NONE
            property.data = nil
            deliver(&property, id: 0)
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyChangeEvents == before)
        }
    }

    @Test(arguments: [("yes", true as Bool?), ("no", false as Bool?), ("unknown", nil as Bool?)])
    func `decoder session evidence only updates the matching active media`(hardware: String, expected: Bool?) {
        let engine = MPVSession(configuration: .init(logLevel: .none)) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.requestedPlaylistEntryID = 2
            engine.activePlaylistEntryID = 1
            engine.videoToolboxSessionUsesHardware = true

            "ffmpeg/video".withCString { prefix in
                "info".withCString { level in
                    "MPVUI_VIDEOTOOLBOX_SESSION: hardware=\(hardware) native-dovi=no".withCString { text in
                        var log = mpv_event_log_message()
                        log.prefix = prefix
                        log.level = level
                        log.text = text

                        withUnsafeMutablePointer(to: &log) { pointer in
                            var event = mpv_event()
                            event.event_id = MPV_EVENT_LOG_MESSAGE
                            event.data = UnsafeMutableRawPointer(pointer)
                            engine.handleEvent(event)

                            #expect(engine.videoToolboxSessionUsesHardware == true)
                            engine.activePlaylistEntryID = 2
                            engine.handleEvent(event)

                            #expect(engine.videoToolboxSessionUsesHardware == expected)
                        }
                    }
                }
            }
        }
    }

    @Test
    @MainActor
    func `native output rejection reports one fatal error without requesting a replacement`() async throws {
        var rejected: [String] = []

        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null"],
            logLevel: .none,
            videoOutput: .sampleBuffer
        )) { emission in
            if case let .error(.nativeVideoOutputUnavailable(reason), fatal: true) = emission.update {
                rejected.append(reason)
            }
        }

        engine.queue.sync {
            engine.mediaSource = .init(url: TestPaths.baselineMedia)
            engine.lastPosition = .seconds(3)
            engine.isPaused = true
            engine.playbackRequestIsActive = true
            engine.desiredProperties["vid"] = "1"

            "vo/avfoundation".withCString { prefix in
                "error".withCString { level in
                    "MPVUI_NATIVE_VIDEO_UNSUPPORTED: Rejected pixel format".withCString { text in
                        var log = mpv_event_log_message()
                        log.prefix = prefix
                        log.level = level
                        log.text = text

                        withUnsafeMutablePointer(to: &log) { pointer in
                            var event = mpv_event()
                            event.event_id = MPV_EVENT_LOG_MESSAGE
                            event.data = UnsafeMutableRawPointer(pointer)
                            engine.handleEvent(event)
                            engine.handleEvent(event)
                        }
                    }
                }
            }

            #expect(engine.didRejectNativeOutput && !engine.needsSourceLoad)
            #expect(!engine.playbackRequestIsActive)
            #expect(engine.videoOutput == .sampleBuffer)
            #expect(engine.fatalPlaybackError == .nativeVideoOutputUnavailable("Rejected pixel format"))
            #expect(engine.desiredProperties["vid"] == "1")
        }

        try await eventually("native rejection is published exactly once") { !rejected.isEmpty }

        #expect(rejected == ["Rejected pixel format"])
        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 1)
        _ = await engine.lifecycleSnapshot()

        engine.queue.sync {
            #expect(!engine.didRejectNativeOutput)
            #expect(engine.fatalPlaybackError == nil)
            #expect(engine.videoOutput == .sampleBuffer)
            #expect(!engine.needsSourceLoad && engine.handle != nil)
            #expect(engine.lifecycleDiagnostics.loadCommands == 1)
        }
    }

    @Test(arguments: ["demuxer", "ffmpeg/video", "vo/avfoundation"])
    func `ordinary log forwarding respects every severity threshold`(source: String) {
        let levels: [MPVSessionConfiguration.LogLevel] = [.none, .fatal, .error, .warning, .info, .status, .verbose, .debug, .trace]
        for (expectedCount, threshold) in levels.enumerated() {
            let engine = MPVSession(configuration: .init(logLevel: threshold)) { _ in }
            engine.queue.sync {
                source.withCString { prefix in
                    "A regular message".withCString { text in
                        for level in levels {
                            level.rawValue.withCString { levelPointer in
                                var message = mpv_event_log_message()
                                message.prefix = prefix
                                message.level = levelPointer
                                message.text = text
                                withUnsafeMutablePointer(to: &message) { pointer in
                                    var event = mpv_event()
                                    event.data = UnsafeMutableRawPointer(pointer)
                                    engine.handleLogMessage(event)
                                }
                            }
                        }
                    }
                }
                #expect(engine.lifecycleDiagnostics.engineActivity.publishedUpdates == Int64(expectedCount))
            }
        }
    }

    @Test
    @MainActor
    func `missing native log fields use safe defaults without dropping the message`() async throws {
        var logs: [MPVLogMessage] = []

        let engine = MPVSession(configuration: .init(logLevel: .info)) { emission in
            if case let .log(log) = emission.update {
                logs.append(log)
            }
        }

        engine.queue.sync {
            var message = mpv_event_log_message()

            withUnsafeMutablePointer(to: &message) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_LOG_MESSAGE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }
        }

        try await eventually("missing log fields are copied") { !logs.isEmpty }

        #expect(logs == [MPVLogMessage(prefix: "mpv", level: .info, message: "")])
    }

    @Test
    func `unavailable pause and timestamp properties preserve the last known values`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isPaused = true
            engine.lastPosition = .seconds(3)

            for name in ["pause", "time-pos"] {
                name.withCString { name in
                    var property = mpv_event_property()
                    property.name = name
                    property.format = MPV_FORMAT_NONE

                    withUnsafeMutablePointer(to: &property) { pointer in
                        var event = mpv_event()
                        event.event_id = MPV_EVENT_PROPERTY_CHANGE
                        event.data = UnsafeMutableRawPointer(pointer)
                        engine.handleEvent(event)
                    }
                }
            }

            #expect(engine.isPaused)
            #expect(engine.lastPosition == .seconds(3))
        }
    }

    @Test
    func `start events cannot resurrect an inactive or superseded request`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            var start = mpv_event_start_file()
            start.playlist_entry_id = 12

            withUnsafeMutablePointer(to: &start) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_START_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)

                #expect(engine.lastState == .idle)
                engine.playbackRequestIsActive = true
                engine.requestedPlaylistEntryID = 13
                engine.handleEvent(event)

                #expect(engine.activePlaylistEntryID == nil)
                #expect(engine.lastState == .idle)
                engine.requestedPlaylistEntryID = 12
                engine.handleEvent(event)

                #expect(engine.activePlaylistEntryID == 12)
                #expect(engine.lastState == .loading)
                #expect(engine.isLoading && !engine.isFileLoaded)
                #expect(engine.lifecycleDiagnostics.startFileEvents == 3)
            }
        }
    }

    @Test
    func `redirect awaits a new playlist identity while stop leaves typed ownership intact`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.requestedPlaylistEntryID = 12
            engine.activePlaylistEntryID = 12
            engine.isFileLoaded = true
            engine.isSeeking = true
            engine.isPausedForCache = true

            var end = mpv_event_end_file()
            end.playlist_entry_id = 12
            end.reason = MPV_END_FILE_REASON_STOP

            withUnsafeMutablePointer(to: &end) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_END_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)

                #expect(engine.playbackRequestIsActive && engine.isFileLoaded)
                pointer.pointee.reason = MPV_END_FILE_REASON_REDIRECT
                pointer.pointee.playlist_insert_id = 13
                pointer.pointee.playlist_insert_num_entries = 1
                engine.handleEvent(event)

                #expect(engine.playbackRequestIsActive)
                #expect(engine.requestedPlaylistEntryID == nil && engine.activePlaylistEntryID == nil)
                #expect(engine.isLoading && !engine.isFileLoaded)
                #expect(!engine.isSeeking && !engine.isPausedForCache)
                #expect(engine.lastState == .loading)
            }
        }
    }

    @Test(arguments: [MPV_END_FILE_REASON_EOF.rawValue, MPV_END_FILE_REASON_QUIT.rawValue, MPV_END_FILE_REASON_ERROR.rawValue])
    func `terminal events clear request state and preserve the specific outcome`(reason: UInt32) {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.requestedPlaylistEntryID = 12
            engine.activePlaylistEntryID = 12
            engine.isFileLoaded = true
            engine.lastDuration = .seconds(30)

            var end = mpv_event_end_file()
            end.playlist_entry_id = 12
            end.reason = mpv_end_file_reason(rawValue: reason)
            end.error = MPV_ERROR_LOADING_FAILED.rawValue

            withUnsafeMutablePointer(to: &end) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_END_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }

            #expect(!engine.playbackRequestIsActive && !engine.isFileLoaded)
            #expect(engine.isIdle && !engine.hasPlaybackStarted)
            #expect(engine.requestedPlaylistEntryID == nil && engine.activePlaylistEntryID == nil)

            switch reason {
            case MPV_END_FILE_REASON_EOF.rawValue:
                #expect(engine.lastState == .ended && engine.didReachEnd)
                #expect(engine.lastPosition == .seconds(30))

            case MPV_END_FILE_REASON_QUIT.rawValue:
                #expect(engine.lastState == .stopped)

            default:
                #expect(engine.lastState == .failed(.playbackFailed(
                    code: MPV_ERROR_LOADING_FAILED.rawValue,
                    message: "loading failed"
                )))
            }
        }
    }

    @Test
    func `end for a displaced entry only retires that old active identity`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.requestedPlaylistEntryID = 13
            engine.activePlaylistEntryID = 12

            var end = mpv_event_end_file()
            end.playlist_entry_id = 12
            end.reason = MPV_END_FILE_REASON_ERROR

            withUnsafeMutablePointer(to: &end) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_END_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }

            #expect(engine.playbackRequestIsActive)
            #expect(engine.requestedPlaylistEntryID == 13)
            #expect(engine.activePlaylistEntryID == nil)
            #expect(engine.fatalPlaybackError == nil)
            #expect(engine.lastState == .idle)
        }
    }

    @Test
    func `a restart while the player is held at EOF cannot restore readiness`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.didReachEnd = true
            engine.refreshState()
            var event = mpv_event()
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.latestSnapshot.state == .ended)
            #expect(!engine.latestSnapshot.isPlaybackReady)
        }
    }

    @Test
    func `missing payloads and unknown events do not dereference unavailable native storage`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true

            for id in [MPV_EVENT_START_FILE, MPV_EVENT_PROPERTY_CHANGE, MPV_EVENT_COMMAND_REPLY, MPV_EVENT_NONE] {
                var event = mpv_event()
                event.event_id = id
                engine.handleEvent(event)

                #expect(engine.lastState == .idle)
            }

            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            var event = mpv_event()
            event.event_id = MPV_EVENT_END_FILE
            engine.handleEvent(event)

            #expect(engine.lastState == .ended)
            #expect(!engine.playbackRequestIsActive)
            #expect(engine.didReachEnd && !engine.isFileLoaded && !engine.hasPlaybackStarted)
            event.event_id = MPV_EVENT_SHUTDOWN
            engine.handleEvent(event)

            #expect(engine.handle == nil)
        }
    }

    @Test(arguments: [
        ["no-osd", "seek", "3", "absolute+exact"],
        ["sub-seek", "1"],
        ["frame-step"],
        ["set", "time-pos", "3"],
        ["set", "playback-time", "3"],
        ["cycle-values", "chapter", "1", "3"],
        ["no-osd", "cycle_values", "!reverse", "time-pos", "8"],
        ["add", "percent-pos", "5"],
    ])
    func `only accepted raw timeline commands supersede outstanding typed seeks`(arguments: [String]) {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            let active = MPVSeekCoordinator.Destination(position: .seconds(1), precision: .exact)
            let queued = MPVSeekCoordinator.Destination(position: .seconds(4), precision: .keyframes, prefersFollowingKeyframe: true)
            engine.seeks.didSubmit(active)
            engine.seeks.didSeek()
            engine.seeks.enqueue(queued)

            engine.finishRawCommand(.init(arguments), status: MPV_ERROR_COMMAND.rawValue)
            engine.finishRawCommand(.init(["set", "volume", "37"]), status: 0)
            #expect(engine.seeks.inFlight?.destination == active && engine.seeks.queued == queued)

            engine.finishRawCommand(.init(arguments), status: 0)
            #expect(engine.seeks.inFlight == nil && engine.seeks.queued == nil)
        }
    }

    @Test
    func `stale restart does not retire seek buffer`() {
        let engine = MPVSession(configuration: .init(cache: .init(seekBufferDuration: .seconds(2)))) { _ in }
        defer { engine.close() }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            engine.seeks.didSubmit(.init(position: .seconds(10), precision: .exact))
            engine.bufferingPhase = .seek
            var event = mpv_event()
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.bufferingPhase == .seek)
            event.event_id = MPV_EVENT_SEEK
            engine.handleEvent(event)
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            // With no native cache signal, the matching restart waits for a refill.
            #expect(engine.bufferingPhase == .seekRefill)
        }
    }

    @Test
    @MainActor
    func `overflow reports a recoverable error and refreshes the active snapshot`() async throws {
        var updates: [MPVEngineUpdate] = []
        let engine = MPVSession(configuration: .init(volume: 37)) { updates.append($0.update) }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isPausedForCache = true

            engine.seeks.didSubmit(.init(position: .seconds(1), precision: .exact))
            engine.seeks.enqueue(.init(position: .seconds(4), precision: .keyframes, prefersFollowingKeyframe: true))

            var event = mpv_event()
            event.event_id = MPV_EVENT_QUEUE_OVERFLOW
            engine.handleEvent(event)

            #expect(engine.seeks.inFlight == nil && engine.seeks.queued == nil)
            #expect(engine.lastState == .buffering)
            #expect(engine.lifecycleDiagnostics.bufferingStateTransitions == 1)
        }

        try await eventually("overflow recovery publishes fresh audio and buffer state") {
            updates.contains {
                if case .audio(volume: 37, isMuted: false, playbackRate: 1) = $0 {
                    true
                } else {
                    false
                }
            }
        }

        #expect(updates.contains {
            if case .error(.eventQueueOverflow, fatal: false) = $0 {
                true
            } else {
                false
            }
        })

        #expect(updates.contains {
            if case let .buffer(buffer) = $0 {
                buffer.isBuffering
            } else {
                false
            }
        })

        #expect(engine.queue.sync { engine.fatalPlaybackError == nil })
    }

    @Test(arguments: ["time-pos", "paused-for-cache", "core-idle", "seeking", "unknown-property"])
    func `property events use copied time values and preserve unavailable state`(name: String) {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.lastPosition = .seconds(9)
            engine.isPausedForCache = true

            var seconds = -2.0

            name.withCString { namePointer in
                withUnsafeMutablePointer(to: &seconds) { value in
                    var property = mpv_event_property()
                    property.name = namePointer
                    property.format = MPV_FORMAT_DOUBLE
                    property.data = UnsafeMutableRawPointer(value)

                    withUnsafeMutablePointer(to: &property) { pointer in
                        var event = mpv_event()
                        event.event_id = MPV_EVENT_PROPERTY_CHANGE
                        event.data = UnsafeMutableRawPointer(pointer)
                        engine.handleEvent(event)
                    }
                }
            }

            #expect(engine.lastPosition == (name == "time-pos" ? .zero : .seconds(9)))
            #expect(engine.isPausedForCache)
        }
    }

    @Test(arguments: ["cancelled", "native-error", "missing-result", "empty-timeline"])
    func `subtitle command replies complete and remove exactly their pending query`(outcome: String) async {
        let engine = MPVSession(configuration: .init()) { _ in }
        let cancellation = MPVOperationCancellation()

        if outcome == "cancelled" {
            cancellation.cancel()
        }

        do {
            let cues: MPVNodeValue = try await withCheckedThrowingContinuation { continuation in
                engine.queue.sync {
                    engine.subtitleQueries[7] = .init(cancellation: cancellation, continuation: continuation)

                    var event = mpv_event()
                    event.event_id = MPV_EVENT_COMMAND_REPLY
                    event.reply_userdata = 7
                    event.error = outcome == "native-error" ? MPV_ERROR_COMMAND.rawValue : 0

                    var command = mpv_event_command()
                    command.result.format = MPV_FORMAT_NODE_ARRAY

                    withUnsafeMutablePointer(to: &command) { pointer in
                        if outcome == "empty-timeline" {
                            event.data = UnsafeMutableRawPointer(pointer)
                        }

                        engine.handleEvent(event)
                        engine.handleEvent(event) // Duplicate delivery must not resume twice.
                    }
                }
            }

            #expect(outcome == "empty-timeline")
            #expect(cues == .array([]))
        } catch is CancellationError {
            #expect(outcome == "cancelled")
        } catch let error as MPVPlayerError {
            #expect(error == engine.subtitleQueryError(outcome == "native-error" ? MPV_ERROR_COMMAND.rawValue : MPV_ERROR_GENERIC.rawValue))
        } catch {
            Issue.record("Unexpected subtitle reply error: \(error)")
        }

        #expect(engine.queue.sync { engine.subtitleQueries.isEmpty })
    }

    #if canImport(Darwin)
    @Test
    func `PCM output waiting follows the renderer across pause, seek, cache and EOF`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }

        try engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            engine.isIdle = false

            func sendFlag(_ name: String, _ flag: Bool) throws {
                let index = try #require(MPVSession.observedProperties.firstIndex(of: name))
                var value: Int32 = flag ? 1 : 0
                withUnsafeMutablePointer(to: &value) { pointer in
                    var property = mpv_event_property()
                    property.format = MPV_FORMAT_FLAG
                    property.data = UnsafeMutableRawPointer(pointer)
                    withUnsafeMutablePointer(to: &property) { property in
                        var event = mpv_event()
                        event.event_id = MPV_EVENT_PROPERTY_CHANGE
                        event.reply_userdata = UInt64(index + 1)
                        event.data = UnsafeMutableRawPointer(property)
                        engine.handleEvent(event)
                    }
                }
            }

            engine.refreshState()
            try sendFlag("audio-output-waiting", true)
            #expect(engine.lastState == .buffering && engine.latestSnapshot.buffer.isBuffering)
            #expect(engine.latestSnapshot.buffer.waitReasons == .audioOutput)
            #expect(engine.latestSnapshot.diagnostics.stalls.audioOutput.count == 1)
            #expect(!engine.isPausedForCache)
            let snapshots = engine.lifecycleDiagnostics.engineActivity.bufferSnapshots
            try sendFlag("audio-output-waiting", true)
            #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == snapshots)
            engine.isPaused = true
            engine.refreshState()
            #expect(engine.lastState == .paused && !engine.latestSnapshot.buffer.isBuffering)
            engine.isPaused = false
            var event = mpv_event()
            event.event_id = MPV_EVENT_SEEK
            engine.handleEvent(event)
            #expect(engine.lastState == .seeking && !engine.latestSnapshot.buffer.isBuffering)
            event.event_id = MPV_EVENT_PLAYBACK_RESTART
            engine.handleEvent(event)
            #expect(engine.lastState == .playing && !engine.latestSnapshot.buffer.isBuffering)

            try sendFlag("audio-output-waiting", true)
            try sendFlag("paused-for-cache", true)
            #expect(engine.latestSnapshot.buffer.waitReasons == [.cache, .audioOutput])
            try sendFlag("audio-output-waiting", false)
            #expect(engine.latestSnapshot.buffer.waitReasons == .cache)
            try sendFlag("audio-output-waiting", true)
            #expect(engine.latestSnapshot.buffer.waitReasons == [.cache, .audioOutput])
            try sendFlag("audio-output-waiting", false)
            #expect(engine.lastState == .buffering && engine.latestSnapshot.buffer.isBuffering)
            try sendFlag("paused-for-cache", false)
            #expect(engine.latestSnapshot.buffer.waitReasons.isEmpty)
            let stalls = engine.latestSnapshot.diagnostics.stalls
            #expect(stalls.total.count == 2)
            #expect(stalls.cache.count == 1)
            #expect(stalls.audioOutput.count == 3)
            #expect(engine.lastState == .playing && !engine.latestSnapshot.buffer.isBuffering)

            try sendFlag("audio-output-waiting", true)
            event.event_id = MPV_EVENT_QUEUE_OVERFLOW
            engine.handleEvent(event)
            #expect(engine.lastState == .playing && !engine.latestSnapshot.buffer.isBuffering)
            try sendFlag("audio-output-waiting", true)
            var end = mpv_event_end_file()
            end.reason = MPV_END_FILE_REASON_EOF
            withUnsafeMutablePointer(to: &end) { pointer in
                event.event_id = MPV_EVENT_END_FILE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }
            try sendFlag("audio-output-waiting", true)
            #expect(engine.lastState == .ended && !engine.latestSnapshot.buffer.isBuffering)
        }
    }
    #endif

    @Test
    func `state precedence retains failures and terminal outcomes ahead of transient flags`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.isIdle = false
            engine.isFileLoaded = false
            engine.refreshState()

            #expect(engine.lastState == .idle)
            engine.isFileLoaded = true
            engine.refreshState()

            #expect(engine.lastState == .ready)
            engine.isPausedForCache = true
            engine.refreshState()

            #expect(engine.lastState == .buffering)
            engine.isSeeking = true
            engine.refreshState()

            #expect(engine.lastState == .seeking)
            engine.isLoading = true
            engine.refreshState()

            #expect(engine.lastState == .loading)
            engine.didReachEnd = true
            engine.refreshState()

            #expect(engine.lastState == .ended)
            engine.fatalPlaybackError = .clientCreationFailed
            engine.refreshState()

            #expect(engine.lastState == .failed(.clientCreationFailed))
        }
    }

    private func endDuringSeek(
        to destination: MPVSeekCoordinator.Destination,
        knownDuration: Bool,
        sawSeek: Bool = false
    ) async -> MPVSeekResult? {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }

        let result: MPVSeekResult? = try? await withCheckedThrowingContinuation { continuation in
            engine.queue.async {
                engine.playbackRequestIsActive = true
                engine.isFileLoaded = true
                engine.lastDuration = knownDuration ? .seconds(30) : .zero
                engine.seeks.replace(with: .init(
                    deadline: ContinuousClock.now + .seconds(8),
                    generation: engine.currentGeneration,
                    destination: destination,
                    cancellation: .init(),
                    continuation: continuation
                ))
                engine.seeks.didSubmit(destination)
                if sawSeek {
                    engine.seeks.didSeek()
                }

                var end = mpv_event_end_file()
                end.reason = MPV_END_FILE_REASON_EOF

                withUnsafeMutablePointer(to: &end) { pointer in
                    var event = mpv_event()
                    event.event_id = MPV_EVENT_END_FILE
                    event.data = UnsafeMutableRawPointer(pointer)
                    engine.handleEvent(event)
                }
            }
        }

        #expect(engine.snapshot.state == .ended && engine.snapshot.position == (knownDuration ? .seconds(30) : .zero))
        #expect(engine.queue.sync { engine.seeks.waiter == nil })
        return result
    }
}
