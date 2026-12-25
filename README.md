# MPVUI

A Swift video player for SwiftUI and [Android](Android/README.md) Compose, backed by mpv.

## Usage

```swift
import MPVUI
import SwiftUI

struct MyVideoPlayer: View {

    @State
    private var player = MPVPlayer()

    let url: URL

    var body: some View {
        MPVVideoPlayer(player: player)
            .task(id: url) { player.load(url) }
    }
}
```

### Cached HTTP playback on Apple platforms

For a finite download, opt into adaptive range requests when creating the source. Use `player.load(url)` for live streams, HLS and DASH.

```swift
import Foundation
import MPVUI

@MainActor
func playRecording(_ request: URLRequest, on player: MPVPlayer) async throws {
    let source = try await MPVMediaSource.cachedHTTP(
        request,
        maximumBytes: 64 * 1024 * 1024,
        concurrency: .adaptive()
    )
    try Task.checkCancellation()
    player.load(source)
}
```

The reader starts with one request and can grow to four by default. It stays sequential on cellular, expensive and constrained paths. Inspect `player.bufferStatus.httpRanges` for the request limit, measured download speed, estimated playback demand and latest decision. The disk budget is independent of the player's demuxer cache.

Hosts that already track network changes can supply their own policy in place of automatic path monitoring. Keep the policy for the lifetime of the source and call `update` on each path change, even when the limit stays the same.

```swift
let network = MPVHTTPNetworkPolicy(maximumConcurrentRequests: 1)
let concurrency = MPVHTTPConcurrency.adaptive(maximum: 8, network: network)
// Pass concurrency to cachedHTTP. Raise the limit when the host reports unmetered Wi-Fi.
network.update(maximumConcurrentRequests: 4)
```

Use `.sequential` or `.fixed(4)` for a fixed policy. The existing `maximumConcurrentRequests` overload still defaults to one.

To prepare several possible next items while the current one plays, keep a handle for each URL or `URLRequest`. The server must support byte ranges and provide a strong ETag.

```swift
let next = player.startPrefetch(nextURL, startTime: .seconds(90), maximumBytes: 8 * 1024 * 1024)
let alternate = player.startPrefetch(alternateURL, maximumBytes: 1024 * 1024)

// When the viewer chooses the next item, cancel the other transfer.
player.load(next) // Starts at 90 seconds as soon as enough data arrives.
alternate.cancel()
```

Loading a handle reuses cached ranges and continues the active request at playback priority. The same player also reuses an unambiguous URL candidate when you call `player.load(nextURL)`. Pass the handle explicitly for custom requests or to choose between candidates with the same URL. Cancelling or releasing an unused handle stops its download. Once selected, playback owns the request.

Prefetch uses the player's configured start time unless you supply one. For a nonzero start, mpv locates the packets needed for the seek. Container headers, index, and media share one budget (`maximumBytes`, 4 MiB by default). Use `player.load(next, startTime: .zero)` to override the prepared position. Playback uses a separate rolling cache (`playbackCacheBytes`, 16 MiB by default) for the remaining bytes.

Use `try await next.value` or `try await player.prefetch(nextURL)` to wait for preparation. A seek that needs more than the budget throws `URLError(.dataLengthExceedsMaximum)`. The handle and returned source retain the prepared ranges and up to one closed reader's rolling cache for replay.

## Development

- [Architecture](Documentation/ARCHITECTURE.md): shared core, platform integration, and build diagrams.
- [Building](Build/BUILD.md): native libraries, local artifact selection, and release candidates.
- [Patches](Build/PATCHES.md): native changes and their purposes.
- [Rendering](Build/RENDERING.md): video output, high dynamic range, and subtitles.
- [Testing](Documentation/TESTING.md): shared core, platform integration, and consumer checks.
