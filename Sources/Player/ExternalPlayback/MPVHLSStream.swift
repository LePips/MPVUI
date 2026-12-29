import AVFoundation
import Foundation
import MPVCore
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#endif

/// Manages HLS packaging and its HTTP server for one playback session.
/// Limits how far packaging runs ahead of playback. Seeking outside its window requires a new session.
@MainActor
final class MPVHLSStream {

    private(set) var startTime: Duration
    private(set) var packagingInfo: MPVMediaPackager.Info?
    private(set) var preparationPlan: MPVExternalPlaybackPlan?
    private(set) var failure: String? {
        didSet { onFailure?() }
    }

    var onFailure: (() -> Void)?
    private var requiresForeground = false
    private var packager: MPVMediaPackager?
    private var transcoder: MPVMediaTranscoder?
    private let directory: URL
    private let server: MPVHTTPMediaServer
    private let encryption: MPVHLSEncryption?

    private var updatesTask: Task<Void, Never>?
    private var encodedPosition: Double
    private var playbackPosition: Double
    private var isThrottled = false
    private var hasStarted = false
    private var isFinished = false
    private var isStopped = false
    private var isInactive = false
    @MPVMainActorResource
    private var applicationObservers: [NSObjectProtocol] = []

    var isEncrypted: Bool {
        encryption != nil
    }

    var isTranscoding: Bool {
        preparationPlan?.isTranscoding ?? false
    }

    init(startTime: Duration, allowsUnencryptedStreaming: Bool = false) throws {
        self.startTime = startTime
        encodedPosition = startTime.seconds
        playbackPosition = startTime.seconds

        directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("MPVUI-Stream-\(UUID().uuidString)", isDirectory: true)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        encryption = allowsUnencryptedStreaming ? nil : MPVHLSEncryption()
        server = MPVHTTPMediaServer(directory: directory, encryption: encryption)
    }

