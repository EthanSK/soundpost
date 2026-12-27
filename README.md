# Soundpost

[Website and interactive demo](https://ethansk.github.io/soundpost/) · [Integration guide](PROTOCOL.md) · [Licence](LICENSE)

One menu bar app for macOS. Let a light follow a song, lower Spotify during a notification, or detect when Codex is talking. Other apps connect locally and ask for the parts they need. Closing a client ends its subscriptions. No client becomes the audio host.

## Build and run

Use macOS 15 or later and Xcode with Swift 6.2 or later. No packages to install. A local build uses an ad hoc signature. If you replace a locally signed app, macOS or Soundpost may ask you to approve the new build.

```sh
git clone https://github.com/EthanSK/soundpost.git
cd soundpost
./scripts/build.sh
open dist/Soundpost.app
```

Move the app to Applications to keep it there. Open Soundpost from the Dock or the waveform in the menu bar. Connections and automatic lowering start off. Turn on **Allow app connections**, then run a client and approve only the actions you expect. Re-run a refused request after granting access. Turn off an action or forget the app to revoke access. Quit Soundpost to release playback.

Resize the main window from any edge or corner. Use the **−** and **+** buttons, pinch on a trackpad, or press **⌘−** and **⌘+** to zoom between 75% and 175%. Click the percentage or press **⌘0** to reset it. The menu bar panel stays compact. Click its Soundpost heading to open the full window.

In **App Access**, **Connected now** lists open subscriptions. **Last 15 minutes** shows when an app made a brief request or its last subscription ended. Requests can appear even when you decline them. Permissions are listed separately and stay saved between launches. Some signed helpers show both the product and executable name. The name is a display hint. Access follows the verified identity.

Soundpost keeps just the latest contact time for up to 16 recent apps in memory for 15 minutes. Turning off connections clears this list. No activity log is written to disk or exposed to clients.

For Codex replies, allow Accessibility so Soundpost can check live Voice controls. For playback, macOS may ask for System Audio Recording. Soundpost has no microphone input, does not read conversations or a session database and does not save or send audio. Sound stays in memory while effects run. Levels and activity can still reveal what you are listening to. Check the requesting app and its developer before approving.

If an older app already owns playback, Soundpost waits for the older version of Lights Action or Hey Mac to quit, then tries again. You can edit the level, reply switch and app access while waiting. Soundpost saves them immediately and applies them when it connects. New apps appear after their first request to Soundpost. Choose **Try again** to check for a free connection. Update the older app to a client build and quit its old process after playback is idle. On first setup, Soundpost keeps your previous Spotify reduction in dB if it can read it from Lights Action. Turn on **Lower Spotify during Codex replies** to use it. App permissions and the volume change for a gong are separate.

## Using the client in another app

The [no-sale terms](LICENSE) apply to the client and examples too. Check those terms before distributing an app with this code. For an independent implementation, use the [local protocol](PROTOCOL.md). Approving the command line tool lets other local scripts invoke its approved actions. Give it only the access you intend.

## Try a client

```sh
ctl=dist/Soundpost.app/Contents/MacOS/soundpostctl
"$ctl" status
"$ctl" levels com.apple.Music
# Control-C ends a subscription.
"$ctl" activity
# During local Spotify playback, only if you want a brief reduction
"$ctl" dip 5
```

Use the Swift package's **SoundpostClient** product in your own app. It links no audio engine. A signed client can also speak the [local protocol](PROTOCOL.md) directly.

```swift
import SoundpostClient

// On a worker queue as your sound starts. A failed dip must never block the sound.
let result = try? PlaybackClient().dip(db: 5)

// Keep the feed alive. Its callback runs off the main thread.
let feed = PlaybackFeed(operation: "levels", options: ["app": "com.apple.Music"]) { event in
    if let bass = event["low"] as? Double { print(bass) }
}
// Later, call feed.cancel()
```

## What runs where

- **Soundpost** owns the menu, saved choices, permissions and one exclusive local runtime.
- **SoundpostKit** implements Core Audio processing, signature checks, bounded requests and event delivery. Only Soundpost starts it. Each selected player has one shared audio tap. Spotify and Codex are the supported effect targets. Other eligible players can be measured without rerouting audio.
- **SoundpostClient** handles local requests and subscriptions. Use it from a native app without shipping another audio processor. There is no cloud service, network listener, plug-in loader or shell execution hook.
- Microphone analysis, speech recognition, lighting, sound files and what to do with a detected event stay in the client.

## Limits and checks

Reply detection is approximate. It checks for an active call and about 100 ms of sustained output from the Codex audio helper. Short sounds like mute tones usually pass without lowering music. Long effects can still count. It cannot identify who spoke into a microphone. Use the event time alongside your own speech evidence. A missing signal means unknown. Never suppress a command just because a connection failed.

Spotify must be playing locally on a compatible output. A missing route, competing old host, unavailable app or unapproved action can leave an effect unavailable. Music continues normally. Dips expire automatically and never change the Spotify volume slider. The deeper of two overlapping reductions wins.

Run `swift test` and `./scripts/test-service.sh` for offline tests with synthetic samples and a temporary socket. Run `./scripts/preview.mjs` with Node 22+ for the live-reloading website. For hardware acceptance, explicitly opt in on a test Mac and verify the intended player, a second app, an output switch, revocation and normal sound after quitting.

By Ethan S-K. [Source-available under the No-Sale Terms 1.1](LICENSING.md).
