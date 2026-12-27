#if os(macOS)
import Darwin
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import SwiftUI
import Testing

@MainActor
enum MPVOptionalWorkPerformanceWorkloads {

    private struct Timing {

        let cpu = clock()
        let wall = DispatchTime.now().uptimeNanoseconds
    }

    private struct Measurement {

        let id: String
        let iterations: Int
        var wall: [Double] = []
        var cpu: [Double] = []

        var json: [String: Any] {
            [
                "id": id,
                "parameters": ["iterations": iterations, "inputVersion": 1],
                "metrics": [
                    "wallNanosecondsPerOperation": ["unit": "nanoseconds/operation", "direction": "lower", "samples": wall],
                    "cpuNanosecondsPerOperation": ["unit": "cpu-nanoseconds/operation", "direction": "lower", "samples": cpu],
                ],
                "observations": [],
            ]
        }

        mutating func append(_ start: Timing, iterations: Int) {
            wall.append(Double(DispatchTime.now().uptimeNanoseconds - start.wall) / Double(iterations))
            cpu.append(Double(clock() - start.cpu) * 1e9 / Double(CLOCKS_PER_SEC) / Double(iterations))
        }
    }

    private final class RGBFrames: MPVVideoFrameReader {

        let width: Int
        let height = 1080
        let frameRateNumerator = 60
        let frameCount: Int64 = 64

        init(width: Int = 1920) {
            self.width = width
        }

        @inline(never)
        func readFrame(at frame: Int64, into buffer: UnsafeMutableBufferPointer<UInt8>) {
            buffer.update(repeating: UInt8(frame))
        }
    }

    static func measure(repetitions: Int) async throws -> [[String: Any]] {
        try await [
            overlayUpdates(repetitions: repetitions),
            ignoredLogs(repetitions: repetitions),
            decoderSnapshots(repetitions: repetitions),
            nativeNodeCopies(repetitions: repetitions),
            renderPassDiagnostics(repetitions: repetitions),
            subtitlePointQueries(repetitions: repetitions),
            externalTrackRefreshes(repetitions: repetitions),
            bufferRefreshes(repetitions: repetitions),
            hlsDecisions(repetitions: repetitions),
            videoSignals(repetitions: repetitions),
            subtitleTimelines(repetitions: repetitions),
            subtitleTimelines(repetitions: repetitions, overlappingWebVTT: true),
            trackQueries(repetitions: repetitions),
            playbackTicks(repetitions: repetitions, subscribed: false),
            playbackTicks(repetitions: repetitions, subscribed: true),
            generatedFrames(repetitions: repetitions),
            fragmentedFrames(repetitions: repetitions)
        ]
    }

