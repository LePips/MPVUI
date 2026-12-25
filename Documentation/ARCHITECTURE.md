# MPVUI architecture

MPVUI compiles the same Swift playback core for Apple platforms and Android. Each playback session owns its libmpv handle. Platform APIs and observers access that session without creating another playback engine. Each platform handles its own UI, rendering, and operating-system services.

## Runtime ownership

Platform APIs send commands to the shared session, the session returns copied state, errors, logs, and subtitle results. Apple and Android each link their own native library build.

```mermaid
flowchart TB
    subgraph Apple["Apple — iOS, macOS, tvOS"]
        AUI["SwiftUI / UIKit / AppKit"]
        AF["MPVUI<br/>Swift MPVPlayer"]
        AUI <--> AF
    end

    subgraph Android["Android"]
        DUI["Compose / Android Views"]
        DF["Kotlin MPVPlayer<br/>StateFlow and Kotlin models"]
        BR["JNI + MPVCoreAndroid<br/>Typed commands and copied state"]
        DUI <--> DF
        DF <--> BR
    end

    subgraph Shared["Shared source"]
        CORE["MPVCore — native Swift<br/>MPVSession owns playback<br/>Commands, state, events, and recovery<br/>Tracks, subtitles, parsing, and policy"]
        C["CMPV<br/>Portable libmpv C binding"]
        CORE --> C
    end

    AF <-->|Commands and state| CORE
    BR <-->|Commands and state| CORE
    C -->|Apple build| AN["Apple libmpv + FFmpeg"]
    C -->|Android build| DN["Android libmpv + FFmpeg"]
```

`MPVSession` orders commands, event processing, source changes, queries, and shutdown on one serial queue. It copies native event data before libmpv can reuse the memory. Shutdown rejects late callbacks and completes or cancels pending work before releasing resources.

Swift callers use `MPVMediaSource` for both primary media and external tracks. A source can hold a URL, immutable bytes, or a factory for seekable readers. The session retains the factory across replay. Each native open gets an independent reader, and libmpv requests data on its own threads. Audio and video generators implement `MPVPCMReader` or `MPVVideoFrameReader` to supply Float32 audio or packed RGB video at an absolute frame position. The core handles container framing and byte seeks.

