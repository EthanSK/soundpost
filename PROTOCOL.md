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

During a slow meter scan a mix event can contain only `v`, `id`, `event: "mix"` and `heartbeat: true`. This means the connection is still open. Let previous measurements expire normally. A heartbeat carries no audio, levels, playback progress or evidence of a call.

For app dips, a status of `unavailable` with reason `unstable` means Soundpost left Spotify playing directly after repeated attempts to switch playback. A pause or speaker change keeps this protection in place. Soundpost can try again after a fresh Spotify launch, at least 30 seconds after the stop, once the output is stable. Turning off all requests for app dips and deliberately enabling them again also starts a fresh attempt. A missed dip is never replayed.

A mix may request spotifyDelay and spotifyDelayMs (1–2400), codexDelay and codexDelayMs (20–1000), codexBoostDb (0–12) and codexBoostAlways (also outside calls). Effects require the corresponding source. Request up to 20 player bundle IDs. Identical mixes can coexist. Different mixes return busy until the incompatible request ends. Use levels for independent subscriptions. No client has priority. No hook accepts arbitrary code, audio data, file paths or process IDs.

## Handling failure

Treat off, denied, approval, invalid, busy, unavailable, idle, connecting, a timeout or a closed socket as a skipped action. Never replay a late dip. A successful request acknowledges acceptance, not that a listener heard the effect. On ended, stop consuming that subscription. Ignore unknown event fields. Clients that stop reading are disconnected. Eight connections are available across apps, up to three per app. Request limits are shared per app. Ordinary requests replenish at ten per second, dips at two per second.

Use one-shot `PlaybackClient` calls or retain a `PlaybackFeed` for reconnection with a capped retry interval. A feed delivers connection status as well as events. Cancel it when the feature turns off. For custom integrations the command line client prints newline-delimited JSON and exits with 2 for a refused action, 1 for a missing connection, or 64 for invalid command syntax.

### Preserving playback during changes

When changing the playback owner, feed or meter, run `swift test` and `./scripts/test-service.sh` on macOS before shipping. Keep these cases covered across the client and service.

- A slow Voice check may keep an existing output at normal gain. Stale evidence must never start a new output or renew a dip.
- Stall readings beyond the feed deadline, then briefly fill the socket. The same delayed mix must survive with no invented samples or call evidence. Check that revocation and an actual disconnect still release demand.
- If Spotify has fallen back to direct playback, resizing an active delay must preserve that choice. Turning the effect off and back on allows a new attempt. Removing a player must clear its old capture failure without disturbing unrelated players.

For a live incident, compare player progress with the delayed frame count, output handoffs and app restarts. A moving playhead alone cannot establish uninterrupted sound.

## Playback displays and controls

A client that renders its own short sound may include an optional numeric `peak` in a `dip` request. Use a linear amplitude from 0 to 1 measured from that sound. Omit the field if unavailable. This displays one short-lived meter reading, never audio. Send a single request at actual audible onset, outside the real-time callback. Do not send on launch, silence or a failed start.

The user can select timing for a particular caller in Soundpost. When selected, a status response advertises the chosen values with equal minimum, maximum and default. Clients should display these as controlled by Soundpost. Returning to app timing restores normal ranges. This applies to that verified client only.

Monitoring sources added in the window does not grant any client a new subscription. Local meters reuse existing mix readings or the shared levels path. User-created rules can lower Spotify once when a source crosses the chosen threshold after at least half a second of quiet. Spotify cannot trigger itself. Codex Voice continues to use the dedicated reply detector.

## Optional cue notifications

An app that already posts a local macOS distributed notification when it plays a short chime can use that event as a hint. On the receiving Mac, add each trusted name in **Short sounds → Notification names**. Edits apply immediately. For initial setup before launch, the same names can be supplied in the app defaults. Replace the example names with your app's events.

```sh
defaults write com.ethansk.Soundpost CueNotifications -array com.example.notes.start com.example.notes.stop
# To remove all cue hints
defaults delete com.ethansk.Soundpost CueNotifications
```

Soundpost observes up to 16 names only while checking replies. For 320 ms after a cue, a new reply needs about 180 ms of sustained audio instead of 100 ms. Existing speech continues. Hints cannot start capture, lower music, grant access or run commands. The sender is unverified, so do not use a notification for authorization. No notification content or cue timing is sent to clients.

