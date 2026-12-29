package enum MPVEngineUpdate: Sendable {

    case state(MPVPlaybackState)
    case paused(Bool)
    case timing(position: Duration, duration: Duration, isSeekable: Bool)
    case frameRate(Double?)
    case chapter(Int?)
    case videoFrame(Bool)
    case playbackReady(Bool)
    case prepareDisplayForAutoplay
    case seekCompleted(MPVSeekResult)
    case externalTrackLoaded(MPVExternalTrackLoadResult)
    case buffer(MPVBufferStatus)
    indirect case media(MPVMediaInformation)
    indirect case audioEqualizer(MPVAudioEqualizer, MPVAudioEqualizer.Status)
    case videoShaders([MPVRenderingQuality.ShaderSource])
    indirect case diagnostics(MPVPlaybackDiagnostics)
    case dolbyVision(MPVDolbyVisionStatus)
    case color(MPVRenderColorStatus)
    case audio(volume: Double, isMuted: Bool, playbackRate: Double)
    case textSubtitles(TextSubtitleSnapshot)
    case error(MPVPlayerError, fatal: Bool)
    case log(MPVLogMessage)
}