On Apple platforms, [cached HTTP playback](../README.md#cached-http-playback-on-apple-platforms) pins a finite resource after redirects. Only validated ranges with a matching strong ETag enter the rolling disk cache. Servers that ignore ranges can supply a single bounded stream. Adaptive sources use the network demuxer cache when the player leaves caching on automatic.

The session sends buffer observations only to the current primary reader. It compares aggregate response bytes per active download second with speed-adjusted packet demand. A shrinking buffer or cache wait can trigger a larger request window. The reader checks the measured gain, backs off after failures and returns to smaller windows as playback stabilizes. Window changes preserve disk slots and playback position. Demuxer read-ahead and HLS rendition selection remain independent.

GPU outputs apply an ordered chain of mpv GLSL hooks to decoded video from any source. The initial rendering configuration and the live `setVideoShaders(_:)` control accept local files and inline shader text. Replacing the chain updates the current picture while preserving the playback timeline and track selections.

| Component                                                            | Responsibility                                                                                              |
| -------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| [`MPVCore`](../Sources/MPVCore/)                                     | Shared models, session ownership, playback state, parsing, subtitle queries, and command and output policy. |
| [`CMPV`](../Sources/CMPV/)                                           | Portable C declarations connecting Swift to the platform's libmpv build.                                    |
| [`MPVUI`](../Sources/Player/MPVPlayer.swift)                         | Observable Apple player, views, configuration, and system integration.                                      |
| [`MPVCoreAndroid`](../Sources/MPVCoreAndroid/)                       | Android session configuration and versioned C interface with retained handles and owned buffers.            |
| [`JNI bridge`](../Android/mpvui/src/main/cpp/mpvui.cpp)              | Java interaction, typed transport, retained Android surfaces, and content and asset access.                 |
| [`Kotlin player`](../Android/mpvui/src/main/java/mpvui/MPVPlayer.kt) | Android services, Kotlin models, command delegation, and state delivery through coroutines.                 |

`MPVCore` depends on portable Foundation and Dispatch APIs and `CMPV`. Platform frameworks and UI libraries live in the adapters. Kotlin models expose shared state through the Kotlin API.

## Platform services

Platform adapters manage rendering, audio, file access, and system integration. They provide the core with native options, capability information, source access, and opaque surface bindings.

```mermaid
flowchart TB
    CORE["Shared MPVCore<br/>Playback sequencing and resource lifetime"]

    subgraph Apple["Apple-specific components"]
        AA["MPVUI player and Apple adapters"]
        AV["Video<br/>Sample-buffer output or Metal / MoltenVK<br/>VideoToolbox hardware decoding"]
        AS["System services<br/>AVFoundation audio<br/>PiP and external playback<br/>Display matching and scoped file access"]
        AA --> AV
        AA --> AS
    end

    subgraph Android["Android-specific components"]
        DA["Kotlin / JNI adapters<br/>Android session configuration"]
        DV["Video<br/>OpenGL ES GPU output or native Surface<br/>MediaCodec hardware decoding"]
        DS["System services<br/>AudioTrack / OpenSL ES and audio focus<br/>Activity lifecycle and PiP<br/>Content access, assets, secure connections, and display hints"]
        DA --> DV
        DA --> DS
    end

    AA <-->|Options, capabilities, surface bindings| CORE
    DA <-->|Options, capabilities, surface bindings| CORE
```

Adapters retain surfaces until native rendering has detached and its work has finished. The core orders surface changes through opaque handles.

Apple keeps the configured video output for the player's lifetime. Android allows fallback only when the app requests automatic output. Unsupported explicit output choices produce an error.

The shared core records high dynamic range (HDR) and Dolby Vision source metadata separately from decoder and output evidence. Source tags and display capabilities alone don't confirm the active presentation path. See [Rendering](../Build/RENDERING.md) for platform output behavior.

## Build and distribution

Both platforms use the same pinned mpv and FFmpeg revisions. Each has its own patches, dependencies, toolchain, and binaries. The [package manifest](../Package.swift) excludes Apple binary targets, Objective-C code, and Apple framework links from Android builds.

```mermaid
flowchart TB
    SW["Shared Swift and C sources<br/>MPVCore + CMPV"]
    NATIVE["Pinned mpv + FFmpeg sources<br/>Platform-specific patch selections"]

    subgraph Apple["Apple build"]
        KIT["MPVKit-derived recipes<br/>and prebuilt dependencies"]
        AB["Apple SDK native build"]
        XC["Libmpv XCFramework"]
        SP["SwiftPM / Xcode<br/>Compile MPVUI + shared core"]
        APP["Apple application"]
        KIT --> AB
        AB --> XC
        XC --> SP
        SP --> APP
    end

    subgraph Android["Android build"]
        RECIPE["mpv-android recipes<br/>Android NDK"]
        DB["Android native build<br/>arm64-v8a and x86_64"]
        SO["libmpv.so + native dependencies"]
        SC["Swift Android SDK<br/>Compile MPVCoreAndroid"]
        AAR["Gradle AAR<br/>Kotlin + JNI + Swift core<br/>Native libraries and Swift runtimes"]
        APK["Android application"]
        RECIPE --> DB
        DB --> SO
        SO --> SC
        SC --> AAR
        AAR --> APK
    end

    NATIVE --> AB
    NATIVE --> DB
    SW --> SP
    SW --> SC
```

The Apple build uses recipes adapted from [MPVKit](https://github.com/mpvkit/MPVKit) and pinned prebuilt dependencies from that project. This repository's build tooling produces the `Libmpv` XCFramework consumed by SwiftPM.

Android builds libmpv with pinned `mpv-android` recipes and the Android Native Development Kit (NDK). The Swift Android SDK compiles the shared core to a native library. Gradle bundles Kotlin, the Java Native Interface (JNI) bridge, the core, native dependencies, and Swift runtimes into the archive.

[Inputs.lock.json](../Build/Inputs.lock.json) pins build inputs. Input fingerprints detect stale outputs, and Android packaging verifies library and runtime compatibility for both supported architectures.
