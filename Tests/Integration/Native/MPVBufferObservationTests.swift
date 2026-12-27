import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVBufferObservationTests {

    @Test
    func `cache snapshots match native progress duration and resume state`() async throws {
        var buffers: [MPVBufferStatus] = []

        let engine = MPVSession(configuration: .init()) { emission in
            if case let .buffer(status) = emission.update {
                buffers.append(status)
            }
        }

        let handle = try #require(mpv_create())
        var initialized = false

        defer {
            engine.queue.sync { engine.handle = nil }

            if initialized {
                mpv_terminate_destroy(handle)
            } else {
                mpv_destroy(handle)
            }
        }

        for (name, value) in [
            ("vo", "null"),
            ("ao", "null"),
            ("idle", "yes"),
            ("pause", "yes"),
            ("keep-open", "yes"),
            ("hwdec", "no"),
            ("cache", "yes"),
            ("cache-secs", "1"),
            ("cache-pause-wait", "0.1"),
        ] {
            try #require(mpv_set_option_string(handle, name, value) >= 0)
        }

        try #require(mpv_initialize(handle) >= 0)
        initialized = true

        try engine.queue.sync {
            engine.handle = handle
            engine.playbackRequestIsActive = true
            try engine.observeProperties()
            // Observe the aliases only as a reference. The engine must report
            // their values from cache invalidations without receiving these events.
            let progressID: UInt64 = 1000
            let durationID: UInt64 = 1001
            try #require(mpv_observe_property(handle, progressID, "cache-buffering-state", MPV_FORMAT_INT64) >= 0)
            try #require(mpv_observe_property(handle, durationID, "demuxer-cache-duration", MPV_FORMAT_DOUBLE) >= 0)
            try #require(engine.runCommand(["loadfile", TestPaths.baselineMedia.path, "replace"]) >= 0)

            var sawCacheInvalidation = false
            var nativeDuration: Double?
            var sawFullProgress = false
            var sawResumedCache = false
            let deadline = Date().addingTimeInterval(5)

            engine.coalescingPropertySnapshots {
                while !engine.isFileLoaded || !sawCacheInvalidation || !sawFullProgress || !sawResumedCache || nativeDuration == nil,
                      Date() < deadline
                {
                    guard let event = mpv_wait_event(handle, 0.02)?.pointee else {
                        continue
                    }

                    if event.event_id == MPV_EVENT_PROPERTY_CHANGE, let data = event.data {
                        let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee

                        if event.reply_userdata == progressID {
                            sawFullProgress = MPVNodeValue(copying: property)?.integerValue == 100
                            continue
                        }
                        if event.reply_userdata == durationID {
                            nativeDuration = MPVNodeValue(copying: property)?.doubleValue
                            continue
                        }
                        let name = property.name.map { String(cString: $0) }
                        if name == "demuxer-cache-state" {
                            sawCacheInvalidation = true
                        }
                        if name == "paused-for-cache", property.format == MPV_FORMAT_FLAG,
                           MPVNodeValue(copying: property)?.boolValue == false
                        {
                            sawResumedCache = true
                            // Model a preceding cache wait so the native flag must clear it.
                            engine.isPausedForCache = true
                        }
                    }

                    engine.handleEvent(event)
                }
            }

            #expect(sawCacheInvalidation && nativeDuration != nil)
            #expect(sawFullProgress && sawResumedCache)
            #expect(!engine.isPausedForCache)
            // The paused demuxer can continue filling between observations.
            let duration = try #require(nativeDuration.flatMap(Duration.init(mpvSeconds:)))
            #expect(engine.latestSnapshot.buffer.bufferedDurationAhead >= duration)
            #expect(engine.latestSnapshot.buffer.progress == 1)

            // Compare steady playback with a simulated cache wait, which
            // still needs the native percentage in addition to the map.
            try #require(engine.isFileLoaded)
            let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
            engine.refreshBuffer()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - before == 1)
            #expect(engine.latestSnapshot.buffer.progress == 1)
            engine.isPausedForCache = true
            engine.refreshBuffer()
            #expect(engine.lifecycleDiagnostics.engineActivity.propertyReads - before == 3)
            #expect(engine.latestSnapshot.buffer.waitReasons.contains(.cache))
        }

        try await eventually("native cache snapshot reaches the main actor") {
            buffers.contains { !$0.isBuffering && $0.progress == 1 && $0.bufferedDurationAhead >= .zero }
        }
    }
}
