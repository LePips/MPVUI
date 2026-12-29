import CMPV
import Dispatch
import Foundation

extension MPVSession {

    struct EqualizerState {

        // mpv persists the graph text, but FFmpeg commands only change the running instance.
        var installed: MPVAudioEqualizer.Graph?
        var running: MPVAudioEqualizer.Graph?
        var sampleRate: Int?
        var updateScheduled = false
        var label: String?
        var fileLocalFilters = false
        var failed = false
    }

    private var ownsAudioFilter: Bool {
        guard let label = equalizer.label else { return false }

        return getNode("af")?.arrayValue?.contains { $0.mapValue?["label"]?.stringValue == label } == true
    }

    /// Sets the curve for the current and future tracks. Native adjustments are coalesced on the session queue.
    public func setAudioEqualizer(_ value: MPVAudioEqualizer) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.latestSnapshot.audioEqualizer != value else { return }

            self.latestSnapshot.audioEqualizer = value
            guard self.handle != nil, self.isFileLoaded else {
                if self.pendingPreloadHookID != nil {
                    self.prepareEqualizerForLoad()
                }
                self.publishGlobally(.audioEqualizer(value, value.initialStatus))
                return
            }
            guard !self.equalizer.updateScheduled else { return }

            self.equalizer.updateScheduled = true
            self.queue.asyncAfter(deadline: .now() + .milliseconds(12)) { [weak self] in
                guard let self, self.equalizer.updateScheduled, !self.isClosed else { return }

                self.refreshEqualizer(liveEdit: true)
            }
        }
    }

    // on_preloaded runs before audio decoder selection. Installing here lets
    // the Apple output start in PCM directly and avoids opening a Dolby sink.
    func prepareEqualizerForLoad() {
        let curve = latestSnapshot.audioEqualizer
        // A file-local af write restores the previous native list on unload.
        // Its private graph may have been replaced or disabled in the meantime.
        let restored = equalizer.fileLocalFilters
        equalizer.fileLocalFilters = false
        guard restored || curve.requiresProcessing || equalizer.installed != nil else { return }

        equalizer.sampleRate = nil
        if curve.requiresProcessing, let tracks = getNode("track-list")?.arrayValue {
            let audio = tracks.compactMap(\.mapValue).filter { $0["type"]?.stringValue == "audio" }
            if audio.count == 1 {
                equalizer.sampleRate = audio[0]["demux-samplerate"]?.integerValue.flatMap(Int.init(exactly:))
            }
        }
        let graph = curve.processing(sampleRate: equalizer.sampleRate).graph
        if restored, !ownsAudioFilter {
            equalizer.installed = nil
            equalizer.running = nil
        }
        if !installEqualizer(graph, force: equalizer.failed || (restored && (graph != nil || ownsAudioFilter))) {
            publish(.audioEqualizer(curve, .unavailable))
        }
    }

    func refreshEqualizer(liveEdit: Bool = false) {
        let curve = latestSnapshot.audioEqualizer
        let edited = equalizer.updateScheduled
        guard edited || curve.requiresProcessing || equalizer.installed != nil else { return }
        guard isFileLoaded, handle != nil else {
            if edited {
                equalizer.updateScheduled = false
                publishGlobally(.audioEqualizer(curve, curve.initialStatus))
            }
            return
        }

        equalizer.updateScheduled = false
        if !liveEdit || equalizer.sampleRate == nil || equalizer.installed == nil {
            let rate = getInt64("audio-params/samplerate") ?? getInt64("current-tracks/audio/demux-samplerate")
            equalizer.sampleRate = rate.flatMap(Int.init(exactly:))
        }

        let (graph, status) = curve.processing(sampleRate: equalizer.sampleRate)
        let wasProcessing = equalizer.installed != nil
        let applied: Bool = if liveEdit, let graph, let running = equalizer.running, running.sameLayout(as: graph) {
            adjustEqualizer(from: running, to: graph) || installEqualizer(graph, force: true)
        } else {
            installEqualizer(graph)
        }

        let effective: MPVAudioEqualizer.Status
        if !applied || equalizer.failed {
            effective = .unavailable
        } else if graph == nil {
            if wasProcessing && edited {
                retryDolbyOutput()
            }
            effective = status
        } else if liveEdit, wasProcessing, latestSnapshot.audioEqualizerStatus == .active {
            effective = status
        } else if getInt64("current-tracks/audio/id") != nil, let format = getString("audio-out-params/format") {
            effective = format.hasPrefix("spdif") ? .unavailable : status
        } else {
            effective = hasPlaybackStarted ? .unavailable : .pending
        }

        if edited || effective != latestSnapshot.audioEqualizerStatus {
            publish(.audioEqualizer(curve, effective))
        }
    }

    // Commit the latest parameters once before a seek or decoder reset. This
    // covers the first buffered frame after lavfi_reset, before PLAYBACK_RESTART.
    func persistEqualizerAdjustments() {
        if equalizer.updateScheduled {
            // A seek can arrive before the slider coalescing interval expires.
            refreshEqualizer()
        } else if equalizer.running != equalizer.installed {
            _ = installEqualizer(equalizer.running)
        }
    }

    func userAudioFiltersChanged(fileLocal: Bool) {
        if fileLocal {
            equalizer.fileLocalFilters = true
        }
        guard latestSnapshot.audioEqualizer.requiresProcessing || equalizer.installed != nil else { return }

        // A caller may replace the list completely or append to the existing list.
        if !ownsAudioFilter {
            equalizer.installed = nil
            equalizer.running = nil
        }
        refreshEqualizer()
    }

    // Called only before retiring the client. A replayed user af list must
    // never contain a captured copy of this client's private filter.
    func detachEqualizerForSnapshot() {
        _ = installEqualizer(nil)
    }

    private func installEqualizer(_ graph: MPVAudioEqualizer.Graph?, force: Bool = false) -> Bool {
        guard force || equalizer.installed != graph else {
            equalizer.running = graph
            return true
        }

        let label = equalizer.label ?? "mpvui_eq_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        equalizer.label = label
        // Per-channel slice workers are expensive for short, low-latency audio frames.
        let arguments = if let graph {
            ["af", "add", "@\(label):lavfi=[\(graph.chain(includingFlatBands: true))]:o=[threads=1]"]
        } else {
            ["af", "remove", "@\(label)"]
        }
        guard equalizerCommand(arguments) else { return false }

        equalizer.failed = false
        equalizer.installed = graph
        equalizer.running = graph
        return true
    }

    private func adjustEqualizer(from old: MPVAudioEqualizer.Graph, to graph: MPVAudioEqualizer.Graph) -> Bool {
        guard let label = equalizer.label else { return false }

        func setLevel() -> Bool {
            equalizerCommand(["af-command", label, "volume", "\(graph.preamp)dB", "volume@pre"])
        }

        // Apply attenuation before boosts to avoid a transient overload.
        if graph.preamp < old.preamp, !setLevel() {
            return false
        }
        for cutting in [true, false] {
            for index in graph.bands.indices {
                let gain = graph.bands[index].gain
                let previous = old.bands[index].gain
                guard gain != previous, (gain < previous) == cutting else { continue }
                guard equalizerCommand(["af-command", label, "gain", String(gain), "equalizer@b\(index)"]) else { return false }
            }
        }
        if graph.preamp > old.preamp, !setLevel() {
            return false
        }
        equalizer.running = graph
        return true
    }

    // Internal filter edits must not be recorded as caller mutations of "af".
    private func equalizerCommand(_ arguments: [String]) -> Bool {
        guard let handle else { return false }

        return Self.withCommandArguments(arguments) { native.command(handle, $0) } >= 0
    }

    private func retryDolbyOutput() {
        #if canImport(Darwin)
        // 0015 marks passthrough as failed when processing requires PCM.
        // An explicit AO reload clears that flag and seeks to the audible clock.
        guard configuration.audio.dolbyDecoding == .automatic, lastSeekable, !isSeeking,
              getString("current-ao") == "avfoundation",
              let codec = getString("audio-codec-name"), codec == "ac3" || codec == "eac3",
              getString("audio-out-params/format")?.hasPrefix("spdif") == false,
              getNode("af")?.arrayValue?.isEmpty == true,
              getDouble("speed") == 1, getDouble("pitch") == 1,
              (getDouble("volume") ?? 100) <= 100, (getDouble("volume-gain") ?? 0) <= 0
        else { return }

        _ = runCommand(["ao-reload"])
        #endif
    }
}