    // Freeze the demuxer at EOF so a refresh can share the previous range storage.
    private static func bufferRefreshes(repetitions: Int) async throws -> [String: Any] {
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "demuxer": "rawaudio", "demuxer-rawaudio-rate": "48000"],
            cache: .init(mode: .enabled)
        )) { _ in }
        defer { engine.shutdownSynchronously() }
        let pcm = MPVMediaSource(data: Data(count: 48000 * 4 * 4))
        engine.load(pcm, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("paused packet cache is complete") {
            engine.queue.sync {
                engine.hasPlaybackStarted && engine.getNode("demuxer-cache-state")?.mapValue?["eof"]?.boolValue == true
            }
        }

        return try engine.queue.sync {
            let iterations = 500
            var measurement = Measurement(id: "buffer_refresh", iterations: iterations)
            var replacements: [Double] = []
            engine.refreshBuffer()
            let ranges = engine.latestSnapshot.buffer.seekableRanges
            try #require(!ranges.isEmpty)
            for _ in 0 ..< repetitions {
                var changed = 0
                let start = Timing()
                ranges.withUnsafeBufferPointer { reference in
                    for _ in 0 ..< iterations {
                        engine.refreshBuffer()
                        engine.latestSnapshot.buffer.seekableRanges.withUnsafeBufferPointer {
                            if $0.baseAddress != reference.baseAddress {
                                changed += 1
                            }
                        }
                    }
                }
                measurement.append(start, iterations: iterations)
                try #require(engine.latestSnapshot.buffer.seekableRanges == ranges)
                replacements.append(Double(changed))
            }
            var result = measurement.json
            var metrics = result["metrics"] as! [String: Any]
            metrics["distinctRangeStorageReads"] = ["unit": "count", "direction": "lower", "samples": replacements]
            result["metrics"] = metrics
            return result
        }
    }

    private static func hlsDecisions(repetitions: Int) throws -> [String: Any] {
        let tracks = (1 ... 12).flatMap { id in
            [MPVTrackType.video, .audio].map {
                MPVMediaTrack(id: id, type: $0, isSelected: id == 6, hlsBitrate: Int64(id * 100_000))
            }
        }
        let iterations = 10000
        var measurement = Measurement(id: "hls_variant_selection", iterations: iterations)
        let now = ContinuousClock.now
        for _ in 0 ..< repetitions {
            var policy = MPVHLSAdaptation()
            var total = 0
            let start = Timing()
            for index in 0 ..< iterations {
                let choice = policy.select(
                    tracks: tracks,
                    state: .buffering,
                    newCacheStall: true,
                    buffer: .empty,
                    playbackRate: 1,
                    automaticAudio: true,
                    at: now + .seconds(index * 10)
                )
                total += (choice?.video ?? 0) + (choice?.audio ?? 0)
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * 10)
        }
        return measurement.json
    }

    private static func videoSignals(repetitions: Int) throws -> [String: Any] {
        let node = MPVNodeValue.map([
            "pixelformat": .string("yuv420p10le"),
            "primaries": .string("bt.2020"),
            "gamma": .string("pq"),
            "prim-red-x": .double(0.68),
            "scene-max-r": .double(500)
        ])
        let iterations = 5000
        var measurement = Measurement(id: "video_signal", iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for _ in 0 ..< iterations {
                let signal = MPVVideoSignalParser.parse(node)
                total += (signal.bitDepth ?? 0) + signal.masteringDisplayPrimaries.count + signal.hdr10PlusMetadata.count
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * 12)
        }
        return measurement.json
    }

    private static func subtitleTimelines(repetitions: Int, overlappingWebVTT: Bool = false) throws -> [String: Any] {
        let duration = overlappingWebVTT ? 8 : 1
        let node = MPVNodeValue.array((0 ..< 1024).map { index in
            var fields: [String: MPVNodeValue] = [
                "start": .double(Double(index)),
                "end": .double(Double(index + duration)),
                "text": .string("Cue \(index)")
            ]
            if overlappingWebVTT {
                fields["format"] = .string("webvtt")
                fields["settings"] = .string("line:-\(index % duration + 1) position:50%,center size:80% align:center")
            }
            return .map(fields)
        })
        let iterations = overlappingWebVTT ? 10 : 50
        let id = overlappingWebVTT ? "subtitle_webvtt_overlap" : "subtitle_timeline"
        var measurement = Measurement(id: id, iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for _ in 0 ..< iterations {
                total += MPVTextSubtitleTimeline.snapshots(from: node)?.count ?? 0
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * (1024 + duration - 1))
        }
        return measurement.json
    }

    private static func externalTrackRefreshes(repetitions: Int) throws -> [String: Any] {
        let external = (1 ... 64).map { id in
            let url = URL(fileURLWithPath: "/tmp/Playback subtitles/Track \(id).vtt")
            return MPVSession.ExternalTrack(descriptor: .init(url: url, type: .subtitle, clientID: "sub-\(id)"))
        }
        let values: [MPVNodeValue] = external.reversed().enumerated().map { index, track in
            .map([
                "id": .integer(Int64(index + 1)),
                "type": .string("sub"),
                "external": .bool(true),
                "external-filename": .string(track.url.path),
            ])
        }
        let previous = MPVSession.parseTrackList(values, externalTracks: external).tracks
        try #require(previous.first?.clientID == "sub-64")
        let iterations = 40
        var measurement = Measurement(id: "external_track_refresh_64", iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for _ in 0 ..< iterations {
                total += MPVSession.parseTrackList(values, externalTracks: external, reusing: previous).tracks.count
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * values.count)
        }
        return measurement.json
    }

    // The decoder returns all cues even when the client asks for one instant.
    private static func subtitlePointQueries(repetitions: Int) throws -> [String: Any] {
        typealias Node = NativeNodeFixture
        let keys = ["start", "end", "text", "track-id"]
        return try Node.withString("A line of dialogue") { text in
            try Node.withList([Node.double(0), Node.double(2), text, Node.integer(1)], keys: keys) { inactive in
                try Node.withList([Node.double(2), Node.double(4), text, Node.integer(1)], keys: keys) { active in
                    var cues = Array(repeating: inactive, count: 4096)
                    cues[2048] = active
                    return try Node.withList(cues) { reply in
                        let timestamp = Duration.seconds(2)
                        let iterations = 10
                        var measurement = Measurement(id: "subtitle_point_query_4096", iterations: iterations)
                        for _ in 0 ..< repetitions {
                            var total = 0
                            let start = Timing()
                            for _ in 0 ..< iterations {
                                let copy = MPVTextSubtitleTimeline.copyReply(reply, at: timestamp)
                                total += MPVTextSubtitleTimeline.snapshot(from: copy, at: timestamp)?.regions.count ?? 0
                            }
                            measurement.append(start, iterations: iterations)
                            try #require(total == iterations)
                        }
                        return measurement.json
                    }
                }
            }
        }
    }

    // A 4K downscale reports multiple passes, each carrying its own timing history.
    private static func renderPassDiagnostics(repetitions: Int) throws -> [String: Any] {
        typealias Node = NativeNodeFixture
        let time = Node.integer(250_000)
        let keys = ["desc", "last", "avg", "peak", "count", "samples"]
        return try Node.withString("color decoding") { name in
            try Node.withList(Array(repeating: time, count: 64)) { samples in
                try Node.withList([name, time, time, time, Node.integer(64), samples], keys: keys) { pass in
                    try Node.withList(Array(repeating: pass, count: 3)) { passes in
                        try Node.withList([passes, passes], keys: ["fresh", "redraw"]) { node in
                            let iterations = 1000
                            var measurement = Measurement(id: "render_pass_diagnostics", iterations: iterations)
                            for _ in 0 ..< repetitions {
                                var total = 0
                                let start = Timing()
                                for _ in 0 ..< iterations {
                                    let result = MPVPlaybackDiagnosticsParser.renderPasses(node)
                                    total += (result.fresh?.count ?? 0) + (result.redraw?.count ?? 0)
                                }
                                measurement.append(start, iterations: iterations)
                                try #require(total == 6 * iterations)
                            }
                            return measurement.json
                        }
                    }
                }
            }
        }
    }

    private static func trackQueries(repetitions: Int) throws -> [String: Any] {
        let player = MPVPlayer()
        var snapshot = MPVSessionSnapshot()
        snapshot.mediaInformation = .init(tracks: (1 ... 12).flatMap { id in
            [MPVTrackType.video, .audio, .subtitle].map { MPVMediaTrack(id: id, type: $0) }
        })
        player.apply(.init(generation: 0, update: .media(snapshot.mediaInformation), snapshot: snapshot))
        let iterations = 10000
        var measurement = Measurement(id: "player_track_queries", iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for _ in 0 ..< iterations {
                total += player.videoTracks.count + player.audioTracks.count + player.subtitleTracks.count
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * 36)
        }
        return measurement.json
    }

    // A stable nested array of native maps isolates copy cost from playback and property queries.
    private static func nativeNodeCopies(repetitions: Int) throws -> [String: Any] {
        let handle = try #require(mpv_create())
        defer { mpv_terminate_destroy(handle) }
        try #require(mpv_initialize(handle) >= 0)
        var node = mpv_node()
        try #require(mpv_get_property(handle, "command-list", MPV_FORMAT_NODE, &node) >= 0)
        defer { mpv_free_node_contents(&node) }
        let count = try #require(MPVNodeValue(copying: node).arrayValue?.count)
        try #require(count > 0)
        let iterations = 100
        var measurement = Measurement(id: "native_node_copy", iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for _ in 0 ..< iterations {
                total += MPVNodeValue(copying: node).arrayValue?.count ?? 0
            }
            measurement.append(start, iterations: iterations)
            try #require(total == iterations * count)
        }
        return measurement.json
    }

    private static func playbackTicks(repetitions: Int, subscribed: Bool) async throws -> [String: Any] {
        let iterations = 10000
        var measurement = Measurement(id: subscribed ? "player_tick_streams" : "player_tick", iterations: iterations)
        let player = MPVPlayer()
        let events = subscribed ? player.makeEventStream() : nil
        let timing = subscribed ? player.makeTimingStream() : nil
        defer { withExtendedLifetime((events, timing)) {} }
        var snapshot = MPVSessionSnapshot()
        snapshot.state = .playing
        snapshot.isPaused = false
        snapshot.isPlaybackReady = true
        snapshot.mediaInformation = .init(videoCodec: "h264", tracks: [.init(id: 1, type: .video), .init(id: 1, type: .audio)])
        player.apply(.init(generation: 0, update: .media(snapshot.mediaInformation), snapshot: snapshot))
        for _ in 0 ..< repetitions {
            let start = Timing()
            for index in 1 ... iterations {
                let tick = MPVEngineUpdate.timing(position: .milliseconds(index * 20), duration: .seconds(300), isSeekable: true)
                snapshot.apply(tick)
                player.apply(.init(generation: 0, update: tick, snapshot: snapshot))
            }
            measurement.append(start, iterations: iterations)
            try #require(player.position == snapshot.position)
        }
        var replay = player.makeTimingStream().makeAsyncIterator()
        try #require(await replay.next()?.position == snapshot.position)
        return measurement.json
    }

    private static func generatedFrames(repetitions: Int) throws -> [String: Any] {
        let reader = RGBFrames()
        let source = MPVMediaSource.rgb24 { reader }
        let open = try #require(source.open)
        let stream = try open()
        let size = reader.width * reader.height * 3
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 64)
        defer { bytes.deallocate() }
        let movie = try stream.read(at: 0, into: bytes)
        let header = try stream.read(at: Int64(movie), into: bytes)
        let iterations = Int(reader.frameCount)
        var measurement = Measurement(id: "rgb24_frame_1080p", iterations: iterations)
        var relativeTimes: [Double] = []
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for frame in 0 ..< iterations {
                let offset = movie + header + frame * (size + header)
                total += try stream.read(at: Int64(offset), into: bytes)
            }
            measurement.append(start, iterations: iterations)
            try #require(total == size * iterations && Int(bytes[size - 1]) == iterations - 1)

            // A 6 MB fill dominates each read and its throughput can change
            // mid-run. Pair direct and container reads on the same destination.
            var direct: UInt64 = 0
            var container: UInt64 = 0
            let pixels = bytes.bindMemory(to: UInt8.self)
            for frame in 0 ..< iterations {
                let offset = Int64(movie + header + frame * (size + header))
                let before = DispatchTime.now().uptimeNanoseconds
                reader.readFrame(at: Int64(iterations - 1 - frame), into: pixels)
                let middle = DispatchTime.now().uptimeNanoseconds
                _ = try stream.read(at: offset, into: bytes)
                let after = DispatchTime.now().uptimeNanoseconds
                direct += middle - before
                container += after - middle
            }
            try #require(direct > 0 && Int(bytes[size - 1]) == iterations - 1)
            relativeTimes.append(Double(container) / Double(direct))
        }
        var result = measurement.json
        var metrics = result["metrics"] as! [String: Any]
        metrics["timeRelativeToDirectFill"] = ["unit": "ratio", "direction": "lower", "samples": relativeTimes]
        result["metrics"] = metrics
        return result
    }

    // Exercise reads that split the padded DPX rows across the demuxer's buffers.
    private static func fragmentedFrames(repetitions: Int) throws -> [String: Any] {
        let reader = RGBFrames(width: 1919)
        let source = MPVMediaSource.rgb24 { reader }
        let open = try #require(source.open)
        let stream = try open()
        let size = ((reader.width * 3 + 3) & ~3) * reader.height
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 64)
        defer { bytes.deallocate() }
        let movie = try stream.read(at: 0, into: bytes)
        let header = try stream.read(at: Int64(movie), into: bytes)
        let iterations = Int(reader.frameCount)
        var measurement = Measurement(id: "rgb24_fragmented_1919x1080", iterations: iterations)
        for _ in 0 ..< repetitions {
            var total = 0
            let start = Timing()
            for frame in 0 ..< iterations {
                let offset = movie + header + frame * (size + header)
                for fragment in stride(from: 0, to: size, by: bytes.count) {
                    let destination = UnsafeMutableRawBufferPointer(rebasing: bytes.prefix(size - fragment))
                    total += try stream.read(at: Int64(offset + fragment), into: destination)
                }
            }
            measurement.append(start, iterations: iterations)
            let end = (size - 1) % bytes.count + 1
            try #require(total == size * iterations && Int(bytes[end - 4]) == iterations - 1 && bytes[end - 1] == 0)
        }
        return measurement.json
    }

    private static func overlayUpdates(repetitions: Int) async throws -> [String: Any] {
        let iterations = 2000
        var measurement = Measurement(id: "overlay_update_burst", iterations: iterations)

        for _ in 0 ..< repetitions {
            var submissions = 0
            var lastBitmap: MPVVideoOverlayBitmap?
            let renderer = MPVVideoOverlayRenderer(
                content: AnyView(Color.red),
                submit: { bitmap in
                    submissions += 1
                    lastBitmap = bitmap
                    return bitmap != nil
                },
                availabilityChanged: { _ in }
            )
            defer { renderer.invalidate() }
            renderer.updateSize(CGSize(width: 160, height: 90), displayScale: 1)
            try await eventually("initial benchmark overlay") { submissions > 0 }
            let before = submissions
            let start = Timing()

            for index in 0 ..< iterations {
                renderer.updateContent(AnyView(Color(.sRGB, red: 0, green: 0, blue: Double(index % 2))))
            }

            measurement.append(start, iterations: iterations)
            try await eventually("latest benchmark overlay") {
                submissions > before && lastBitmap?.bytes.first == 255
            }
        }

        return measurement.json
    }

    private static func ignoredLogs(repetitions: Int) -> [String: Any] {
        let iterations = 10000
        var measurement = Measurement(id: "diagnostics_ignored_logs", iterations: iterations)
        let engine = MPVSession(configuration: .init(logLevel: .none, videoOutput: .sampleBuffer)) { _ in }

        engine.queue.sync {
            engine.playbackRequestIsActive = true
            "demuxer".withCString { prefix in
                "info".withCString { level in
                    String(repeating: "ordinary native log payload ", count: 16).withCString { text in
                        var message = mpv_event_log_message()
                        message.prefix = prefix
                        message.level = level
                        message.text = text
                        withUnsafeMutablePointer(to: &message) { pointer in
                            var event = mpv_event()
                            event.event_id = MPV_EVENT_LOG_MESSAGE
                            event.data = UnsafeMutableRawPointer(pointer)

                            for _ in 0 ..< repetitions {
                                let start = Timing()
                                for _ in 0 ..< iterations {
                                    engine.handleLogMessage(event)
                                }
                                measurement.append(start, iterations: iterations)
                            }
                        }
                    }
                }
            }
        }

        return measurement.json
    }

    private static func decoderSnapshots(repetitions: Int) throws -> [String: Any] {
        let iterations = 1000
        var measurement = Measurement(id: "diagnostics_decoder_queries", iterations: iterations)
        let engine = MPVSession(configuration: .init()) { _ in }
        // An uninitialized native client rejects reads consistently without
        // starting playback. This measures bridge/query overhead, not decoding.
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }
        var reads: [Double] = []

        engine.queue.sync {
            engine.handle = handle
            defer { engine.handle = nil }

            for _ in 0 ..< repetitions {
                let before = engine.lifecycleDiagnostics.engineActivity.propertyReads
                let start = Timing()
                for _ in 0 ..< iterations {
                    _ = engine.decoderDiagnostics(hardwareDecoder: nil)
                }
                measurement.append(start, iterations: iterations)
                reads.append(Double(engine.lifecycleDiagnostics.engineActivity.propertyReads - before) / Double(iterations))
            }
        }

        var result = measurement.json
        var metrics = result["metrics"] as! [String: Any]
        metrics["propertyReadsPerOperation"] = ["unit": "reads/operation", "direction": "lower", "samples": reads]
        result["metrics"] = metrics
        return result
    }
}
#endif
