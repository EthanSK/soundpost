# Local integration guide

Use the Swift product `SoundpostClient` from `https://github.com/EthanSK/soundpost.git` or a native client with Unix domain sockets. A client needs no microphone or audio privileges. Run socket calls on a worker. The menu app owns the runtime. A client must never start a second playback engine when a connection fails.

## Transport and approval

Connect to `PlaybackLink.socket`, a Unix stream at `~/Library/Application Support/LumaBeat/playback.sock`. The directory name keeps version 1 clients compatible. Send one UTF-8 JSON object per line, up to 4095 bytes plus newline. Every request includes `v` (1) and `op`. Responses include `v`, `ok`, `host`, `state` and optional `reason` and `id`. Event lines carry `event` and `id`. Prefer one subscription per connection. Close to unsubscribe or send stop with the same ID.

The runtime verifies the kernel's peer identity and signing requirement. Scripts run through a system interpreter cannot use a shared interpreter approval. Build a dedicated signed executable. For a local ad hoc build, approval applies only to that exact build. Apps from the same developer still need individual permission. Nothing grants access through a request. An access decision stays in the local application support directory, separately from your app's own preferences.

## Requests

| Request | Access and result |
| --- | --- |
| `{"v":1,"op":"status"}` | Ask about a Spotify dip. Ready means it can start immediately. The response includes control limits when approved. |
| `{"v":1,"op":"dip","db":5}` | Lower Spotify briefly. Repeating the request extends the dip. Optional integer db 1–12, attackMs 5–250, holdMs 0–3000, releaseMs 50–3000. Omit fields to inherit the runtime defaults. |
| `{"v":1,"op":"cancel"}` | Fade out only your own dip. |
| `{"v":1,"op":"levels","app":"com.apple.Music","id":"song"}` | Read three normalised bands. Events are levels with low, mid and high, or quiet during inactivity. Excludes Codex and protected audio helpers. |
| `{"v":1,"op":"activity","id":"voice"}` | Read a Codex reply signal. Activity events have call, available (a usable reply signal), speaking and at (seconds of system uptime). Discard stale events. The Spotify fade lasts longer than the speech signal. |
| `{"v":1,"op":"settings"}` | Read the automatic reply reduction. With the separate settings permission, optional enabled (boolean) and db (integer 3–24) update it. This cannot grant access to any client. |
| `{"v":1,"op":"mix","id":"lights","players":["com.spotify.client"],"replies":true}` | Advanced permission for live bands and playback effects. Including replies also requires separate reply activity permission. A mix event can carry bands keyed by bundle ID, timing health, ducking or volume updates. For each band array use low, mid, high and age in milliseconds. |
| `{"v":1,"op":"stop","id":"song"}` | End the named subscription. |

A mix may request spotifyDelay and spotifyDelayMs (1–2400), codexDelay and codexDelayMs (20–1000), codexBoostDb (0–12) and codexBoostAlways (also outside calls). Effects require the corresponding source. Request up to 20 player bundle IDs. Identical mixes can coexist. Different mixes return busy until the incompatible request ends. Use levels for independent subscriptions. No client has priority. No hook accepts arbitrary code, audio data, file paths or process IDs.

## Handling failure

Treat off, denied, approval, invalid, busy, unavailable, idle, connecting, a timeout or a closed socket as a skipped action. Never replay a late dip. A successful request acknowledges acceptance, not that a listener heard the effect. On ended, stop consuming that subscription. Ignore unknown event fields. Clients that stop reading are disconnected. Eight connections are available across apps, up to three per app. Request limits are shared per app. Ordinary requests replenish at ten per second, dips at two per second.

Use one-shot `PlaybackClient` calls or retain a `PlaybackFeed` for reconnection with a capped retry interval. A feed delivers connection status as well as events. Cancel it when the feature turns off. For custom integrations the command line client prints newline-delimited JSON and exits with 2 for a refused action, 1 for a missing connection, or 64 for invalid command syntax.

## Optional cue notifications

An app that already posts a local macOS distributed notification when it plays a short chime can use that event as a hint. On the receiving Mac, register the names you trust and relaunch Soundpost. Replace the example names with your app's events.

```sh
defaults write com.ethansk.Soundpost CueNotifications -array com.example.notes.start com.example.notes.stop
# To remove all cue hints
defaults delete com.ethansk.Soundpost CueNotifications
```

Soundpost observes up to 16 names only while checking replies. For 320 ms after a cue, a new reply needs about 180 ms of sustained audio instead of 100 ms. Existing speech continues. Hints cannot start capture, lower music, grant access or run commands. The sender is unverified, so do not use a notification for authorization. No notification content or cue timing is sent to clients.
