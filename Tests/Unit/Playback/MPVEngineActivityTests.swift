import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit), .serialized)
struct MPVEngineActivityTests {

    @Test
    func `detailed diagnostics timer follows explicit opt in and releases on disable`() async throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())

        defer {
            engine.queue.sync {
                engine.diagnosticsTimer?.cancel()
                engine.diagnosticsTimer = nil
                engine.handle = nil
            }

            mpv_destroy(handle)
        }

        engine.queue.sync {
            engine.handle = handle
            engine.startDiagnosticsTimer()
            #expect(engine.diagnosticsTimer == nil)
        }

        engine.setDiagnosticsEnabled(true)
        _ = await engine.lifecycleSnapshot()

        engine.queue.sync {
            // Opt-in takes one snapshot, but idle and paused players never poll.
            #expect(engine.diagnosticsTimer == nil)
            #expect(engine.lifecycleDiagnostics.engineActivity.diagnosticsSnapshots == 1)
            engine.isFileLoaded = true
            engine.isIdle = false
            engine.isPaused = false
            engine.startDiagnosticsTimer()
            #expect(engine.diagnosticsTimer != nil)
            engine.isPaused = true
            engine.startDiagnosticsTimer()
            #expect(engine.diagnosticsTimer == nil)
        }

        engine.setDiagnosticsEnabled(false)
        _ = await engine.lifecycleSnapshot()

        engine.queue.sync {
            #expect(engine.diagnosticsTimer == nil)

            let before = engine.lifecycleDiagnostics.engineActivity

            engine.refreshPlaybackDiagnostics()
            #expect(engine.lifecycleDiagnostics.engineActivity == before)
        }
    }

    @Test
    func `decoder snapshots query codec once and reuse it for capability evidence`() throws {
        var platform = MPVPlatformServices()
        platform.codecSupportsHardware = { $0 == nil }
        let engine = MPVSession(settings: .init(), platform: platform) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
            let result = engine.decoderDiagnostics(hardwareDecoder: "videotoolbox")
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - before == 3)
            #expect(result.codec == nil && result.videoToolboxSupportsCodec == true)
        }
    }

    @Test
    func `audio diagnostics skip output properties when there is no active device`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }

            let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
            engine.refreshAudioDiagnostics()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - before == 3)
            #expect(engine.playbackDiagnostics.audio == .init())
        }
    }

    @Test
    func `headless diagnostics skip video details until an output is present`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }

            let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
            #expect(engine.decoderDiagnostics(hardwareDecoder: nil) == .init())
            let headless = engine.lifecycleDiagnostics.engineActivity.propertyReads
            #expect(headless - before == 1)

            engine.latestSnapshot.nativeVideoOutput = "gpu"
            _ = engine.decoderDiagnostics(hardwareDecoder: nil)
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - headless == 3)
        }
    }

    @Test
    func `total cache bytes distinguish unavailable data and normalize native values`() {
        #expect(MPVBufferStatus.empty.totalBytes == nil)
        #expect(MPVBufferStatus(bytesAhead: 10, totalBytes: 100).totalBytes == 100)
        #expect(MPVBufferStatus(totalBytes: -1).totalBytes == 0)
        #expect(MPVBufferStatus(totalBytes: 0).totalBytes == 0)
    }

    @Test
    func `activity distinguishes wakeups empty drains and handled property work`() async throws {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            for _ in 0 ..< 3 {
                engine.scheduleEventDrain()
            }
        }

        try await eventually("pending wakeups are drained") {
            await engine.lifecycleSnapshot().engineActivity.nativeWakeups == 3
        }

        let idle = await engine.lifecycleSnapshot().engineActivity

        #expect(idle.nativeWakeups == 3)
        #expect(idle.eventDrainPasses == 1)
        #expect(idle.nativeEvents == 0)
        #expect(idle.publishedUpdates == 0)

        engine.queue.sync {
            var event = mpv_event()
            event.event_id = MPV_EVENT_NONE
            engine.handleEvent(event)
            engine.playbackRequestIsActive = true

            for name in ["time-pos", "time-pos", "demuxer-cache-state", "duration"] {
                name.withCString { namePointer in
                    var property = mpv_event_property()
                    property.name = namePointer
                    property.format = MPV_FORMAT_NONE

                    withUnsafeMutablePointer(to: &property) { pointer in
                        event.event_id = MPV_EVENT_PROPERTY_CHANGE
                        event.data = UnsafeMutableRawPointer(pointer)
                        engine.handleEvent(event)
                    }
                }
            }

            let activity = engine.lifecycleDiagnostics.engineActivity

            #expect(activity.nativeEvents == 4)
            #expect(activity.propertyChangeEvents == ["time-pos": 2, "demuxer-cache-state": 1, "duration": 1])
            #expect(activity.mediaSnapshots == 0)
            #expect(activity.bufferSnapshots == 1)
            #expect(activity.publishedUpdates == 4)

            // A missing handle performs no native reads, despite constructing
            // fallback snapshots. It also cannot build playback diagnostics.
            engine.refreshPlaybackDiagnostics()

            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 0)
            #expect(engine.lifecycleDiagnostics.engineActivity.diagnosticsSnapshots == 0)
            engine.destroyHandle(preservePlayback: false)

            var stoppedActivity = activity
            stoppedActivity.publishedUpdates += 2

            #expect(engine.lifecycleDiagnostics.engineActivity == stoppedActivity)
        }
    }

    @Test
    func `concurrent wakeup bursts are lossless and rearm after a completed drain`() async throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let producers = 8
        let wakeupsPerProducer = 1000
        let burstCount = Int64(producers * wakeupsPerProducer)

        // Hold the engine queue while several native callback threads signal
        // it. The complete pending burst needs exactly one drain.
        engine.queue.sync {
            DispatchQueue.concurrentPerform(iterations: producers) { _ in
                for _ in 0 ..< wakeupsPerProducer {
                    engine.scheduleEventDrain()
                }
            }
        }

        try await eventually("one drain consumes the concurrent pending burst") {
            await engine.lifecycleSnapshot().engineActivity.nativeWakeups == burstCount
        }

        #expect(await engine.lifecycleSnapshot().engineActivity.eventDrainPasses == 1)

        // Allow drains to overlap further callbacks, exercising dispatch's
        // rearming at the handler boundary instead of only pending coalescing.
        DispatchQueue.concurrentPerform(iterations: producers) { _ in
            for _ in 0 ..< wakeupsPerProducer {
                engine.scheduleEventDrain()
            }
        }

        try await eventually("callbacks arriving during drains are not lost") {
            await engine.lifecycleSnapshot().engineActivity.nativeWakeups == 2 * burstCount
        }

        let beforeLateWakeup = await engine.lifecycleSnapshot().engineActivity

        engine.shutdownSynchronously()
        engine.scheduleEventDrain()

        let final = await engine.lifecycleSnapshot().engineActivity

        #expect(final.nativeWakeups == beforeLateWakeup.nativeWakeups)
        #expect(final.eventDrainPasses == beforeLateWakeup.eventDrainPasses)
        #expect(final.nativeEvents == 0)
    }

    @Test
    @MainActor
    func `pending event delivery does not retain the engine and cancels on release`() async throws {
        weak var releasedEngine: MPVSession?

        let source = autoreleasepool {
            let engine = MPVSession(configuration: .init()) { _ in }
            releasedEngine = engine

            engine.queue.sync {
                for _ in 0 ..< 1000 {
                    engine.scheduleEventDrain()
                }
            }

            return engine.eventDrainSource
        }

        try await eventually("the engine releases its active dispatch source") {
            releasedEngine == nil && source.isCancelled
        }

        source.add(data: 1)

        #expect(source.isCancelled)
    }

    @Test(arguments: [MPVPlayerConfiguration.LogLevel.none, .fatal, .error, .warning, .info, .status, .verbose, .debug, .trace])
    func `render diagnostics only construct messages when their level is enabled`(_ level: MPVPlayerConfiguration.LogLevel) {
        let engine = MPVSession(configuration: .init(logLevel: level)) { _ in }
        var evaluations = 0

        func message() -> String {
            evaluations += 1
            return "render surface diagnostic"
        }

        let enabled = [.verbose, .debug, .trace].contains(level)

        engine.queue.sync {
            engine.publishRenderSurfaceDiagnostic(message())

            #expect(evaluations == (enabled ? 1 : 0))
            #expect(engine.lifecycleDiagnostics.engineActivity.publishedUpdates == (enabled ? 1 : 0))
        }
    }

    @Test
    func `seekability events carry the flag without resampling the clock`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            engine.playbackRequestIsActive = true
            engine.lastPosition = .seconds(12)
            engine.lastDuration = .seconds(30)
            for value in [true, false] {
                var flag: Int32 = value ? 1 : 0
                withUnsafeMutablePointer(to: &flag) { pointer in
                    sendProperty("seekable", format: MPV_FORMAT_FLAG, data: UnsafeMutableRawPointer(pointer), to: engine)
                }
                #expect(engine.latestSnapshot.isSeekable == value)
                #expect(engine.latestSnapshot.position == .seconds(12))
                #expect(engine.latestSnapshot.duration == .seconds(30))
            }
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 0)
        }
    }

    @Test
    func `one audio snapshot reconciles all controls before the next state transition`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            engine.playbackRequestIsActive = true
            engine.desiredProperties["volume"] = "37"
            engine.desiredProperties["mute"] = "yes"
            engine.desiredProperties["speed"] = "1.25"
            engine.coalescingPropertySnapshots {
                for name in ["mute", "volume", "speed", "volume"] {
                    sendProperty(name, to: engine)
                }
                #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 0)
                var event = mpv_event()
                event.event_id = MPV_EVENT_SEEK
                engine.handleEvent(event)
                #expect(engine.latestSnapshot.volume == 37 && engine.latestSnapshot.isMuted)
                #expect(engine.latestSnapshot.playbackRate == 1.25)
            }
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 3)
        }
    }

    @Test
    func `startup defers media invalidations until track selection but keeps held discovery live`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isLoading = true
            var event = mpv_event()

            engine.coalescingPropertySnapshots {
                sendProperty("track-list", to: engine)
                event.event_id = MPV_EVENT_AUDIO_RECONFIG
                engine.handleEvent(event)
                sendProperty("video-params", to: engine)
                event.event_id = MPV_EVENT_VIDEO_RECONFIG
                engine.handleEvent(event)
                sendProperty("demuxer-cache-state", to: engine)
            }
            #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 0)
            #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == 1)

            engine.pendingPreloadHookID = 7
            engine.coalescingPropertySnapshots {
                sendProperty("track-list", to: engine)
            }
            #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 1)

            engine.pendingPreloadHookID = nil
            engine.coalescingPropertySnapshots {
                sendProperty("metadata", to: engine)
                event.event_id = MPV_EVENT_FILE_LOADED
                engine.handleEvent(event)
            }
            #expect(engine.isFileLoaded)
            #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 2)
            event.event_id = MPV_EVENT_VIDEO_RECONFIG
            engine.handleEvent(event)
            #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 3)
        }
    }

    @Test
    func `temporary loss of native tracks retains the active audio selection`() {
        let engine = MPVSession(configuration: .init()) { _ in }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            let playing = MPVMediaInformation(
                title: "Current song",
                tracks: [.init(id: 1, type: .audio, isSelected: true)]
            )
            engine.latestSnapshot.mediaInformation = playing
            sendProperty("track-list", to: engine)
            #expect(engine.latestSnapshot.mediaInformation == playing)
        }
    }

    @Test
    func `reconfiguration shares a track refresh and keeps container metadata until invalidated`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            let original = MPVMediaInformation(
                title: "Part one",
                container: "mkv",
                fileSize: 123,
                metadata: ["artist": "Quartet"],
                chapters: [.init(id: 0, startTime: .zero)],
                tracks: [.init(id: 1, type: .audio)]
            )
            engine.latestSnapshot.mediaInformation = original
            var event = mpv_event()
            engine.coalescingPropertySnapshots {
                event.event_id = MPV_EVENT_VIDEO_RECONFIG
                engine.handleEvent(event)
                sendProperty("track-list", to: engine)
                engine.handleEvent(event)
                #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 0)
                event.event_id = MPV_EVENT_AUDIO_RECONFIG
                engine.handleEvent(event)
                #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 1)
            }

            let media = engine.latestSnapshot.mediaInformation
            #expect(media.title == original.title && media.container == original.container)
            #expect(media.fileSize == original.fileSize)
            #expect(media.metadata == original.metadata && media.chapters == original.chapters)
            #expect(media.tracks.isEmpty)

            let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
            engine.coalescingPropertySnapshots {
                sendProperty("video-params", to: engine)
            }
            let narrow = engine.lifecycleDiagnostics.engineActivity.propertyReads - before
            engine.coalescingPropertySnapshots {
                sendProperty("track-list", to: engine)
                sendProperty("metadata", to: engine)
                sendProperty("video-out-params", to: engine)
            }
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - before == 2 * narrow + 5)
            #expect(engine.latestSnapshot.mediaInformation.metadata.isEmpty)
            #expect(engine.latestSnapshot.mediaInformation.title == nil)

            engine.latestSnapshot.mediaInformation = original
            engine.coalescingPropertySnapshots {
                event.event_id = MPV_EVENT_VIDEO_RECONFIG
                engine.handleEvent(event)
                event.event_id = MPV_EVENT_SEEK
                engine.handleEvent(event)
                #expect(engine.latestSnapshot.mediaInformation.tracks.isEmpty)
                #expect(engine.latestSnapshot.mediaInformation.title == original.title)
            }
        }
    }

    @Test
    @MainActor
    func `transport intent emits one pause update before each state change`() async throws {
        var updates: [String] = []
        let engine = MPVSession(configuration: .init()) { emission in
            switch emission.update {
            case let .paused(value): updates.append(value ? "pause" : "resume")
            case .state(.paused): updates.append("paused")
            case .state(.playing): updates.append("playing")
            case .state(.stopped): updates.append("stopped")
            default: break
            }
        }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }
        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            engine.native.setProperty = { _, _, _ in 0 }
            engine.isFileLoaded = true
            engine.isIdle = false
            engine.hasPlaybackStarted = true
            engine.setPlayingImmediately(false)
            engine.setPlayingImmediately(true)
        }
        engine.stop(generation: 1)
        await engine.synchronizeUpdates()
        #expect(updates == ["pause", "paused", "resume", "playing", "pause", "stopped"])
    }

    @Test
    func `cache and media property bursts rebuild each complete snapshot once`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true

            engine.coalescingPropertySnapshots {
                for _ in 0 ..< 20 {
                    for name in [
                        "demuxer-cache-state",
                        "track-list",
                        "file-format",
                        "file-size",
                        "chapter-list",
                        "metadata",
                        "media-title",
                        "video-params",
                        "video-dec-params",
                        "video-target-params",
                        "video-out-params"
                    ] {
                        sendProperty(name, to: engine)
                    }
                }

                #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == 0)
                #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 0)
            }

            let activity = engine.lifecycleDiagnostics.engineActivity

            #expect(activity.nativeEvents == 220)
            #expect(activity.bufferSnapshots == 1)
            #expect(activity.mediaSnapshots == 1)
            #expect(activity.publishedUpdates == 3)
            #expect(!engine.pendingBufferSnapshot && !engine.pendingMediaSnapshot)

            // A new drain must publish later changes, not suppress them as an
            // already-consumed batch.
            engine.coalescingPropertySnapshots {
                sendProperty("demuxer-cache-state", to: engine)
                sendProperty("metadata", to: engine)
            }

            #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == 2)
            #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 2)
        }
    }

    @Test
    func `seeking skips reads for subtitle snapshots that cannot be displayed`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }
        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }
            engine.isTextSubtitleInterceptionEnabled = true
            engine.isSeeking = true
            engine.refreshTextSubtitleSnapshot()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 0)
            engine.isSeeking = false
            engine.refreshTextSubtitleSnapshot()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 1)
        }
    }

    @Test
    @MainActor
    func `semantic subtitle clears carry the refreshed track list`() async {
        var trackCountsAtClear: [Int] = []
        let engine = MPVSession(configuration: .init()) { emission in
            if case let .textSubtitles(snapshot) = emission.update, snapshot.isEmpty {
                trackCountsAtClear.append(emission.snapshot.mediaInformation.tracks.count)
            }
        }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isTextSubtitleInterceptionEnabled = true
            engine.lastTextSubtitleSnapshot = TextSubtitleSnapshot(regions: [.init(text: "previous cue")])
            engine.latestSnapshot.mediaInformation = .init(tracks: [.init(id: 1, type: .subtitle, isSelected: true)])

            engine.coalescingPropertySnapshots {
                sendProperty("track-list", to: engine)
                #expect(engine.lastTextSubtitleSnapshot.isEmpty)
            }
        }

        await engine.synchronizeUpdates()
        #expect(trackCountsAtClear == [0])
    }

    @Test
    func `Android native presentation checks see refreshed tracks during a burst`() {
        let engine = MPVSession(settings: .init(videoOutput: .nativeSurface), platform: .init()) { _ in }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isFileLoaded = true
            engine.hasPlaybackStarted = true
            engine.renderTarget = .init(
                layerAddress: 1,
                layerOwner: NSObject(),
                drawableWidth: 100,
                drawableHeight: 100,
                usesExtendedDynamicRange: false,
                displaySupportsExtendedDynamicRange: false,
                outputHeadroom: 1
            )
            // Checking this stale unselected video before refreshing would report a decoder failure.
            engine.latestSnapshot.mediaInformation = .init(tracks: [.init(id: 1, type: .video)])
            engine.coalescingPropertySnapshots {
                sendProperty("track-list", to: engine)
                #expect(engine.latestSnapshot.mediaInformation.tracks.isEmpty)
                #expect(engine.fatalPlaybackError == nil)
            }
        }
    }

    @Test
    func `pending snapshots flush before seek and native cache pause transitions`() {
        let engine = MPVSession(configuration: .init()) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.hasPlaybackStarted = true
            engine.isFileLoaded = true
            engine.isIdle = false

            engine.coalescingPropertySnapshots {
                sendProperty("demuxer-cache-state", to: engine)
                sendProperty("metadata", to: engine)

                var seek = mpv_event()
                seek.event_id = MPV_EVENT_SEEK
                engine.handleEvent(seek)

                #expect(engine.lastState == .seeking)
                #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == 1)
                #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 1)
                engine.isSeeking = false

                sendProperty("metadata", to: engine)
                sendCachePaused(true, to: engine)

                #expect(engine.isPausedForCache)
                #expect(engine.lastState == .buffering)
                #expect(engine.lifecycleDiagnostics.engineActivity.mediaSnapshots == 2)

                let pausedSnapshots = engine.lifecycleDiagnostics.engineActivity.bufferSnapshots

                sendCachePaused(true, to: engine)

                #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == pausedSnapshots)
                sendCachePaused(false, to: engine)

                #expect(!engine.isPausedForCache)
                #expect(engine.lastState == .playing)
                #expect(engine.lifecycleDiagnostics.engineActivity.bufferSnapshots == pausedSnapshots + 1)
            }

            #expect(engine.lifecycleDiagnostics.bufferingStateTransitions == 1)
            #expect(!engine.pendingBufferSnapshot && !engine.pendingMediaSnapshot)
        }
    }

    @Test
    func `native property attempts and diagnostic publication have an exact snapshot boundary`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }

        // An uninitialized client safely rejects every property read. Failed
        // reads still cross the client API and must count toward bridge work.
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }

            #expect(engine.getFlag("pause") == nil)
            #expect(engine.getInt64("file-size") == nil)
            #expect(engine.getDouble("time-pos") == nil)
            #expect(engine.getString("hwdec-current") == nil)
            #expect(engine.getNode("video-params") == nil)
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 5)

            engine.refreshPlaybackDiagnostics()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads == 5)
            #expect(engine.lifecycleDiagnostics.engineActivity.diagnosticsSnapshots == 0)
            engine.isDiagnosticsEnabled = true
            engine.refreshPlaybackDiagnostics()

            let snapshot = engine.playbackDiagnostics.engineActivity

            #expect(snapshot.diagnosticsSnapshots == 1)
            #expect(snapshot.propertyReads > 5)
            #expect(snapshot.publishedUpdates == 0)
            #expect(engine.lifecycleDiagnostics.engineActivity.publishedUpdates == 1)

            engine.refreshPlaybackDiagnostics()

            let next = engine.playbackDiagnostics.engineActivity

            #expect(next.diagnosticsSnapshots == 2)
            #expect(next.propertyReads - snapshot.propertyReads == snapshot.propertyReads - 5)
            #expect(next.publishedUpdates == 1)
        }
    }

    private func sendCachePaused(_ value: Bool, to engine: MPVSession) {
        var flag: Int32 = value ? 1 : 0

        withUnsafeMutablePointer(to: &flag) { pointer in
            sendProperty("paused-for-cache", format: MPV_FORMAT_FLAG, data: UnsafeMutableRawPointer(pointer), to: engine)
        }
    }

    private func sendProperty(
        _ name: String,
        format: mpv_format = MPV_FORMAT_NONE,
        data: UnsafeMutableRawPointer? = nil,
        to engine: MPVSession
    ) {
        name.withCString { name in
            var property = mpv_event_property()
            property.name = name
            property.format = format
            property.data = data

            withUnsafeMutablePointer(to: &property) { pointer in
                var event = mpv_event()
                event.event_id = MPV_EVENT_PROPERTY_CHANGE
                event.data = UnsafeMutableRawPointer(pointer)
                engine.handleEvent(event)
            }
        }
    }
}