## Microphone filters

The optional filters in SoundpostClient run inside the requesting app. They work independently of the playback service. The filtering app supplies matching samples from an authorised input or a local playback feed. It keeps the mic and reference on the same clock, clears history when routes change and handles missing audio. Soundpost never requests mic access, opens a client's files or receives its samples.

Use `MicrophoneFilters.run` with a typed `MicrophoneFilterPlugin`. The plug-in receives the current Soundpost settings and returns a result to that caller alone. A plug-in is compiled with the app. There is no dynamic code loader.

* `LightLevelFilter` takes a 4 kHz reference and mic window. Hold out the end to check a new sound. Only retry reflections near a confirmed path. `RoomNoise` estimates a steady floor from a full-band power envelope. Keep one instance per mic and reset on input changes.
* `NearbySpeechFilter` compares simultaneous 8 kHz windows and returns the remaining waveform, power and match location. Only the caller decides when nearby speech pauses a video.
* `CommandSourceFilter` compares a phrase with a specific 8 kHz mono source. A command needs matching syllables at a consistent delay. Never substitute a mix of all players or trust a call indicator as evidence.

Soundpost owns the two tuning switches. Clients read its defaults on first use and refresh when the host signals a change. A notification has no audio or settings payload. A client can keep working while the host is closed. Turning a switch on cannot open a device, enable another app's feature or grant access to an audio stream.

## Speaker audio

For an overall microphone level, read `SpeakerSource.current` and call `resolved(forOutputUID:)` with the default output’s device UID. Recheck after each route change. When `onlyWhenOutput` is on, the app uses Mac playback on other outputs or while the route is unknown. Keep the saved choice intact. A change of source invalidates the learned delay and room path. For `.mac`, use your existing playback reference. For `.device` or `.external`, keep a `SpeakerReferenceInput` while filtering. Consume or copy the stereo block during the callback, without blocking or allocating on an audio thread. Release the input on a device change or when filtering stops. `SpeakerSourceFallback` responds immediately to a failed input and waits half a second on interrupted data or recovery. Use the fallback only if the app already has permission. If neither source is usable, pass the microphone level unchanged.

Choose a stereo loopback pair that contains the speaker mix alone. The device reader verifies the saved device ID, channel map and names. An interface’s mixer can change the signal without changing those names. Check the mix when changing its routing. Never use a general speaker mix to decide which app issued a command.

For **App or script**, run the [example publisher](Integration/speaker-reference.py) yourself. Pipe already available live stereo PCM into it. Soundpost never executes scripts. The publisher listens at the address displayed in the app, also available as `SpeakerSource.socket`. This is a local feed for the current account. Any process running as that user could supply or read it. Use trusted producers and never include microphone audio. Each receiving app connects only while using this source. No audio goes back.

Send 10 ms blocks in real time, including silence. Each block starts with ASCII SPR1, a 32-bit unsigned frame count, the 64-bit floating-point sample rate in Hz and a 64-bit floating-point timestamp in seconds from CLOCK_UPTIME_RAW at the end of the block. Follow with interleaved left/right 32-bit floats, all fields little-endian. The consumer rejects malformed data and drops stale samples. See the example for limits.

### Live readings

Set `requested` to the saved mode, `source` to the mode in use and `otherOutput` to true when the output choice caused a switch. For measured windows, `reference` optionally reports the louder playback channel’s mean power in dBFS. Omit it if unknown. A high playback level does not establish a microphone match.

Call `FilterReporter.record` on your measuring queue with a `FilterReading` per comparison. Report measured input, post-playback and final levels in dBFS, excluding any display gate or brightness floor. The reporter averages power over about 200 ms. Use waiting or unavailable without levels when measurement is impossible. Call `stop()` as soon as filtering ends.

Soundpost accepts these numbers only from signed apps with an allowed playback mix, levels or reply activity permission while app connections are on. It checks the connecting process and shows a reading as live for at most one second. The graph holds up to 30 seconds of numbers in memory per reporting app. It resets when the playback source changes. Closing a connection, losing fresh readings, revoking access or turning connections off clears the corresponding history. Soundpost receives no microphone samples. No output device or system microphone is changed.
