import CMPV
import Foundation

/// Performs the initial seek against a bounded reader, without attaching the playback session's outputs.
/// Only the caller's worker drives the client. Cancellation can wake it during a native event wait.
package final class MPVStartTimeProbe: @unchecked Sendable {

    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var cancelled = false
    private var opened = false

    package init() {}

    package func cancel() {
        lock.withLock {
            cancelled = true
            if let handle {
                mpv_wakeup(handle)
            }
        }
    }

    package func run(
        reader: any MPVSeekableStream,
        filename: String,
        startTime: Duration,
        options: [String: String]
    ) throws {
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }

        let streams = MPVStreamRegistry()
        let source = MPVMediaSource(filename: filename) { [self] in
            try lock.withLock {
                guard !opened, !cancelled else { throw MPVPlayerError.seekUnavailable }

                opened = true
                return reader
            }
        }
        let url = streams.bind(source, as: .primary) { _ in }
        guard let client = mpv_create() else { throw MPVPlayerError.clientCreationFailed }

        var initialized = false
        defer {
            lock.withLock { handle = nil }
            // The native stream callbacks borrow the registry through the final close.
            withExtendedLifetime(streams) {
                if initialized {
                    mpv_terminate_destroy(client)
                } else {
                    mpv_destroy(client)
                }
            }
        }

        try configure(client, startTime: startTime, options: options)
        try check(streams.install(on: client), "Register prefetch stream")
        try check(mpv_initialize(client), "Initialize prefetch")
        initialized = true
        lock.withLock { handle = client }
        if options["hr-seek-demuxer-offset"] == nil {
            try check(mpv_hook_add(client, 0, "on_preloaded", 0), "Observe prefetch format")
        }
        let status = MPVSession.withCommandArguments(["loadfile", url.absoluteString, "replace"]) { mpv_command(client, $0) }
        try check(status, "Open prefetch stream")
        try waitForSeek(on: client, startTime: startTime)
    }

    private func check(_ result: Int32, _ context: String) throws {
        if result < 0 {
            throw MPVPlayerError.initializationFailed(context: context, code: result, message: String(cString: mpv_error_string(result)))
        }
    }

    private func configure(_ client: OpaquePointer, startTime: Duration, options: [String: String]) throws {
        // Restrict reads to the supplied stream. Do not inherit filters, scripts, secondary files or outputs.
        var settings = [
            "config": "no",
            "access-references": "no",
            "autoload-files": "no",
            "load-scripts": "no",
            "ao": "null",
            "vo": "null",
            "hwdec": "no",
            "vd-lavc-threads": "1",
            // Verify the exact target fits the budget without spending work on
            // picture quality. These options apply only to the throwaway decoder.
            "vd-lavc-skiploopfilter": "all",
            "vd-lavc-skipidct": "all",
            "audio-display": "no",
            "sid": "no",
            "pause": "yes",
            "idle": "yes",
            "cache": "no",
            "demuxer-thread": "no",
            "demuxer-readahead-secs": "0",
            "stream-buffer-size": "32768",
            // Limit initial stream analysis so high-bitrate PCM leaves room for the seek.
            "demuxer-lavf-probesize": "65536",
            "start": MPVSession.format(startTime)
        ]
        let inherited = ["aid", "audio", "vid", "video", "alang", "demuxer", "hr-seek", "hr-seek-demuxer-offset"]
        for (key, value) in options
            where inherited.contains(key) || key.hasPrefix("demuxer-rawaudio-") || key.hasPrefix("demuxer-rawvideo-")
        {
            settings[key] = value
        }
        for (key, value) in settings.merging(MPVBuiltInScripts.none, uniquingKeysWith: { _, script in script }) {
            let status = mpv_set_option_string(client, key, value)
            if key == "load-scripts" || MPVBuiltInScripts.none[key] != nil, status == MPV_ERROR_OPTION_NOT_FOUND.rawValue {
                continue
            }
            try check(status, "Set \(key)")
        }
    }

    private func waitForSeek(on client: OpaquePointer, startTime: Duration) throws {
        var sought = false
        while !lock.withLock({ cancelled }) {
            guard let event = mpv_wait_event(client, -1)?.pointee else { throw MPVPlayerError.seekUnavailable }

            switch event.event_id {
            case MPV_EVENT_HOOK:
                guard let hook = event.data?.assumingMemoryBound(to: mpv_event_hook.self).pointee else {
                    throw MPVPlayerError.seekUnavailable
                }

                if let format = mpv_get_property_string(client, "file-format") {
                    defer { mpv_free(format) }
                    let offset = MPVSession.preciseSeekDemuxerOffset(for: String(cString: format), startingAt: startTime)
                    try check(mpv_set_property_string(client, "hr-seek-demuxer-offset", MPVSession.format(offset)), "Set seek offset")
                }
                try check(mpv_hook_continue(client, hook.id), "Continue prefetch")

            case MPV_EVENT_SEEK:
                sought = true

            case MPV_EVENT_PLAYBACK_RESTART:
                guard sought else { throw MPVPlayerError.seekUnavailable }

                return

            case MPV_EVENT_END_FILE, MPV_EVENT_SHUTDOWN:
                throw MPVPlayerError.seekUnavailable

            case MPV_EVENT_QUEUE_OVERFLOW:
                throw MPVPlayerError.eventQueueOverflow

            default:
                break
            }
        }
        throw CancellationError()
    }
}