    nonisolated deinit {
        guard !isStopped else { return }

        updatesTask?.cancel()
        encryption?.expire()
        performMainActorCleanup { [_applicationObservers, transcoder, packager, server, directory] in
            _applicationObservers.wrappedValue.forEach { NotificationCenter.default.removeObserver($0) }
            _applicationObservers.release()
            Task {
                await server.stop()
                await packager?.stop()
                await transcoder?.stop()
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    // RFC 8216 §4.1 measures contiguous segments over half to one and a half target durations.
    // A short tail can have more container overhead than audio and cannot stand alone as the peak.
    static func peakBitRate(_ segments: [(duration: Double, bits: Double)], targetDuration: Double) -> Double {
        var peak = 0.0
        for start in segments.indices {
            var duration = 0.0
            var bits = 0.0
            for segment in segments[start...] {
                duration += segment.duration
                guard duration <= targetDuration * 1.5 else { break }

                bits += segment.bits
                if duration >= targetDuration * 0.5 {
                    peak = max(peak, bits / duration)
                }
            }
        }
        return peak
    }

    func asset(url: URL) -> AVURLAsset {
        encryption?.asset(url: url) ?? AVURLAsset(url: url)
    }

    func start(source: URL, options: [String: String], toneMapHDR: Bool = false, advertisedHost: String? = nil) async throws -> URL {
        try await start(
            source: source,
            packaging: MPVMediaPackagingOptions(mpv: options),
            toneMapHDR: toneMapHDR,
            advertisedHost: advertisedHost
        )
    }

    func start(
        source: URL,
        packaging: MPVMediaPackagingOptions,
        toneMapHDR: Bool = false,
        advertisedHost: String? = nil,
        onPreparation: @escaping @MainActor (MPVExternalPlaybackPlan) -> Void = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        guard !isStopped, !hasStarted else { throw CancellationError() }

        hasStarted = true
        let usesRenderer = packaging.requiresRenderer
        if usesRenderer {
            let plan = MPVExternalPlaybackPlan(rendering: packaging, toneMapsHDR: toneMapHDR)
            preparationPlan = plan
            requiresForeground = plan.requiresForeground
            onPreparation(plan)
        }

        let url = try await server.start(advertisedHost: advertisedHost)

        try Task.checkCancellation()
        guard !isStopped else { throw CancellationError() }

        observeApplicationState()
        let playlist = directory.appendingPathComponent(usesRenderer ? "stream.m3u8" : "media.m3u8")
        let (checks, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        if usesRenderer {
            let transcoder = MPVMediaTranscoder()
            self.transcoder = transcoder
            let updates = transcoder.updates

            updatesTask = Task { [weak self] in
                defer { signal.yield() }
                for await update in updates {
                    guard let self, !self.isStopped else { return }

                    switch update {
                    case let .progress(position):
                        self.encodedPosition = position
                        self.throttle()

                    case .finished:
                        self.isFinished = true

                    case let .failed(message):
                        self.failure = message
                    }
                }
            }

            transcoder.start(.init(
                source: source,
                playlist: playlist,
                startTime: startTime,
                options: packaging.mpv,
                equalizer: packaging.equalizer,
                equalizerSampleRate: packaging.equalizerSampleRate,
                toneMapHDR: toneMapHDR,
                initiallyPaused: requiresForeground && isInactive
            ))
        } else {
            let packager = MPVMediaPackager()
            self.packager = packager
            let updates = packager.updates

            updatesTask = Task { [weak self] in
                defer { signal.yield() }
                for await update in updates {
                    guard let self, !self.isStopped else { return }

                    switch update {
                    case let .prepared(info):
                        self.packagingInfo = info
                        self.startTime = .seconds(info.startTime)
                        let plan = info.preparationPlan
                        self.preparationPlan = plan
                        onPreparation(plan)
                        self.requiresForeground = info.requiresForeground
                        packager.setPaused(self.requiresForeground && self.isInactive)

                    case .finished:
                        self.isFinished = true

                    case let .failed(message):
                        self.failure = message
                    }
                }
            }

            packager.start(source: source, playlist: playlist, startTime: startTime, options: packaging)
        }

        var deadline = ContinuousClock.now + .seconds(60)
        var previousCheck = ContinuousClock.now

        // Long conversions can publish enough segments before the producer finishes.
        // Short streams and failures wake the reader immediately when updates end.
        let polling = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(100))
                signal.yield()
            }
        }
        defer {
            polling.cancel()
            signal.finish()
        }

        for await _ in checks {
            try Task.checkCancellation()
            guard !isStopped else { throw CancellationError() }

            let now = ContinuousClock.now

            if requiresForeground && isInactive {
                deadline += now - previousCheck
            }

            previousCheck = now

            if let failure {
                throw MPVHTTPMediaServer.ServerError(failure)
            }

            if let text = try? String(contentsOf: playlist, encoding: .utf8) {
                var segments = 0
                text.enumerateLines { line, stop in
                    if line.hasPrefix("#EXTINF:") {
                        segments += 1
                        stop = segments == 3
                    }
                }

                if segments >= 3 || (isFinished && segments > 0 && text.contains("#EXT-X-ENDLIST")) {
                    if !usesRenderer {
                        try publishMasterPlaylist(media: text)
                    }

                    return url
                }
            }

            if isFinished {
                throw MPVHTTPMediaServer.ServerError("Packaging produced no playable HLS segments.")
            }

            guard ContinuousClock.now < deadline else {
                throw MPVHTTPMediaServer.ServerError("Media packaging did not produce playable segments within 60 seconds.")
            }
        }

        throw CancellationError()
    }

    func updatePlaybackPosition(_ position: Duration) {
        guard !isStopped, !isFinished, playbackPosition != position.seconds else { return }

        playbackPosition = position.seconds
        packager?.updatePlaybackPosition(position)
        throttle()
    }

    func stop() async {
        guard !isStopped else { return }

        isStopped = true
        applicationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        applicationObservers.removeAll()
        updatesTask?.cancel()
        updatesTask = nil
        encryption?.expire()
        await server.stop()
        await packager?.stop()
        await transcoder?.stop()
        packager = nil
        transcoder = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func throttle() {
        guard let transcoder, !isFinished, !isStopped else { return }

        let ahead = encodedPosition - playbackPosition
        let paused = (requiresForeground && isInactive) || (isThrottled ? ahead > 12 : ahead > 24)
        guard paused != isThrottled else { return }

        isThrottled = paused
        transcoder.setPaused(paused)
    }

    private func publishMasterPlaylist(media: String) throws {
        guard let info = packagingInfo else {
            throw MPVHTTPMediaServer.ServerError("Missing packaging information.")
        }

        var text = try String(contentsOf: directory.appendingPathComponent("master.m3u8"), encoding: .utf8)

        if !info.videoCodec.isEmpty || !info.hasVideo {
            let codecs = [info.videoCodec, info.audioCodec].filter { !$0.isEmpty }.joined(separator: ",")

            text = text.replacingOccurrences(of: #",CODECS="[^"]*""#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "#EXT-X-STREAM-INF:", with: "#EXT-X-STREAM-INF:CODECS=\"\(codecs)\",")
        }

        if info.hasAudio {
            let audio = """
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Audio\",\
            DEFAULT=YES,AUTOSELECT=YES,CHANNELS=\"\(info.audioChannels)\"\
            \n
            """
            text = text.replacingOccurrences(of: "#EXT-X-STREAM-INF:", with: audio + "#EXT-X-STREAM-INF:AUDIO=\"audio\",")
        }

        if info.hasVideo {
            text = text.replacingOccurrences(
                of: "#EXT-X-STREAM-INF:",
                with: "#EXT-X-STREAM-INF:VIDEO-RANGE=\(info.videoRange),FRAME-RATE=\(String(format: "%.3f", info.frameRate)),"
            )
        }

        if info.dolbyVisionProfile != 0 {
            let codec = String(format: "dvh1.%02d.%02d", info.dolbyVisionProfile, info.dolbyVisionLevel)

            if info.dolbyVisionProfile == 5 {
                text = text.replacingOccurrences(of: #"hvc1\.[^,\"]+"#, with: codec, options: .regularExpression)
            } else {
                text = text.replacingOccurrences(
                    of: "#EXT-X-STREAM-INF:",
                    with: "#EXT-X-STREAM-INF:SUPPLEMENTAL-CODECS=\"\(codec)/\(info.videoRange == "HLG" ? "db4h" : "db1p")\","
                )
            }
        }

        // Copied tracks can have missing or underestimated bitrates.
        // Weight by time because copied tracks can have uneven keyframe intervals.
        var duration = 0.0
        var totalDuration = 0.0
        var totalBits = 0.0
        var targetDuration = 0.0
        var segments: [(duration: Double, bits: Double)] = []

        for line in media.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                targetDuration = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 0
            } else if line.hasPrefix("#EXTINF:") {
                duration = Double(line.dropFirst(8).prefix { $0 != "," }) ?? 0
            } else if line.hasSuffix(".m4s"),
                      duration > 0,
                      let size = try FileManager.default
                          .attributesOfItem(atPath: directory.appendingPathComponent(String(line)).path)[.size] as? Int
            {
                let bits = Double(size) * 8
                totalBits += bits
                totalDuration += duration
                segments.append((duration, bits))
            }
        }

        // Keep headroom only when the rest of the stream has yet to be packaged.
        let headroom = media.contains("#EXT-X-ENDLIST") ? 1.0 : 1.1
        let peak = Self.peakBitRate(segments, targetDuration: targetDuration)
        guard totalDuration > 0, totalBits > 0,
              let bandwidth = Int(exactly: ceil(max(peak, totalBits / totalDuration) * headroom)),
              let average = Int(exactly: ceil(totalBits / totalDuration))
        else {
            throw MPVHTTPMediaServer.ServerError("Invalid HLS segment bandwidth.")
        }

        text = text.replacingOccurrences(of: #",AVERAGE-BANDWIDTH=[0-9]+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(
            of: #"(?<!-)BANDWIDTH=[0-9]+"#,
            with: "BANDWIDTH=\(bandwidth),AVERAGE-BANDWIDTH=\(average)",
            options: .regularExpression
        )

        try text.write(to: directory.appendingPathComponent("stream.m3u8"), atomically: true, encoding: .utf8)
    }

    private func observeApplicationState() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        isInactive = UIApplication.shared.applicationState != .active
        isThrottled = requiresForeground && isInactive

        for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            applicationObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isStopped else { return }

                    self.isInactive = name == UIApplication.willResignActiveNotification
                    self.packager?.setPaused(self.packagingInfo == nil || (self.requiresForeground && self.isInactive))

                    if self.requiresForeground && self.isInactive {
                        // Wait for GPU processing to pause before the app becomes inactive.
                        self.isThrottled = true
                        self.transcoder?.setPaused(true, synchronously: true)
                    } else {
                        self.throttle()
                    }
                }
            })
        }
        #endif
    }
}
