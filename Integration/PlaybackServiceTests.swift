@testable import SoundpostClient
// The shared playback service from request to sample: the real envelope, socket, signature check
// and separate processes, with synthetic audio. It never opens a tap or an output.
import AVFoundation
import Foundation
import Security

@main enum PlaybackServiceTests {
    nonisolated(unsafe) static var checks = 0
    static func expect(_ condition: Bool, _ message: @autoclosure () -> String = "", line: Int = #line) {
        checks += 1
        guard !condition else { return }
        FileHandle.standardError.write(Data("PlaybackServiceTests.swift:\(line): \(message())\n".utf8))
        exit(1)
    }
    static func eventually(_ seconds: Double = 3, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return true }; usleep(5_000) }
        return condition()
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { exit(64) }
        if arguments[1] == "--host" { return try hostUntilKilled(URL(fileURLWithPath: arguments[2])) }
        let tool = URL(fileURLWithPath: arguments[1]), work = URL(fileURLWithPath: arguments[2])
        envelope()
        overlaps()
        interruptions()
        board()
        ownership()
        requests()
        identities()
        try activity(work.appendingPathComponent("activity"))
        try slowChecks(work.appendingPathComponent("e"))
        try conversation(work.appendingPathComponent("a"))
        try limits(work.appendingPathComponent("b"))
        try levels(work.appendingPathComponent("c"))
        try processes(work.appendingPathComponent("d"), tool)
        print("Playback service: \(checks) checks passed")
    }

    // MARK: Envelope

    /// Renders a constant signal and reports the level heard at each frame. Its clock follows its own samples.
    struct Player {
        let rate: Double, block: Int
        let gain: PlaybackGain
        var clock: UInt64 = 10_000_000_000
        init(_ rate: Double = 48_000, block: Int = 512) {
            self.rate = rate
            self.block = block
            gain = PlaybackGain(rate: rate)
        }
        func frames(_ ms: Double) -> Int { Int(ms * rate / 1000) }
        mutating func play(_ ms: Double) -> [Float] {
            var levels = [Float](), left = frames(ms), matching = true
            while left > 0 {
                let count = min(left, block)
                var samples = [Float](repeating: 0.5, count: count * 2)
                gain.render(&samples, frames: count, now: clock)
                for i in 0..<count {
                    if samples[i * 2] != samples[i * 2 + 1] { matching = false }
                    levels.append(samples[i * 2] / 0.5)
                }
                clock += UInt64(Double(count) * 1_000_000_000 / rate)
                left -= count
            }
            expect(matching, "Both channels keep the same level")
            return levels
        }
    }
    static func level(_ db: Double) -> Float { Float(pow(10, -db / 20)) }
    static func steepest(_ levels: [Float]) -> Float { zip(levels, levels.dropFirst()).map { abs($0 - $1) }.max() ?? 0 }

    static func envelope() {
        for rate in [16_000.0, 44_100, 48_000, 96_000, 192_000] {
            for block in [64, 471, 4096] {
                var player = Player(rate, block: block)
                expect(player.play(50).allSatisfy { $0 == 1 }, "Silence before a dip leaves samples exact")
                player.gain.dip(PlaybackDip(), layer: 0, now: player.clock)
                let heard = player.play(2100), low = level(5)
                func at(_ ms: Double) -> Float { heard[player.frames(ms)] }
                expect(at(10) < 0.85 && at(10) > low + 0.1, "Part-way down at 10 ms: \(at(10))")
                expect(abs(at(20.5) - low) < 0.0005, "Down 5 dB by 20 ms: \(at(20.5))")
                expect(abs(at(418) - low) < 0.0005, "Held for 400 ms")
                expect(heard.min()! >= low - 0.0001, "Never deeper than asked")
                let release = Array(heard[player.frames(421)..<player.frames(1919)])
                // Float rounding is about -140 dB here.
                expect(zip(release, release.dropFirst()).allSatisfy { $0 <= $1 + 0.000001 }, "The release only rises")
                expect(at(1170) > low + 0.15 && at(1170) < 0.85, "Half-way back at half the release")
                expect(at(1900) < 1 && heard[player.frames(1922)...].allSatisfy { $0 == 1 }, "Exact again after 1.92 s")
                // A straight 20 ms ramp moves (1 - low) / attack per frame. The curve peaks at 1.5 times that.
                expect(steepest(heard) < 1.6 * (1 - low) / Float(player.frames(20)), "No click at \(rate) Hz")
                expect(player.gain.atUnity && player.gain.appReduction == 0 && player.gain.appDips == 1)
            }
        }
    }

    static func overlaps() {
        var speech = Player(), both = Player()
        for player in [speech, both] { player.gain.duck(by: 9, until: player.clock + 1_000_000_000) }
        expect(speech.play(200) == both.play(200))
        both.gain.dip(PlaybackDip(), layer: 0, now: both.clock)
        let alone = speech.play(700), together = both.play(700)
        expect(alone == together && abs(alone.last! - level(9)) < 0.0001, "The deeper dip is heard, never the sum")
        expect(both.gain.reduction == 9 && both.gain.appReduction > 0, "Each dip reports its own depth")
        // Speech ends 100 ms from now, while the other app's release is still under way.
        let rest = both.play(2000), usual = speech.play(2000)
        expect(rest.min()! >= level(9) - 0.0001 && zip(rest, usual).allSatisfy { $0 <= $1 }, "Speech keeps its own timing")
        expect(rest.last == 1 && both.gain.atUnity)

        // A dip already playing never makes speech any less deep.
        var early = Player()
        early.gain.dip(PlaybackDip(holdMs: 2000), layer: 0, now: early.clock)
        _ = early.play(100)
        early.gain.duck(by: 9, until: early.clock + 500_000_000)
        expect(abs(early.play(200).last! - level(9)) < 0.0001)
        expect(abs(early.play(900).last! - level(5)) < 0.0001, "Speech ends and the other dip carries on")

        // Four apps at once. Only the deepest is heard.
        var crowd = Player()
        for (layer, db) in [2, 6, 4, 3].enumerated() { crowd.gain.dip(PlaybackDip(db: db), layer: layer, now: crowd.clock) }
        expect(abs(crowd.play(200).last! - level(6)) < 0.0001 && crowd.gain.appReduction == 6)
    }

    static func interruptions() {
        // A second sound during the release carries on from the level playing now.
        var player = Player()
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock)
        var heard = player.play(1200)
        expect(heard.last! > 0.7)
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock)
        heard += player.play(2000)
        expect(steepest(heard) < 1.6 * (1 - level(5)) / Float(player.frames(20)), "No click between two sounds")
        expect(abs(heard[player.frames(1300)] - level(5)) < 0.0001 && heard.last == 1 && player.gain.appDips == 2)

        // Ending early, with a release longer than the whole dip had left.
        player = Player()
        player.gain.dip(PlaybackDip(db: 12, attackMs: 5, holdMs: 100, releaseMs: 50), layer: 0, now: player.clock)
        _ = player.play(50)
        player.gain.endDip(layer: 0, releaseMs: 3000)
        heard = player.play(3100)
        expect(steepest(heard) < 0.001 && heard[player.frames(1500)] < 0.75 && heard.last == 1, "A long cancel fades all the way")

        // Ending can never slow down a release that is nearly over.
        player = Player()
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock)
        _ = player.play(1900)
        player.gain.endDip(layer: 0, releaseMs: 3000)
        expect(player.play(60).last == 1)

        // The sound has already played by now, so its dip must not arrive late.
        player = Player()
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock - 251_000_000)
        expect(player.play(500).allSatisfy { $0 == 1 } && player.gain.appDips == 0, "A late dip is dropped")
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock - 200_000_000)
        expect(player.play(100).last! < 0.6 && player.gain.appDips == 1)
        player.gain.endDips()
        expect(player.play(330).last == 1, "Giving up the output ends every dip")
    }

    // MARK: Board and ownership

    static func board() {
        let board = PlaybackBoard(), dip = PlaybackDip()
        expect(board.dip(.music, dip, app: "a") == .waiting(.idle))
        for state in [PlaybackBoard.State.connecting, .listening, .unavailable("route")] {
            board.set(.music, state)
            expect(board.dip(.music, dip, app: "a") == .waiting(state), "Nothing is saved for later")
        }
        board.attach(.music, output: nil, levels: Bands())
        board.set(.music, .ready)
        expect(board.dip(.music, dip, app: "a") == .waiting(.connecting), "A tap that only measures can't lower anything")
        let buffer = PlaybackDelay(milliseconds: 0, rate: 48_000)
        board.attach(.music, output: buffer, levels: Bands())
        let now: UInt64 = 5_000_000_000
        for app in ["a", "b", "c", "d", "a"] { expect(board.dip(.music, dip, app: app, now: now) == .started) }
        expect(board.dip(.music, dip, app: "e", now: now) == .full, "Four apps at once")
        expect(board.dip(.music, dip, app: "e", now: now + dip.length + 200_000_000) == .started, "A finished app makes room")
        expect(board.dips == 0, "Nothing counts until the audio callback plays it")
        var samples = [Float](repeating: 0.5, count: 2 * 4800)
        buffer.gain.render(&samples, frames: 4800, now: now + dip.length + 201_000_000)
        expect(board.dips == 1 && board.reduction(.music) == 5)
        buffer.fail()
        expect(board.dip(.music, dip, app: "a") == .waiting(.connecting), "A closing output takes no more dips")
        board.detach(.music)
        expect(board.dips == 1 && board.reduction(.music) == 0, "The count outlives the output")
        board.reset()
        expect(board.state(.music) == .idle)
    }

    static func ownership() {
        // Opening one output per dip would keep switching the music between two paths.
        var apps = AppPlayback()
        expect(!apps.begin(at: 0), "Nobody asked")
        apps.fail("route")
        expect(apps.fault == nil)
        apps.want(true, at: 0)
        expect(apps.keeps && !apps.begin(at: 0), "Never replace Spotify before hearing it")
        apps.sound()
        for time in [1.0, 2, 3] { expect(apps.begin(at: time)) }
        expect(!apps.begin(at: 4) && apps.fault == "unstable" && !apps.keeps, "Three handoffs in 30 seconds")
        apps.newRoute()
        expect(!apps.keeps && !apps.begin(at: 50) && apps.fault == "unstable", "A new speaker never clears the limit")
        apps.playing(false, at: 60)
        apps.playing(true, at: 90)
        apps.newRoute()
        expect(!apps.begin(at: 91), "Nor does a pause, once it is reached")
        apps.want(false, at: 100)
        apps.want(true, at: 101)
        expect(apps.begin(at: 102) && apps.heard, "Off and on is the deliberate retry")

        // Before the limit, a real pause starts again. A flicker doesn't.
        expect(apps.begin(at: 103) && apps.begin(at: 104))
        apps.playing(false, at: 105)
        apps.playing(false, at: 106)
        apps.playing(true, at: 107)
        expect(apps.begin(at: 108) && apps.begin(at: 109))
        apps.playing(false, at: 109.5)
        apps.playing(true, at: 110)
        expect(apps.begin(at: 110.5) && !apps.begin(at: 111))

        // A mismatch while the speakers change gets one more try, after two matching checks.
        func route(_ device: UInt32) -> DuckRouteRecovery.Route {
            .init(stream: PlaybackStream(device: device, uid: "speaker", stream: 2, pair: .stereo), rate: 48_000,
                  music: [AudioOwner(id: 3, pid: 4, name: "Player", running: true)], reply: nil)
        }
        apps.want(false, at: 200)
        apps.want(true, at: 201)
        apps.fail("route")
        apps.settle(nil, at: 202)
        apps.settle(route(1), at: 202.5)
        apps.settle(route(9), at: 202.9)
        expect(apps.fault == "route")
        apps.settle(route(9), at: 203.3)
        expect(apps.keeps)
        apps.fail("route")
        apps.settle(route(9), at: 204)
        apps.settle(route(9), at: 204.5)
        expect(!apps.keeps, "Only one try for each output change")
        apps.newRoute()
        apps.fail("stream")
        apps.settle(route(9), at: 205)
        apps.settle(route(9), at: 205.5)
        expect(apps.fault == "stream", "A failed stream waits for the user")

        // Turning it off lets the last dip finish, and never waits for a stalled output.
        var player = Player()
        player.gain.dip(PlaybackDip(), layer: 0, now: player.clock)
        _ = player.play(100)
        apps.want(false, at: 300)
        expect(!apps.released(player.gain, at: 300.1) && apps.released(player.gain, at: 301))
        expect(!apps.released(player.gain, at: 302), "Hand back once")
        apps.want(true, at: 303)
        apps.want(false, at: 304)
        expect(!apps.released(nil, at: 304.1) && apps.releaseAt == nil, "Nothing open to hand back")
        expect(AppPlayback().releaseAt == nil)
    }

    // MARK: Requests and identity

    static func requests() {
        func problem(_ line: String) -> String? {
            do { _ = try PlaybackRequest(Data(line.utf8)); return nil }
            catch { return (error as? PlaybackRequest.Fault)?.reason }
        }
        let usual = try! PlaybackRequest(Data(#"{"v":1,"op":"dip","from":"ignored"}"#.utf8))
        expect(usual.dip == PlaybackDip(db: 5, attackMs: 20, holdMs: 400, releaseMs: 1500) && usual.id == nil)
        expect(usual.app == "com.spotify.client")
        for (line, reason) in [("", "json"), ("[]", "json"), ("{", "json"), ("{}", "v"), (#"{"v":2,"op":"dip"}"#, "v"),
                               (#"{"v":true,"op":"dip"}"#, "v"), (#"{"v":1}"#, "op"), (#"{"v":1,"op":"play"}"#, "op"),
                               (#"{"v":1,"op":"dip","db":true}"#, "db"), (#"{"v":1,"op":"dip","db":"5"}"#, "db"),
                               (#"{"v":1,"op":"dip","db":5.5}"#, "db"), (#"{"v":1,"op":"dip","db":-5}"#, "db"),
                               (#"{"v":1,"op":"dip","releaseMs":1e99}"#, "releaseMs"), (#"{"v":1,"op":"dip","holdMs":null}"#, "holdMs"),
                               (#"{"v":1,"op":"dip","id":7}"#, "id"), (#"{"v":1,"op":"dip","app":7}"#, "app"),
                               (#"{"v":1,"op":"dip","id":"\#(String(repeating: "x", count: 65))"}"#, "id"),
                               (#"{"v":1,"op":"dip","app":"\#(String(repeating: "x", count: 161))"}"#, "app")] {
            expect(problem(line) == reason, "\(line.prefix(60)) gave \(problem(line) ?? "no error")")
        }
    }

    static func onDisk(_ path: String) -> PlaybackPeer? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return PlaybackPeer.identity(code) { SecStaticCodeCheckValidity(code, [], $0) == errSecSuccess }
    }
    static func identities() {
        for path in ["/bin/zsh", "/usr/bin/osascript"] {
            expect(onDisk(path) == nil, "\(path) can run anyone's script, so it has no identity here")
        }
        let own = onDisk(Bundle.main.executablePath!)
        expect(own?.rule.hasPrefix("cdhash H\"") == true && own?.team == "", "A local build is trusted for that build only")
        expect(PlaybackPeer.ownTeam().isEmpty)
        expect(PlaybackPeer.clean(" Ex\u{0}am\nple ") == "Example" && PlaybackPeer.clean("\n") == nil)
    }

    // MARK: Service

    final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    /// Plays a synthetic signal through the real buffer in real time, without an audio device.
    final class Speaker: @unchecked Sendable {
        let buffer = PlaybackDelay(milliseconds: 0, rate: 48_000), bands = Bands()
        private let heard = Box([(at: UInt64, level: Float)]()), running = Box(true)
        init() {
            bands.configure(rate: 48_000)
            let thread = Thread { [self] in
                capture(960)
                var last = DispatchTime.now().uptimeNanoseconds
                while running.value {
                    usleep(4_000)
                    let now = DispatchTime.now().uptimeNanoseconds
                    let count = min(9600, Int((now - last) * 48 / 1_000_000))
                    guard count > 0 else { continue }
                    last = now
                    capture(count)
                    var output = [Float](repeating: 0, count: count * 2)
                    buffer.render(&output, frames: count, now: now)
                    if output[count * 2 - 1] > 0 { heard.value.append((now, output[count * 2 - 1] / 0.5)) }
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
        private func capture(_ count: Int) {
            var samples = [Float](repeating: 0.5, count: count * 2)
            samples.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                buffer.capture(&list)
                bands.consume(&list, host: AudioGetCurrentHostTime())
            }
        }
        var level: Float { heard.value.last?.level ?? 0 }
        func lowest(since time: UInt64) -> Float { heard.value.filter { $0.at >= time }.map(\.level).min() ?? 1 }
        func firstDrop(since time: UInt64) -> UInt64? { heard.value.first { $0.at >= time && $0.level < 0.999 }?.at }
        func stop() { running.value = false }
    }

    final class Host {
        let lease: PlaybackHost, board = PlaybackBoard(), service: PlaybackService
        let demands = Box([PlaybackDemand]()), report = Box(PlaybackService.Report()), peer: Box<PlaybackPeer?>
        let checking=Box(0.0)
        init(_ directory: URL, name: String = "Test Host", team: String = "", peer: PlaybackPeer? = nil) throws {
            lease = try PlaybackHost(directory: directory)
            let box = Box(peer), demands = demands, report = report, checking=checking
            self.peer = box
            service = PlaybackService(holding: lease, host: name, board: board, team: team,
                                      identify: { fd in Thread.sleep(forTimeInterval:checking.value); return box.value ?? PlaybackPeer.connected(fd) },
                                      serve: { demands.value.append($0) })
            service.observe { report.value = $0 }
        }
        var socket: URL { lease.directory.appendingPathComponent("playback.sock") }
        func client(_ timeout: Double = 2) throws -> PlaybackClient { try PlaybackClient(socket: socket, timeout: timeout) }
        func row(_ name: String) -> PlaybackApp? { report.value.apps.first { $0.name == name } }
    }
    static func folder(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func conversation(_ directory: URL) throws {
        _ = try folder(directory)
        let socket = directory.appendingPathComponent("playback.sock")
        do { _ = try PlaybackClient(socket: socket); expect(false) }
        catch { expect(error as? PlaybackClient.Fault == .notRunning, "With no host, a client just plays its sound") }

        let friend = PlaybackPeer(rule: "same team", name: "Bell", team: "ABCDE12345")
        let host = try Host(directory, team: "ABCDE12345", peer: friend)
        expect(host.service.start() && host.service.start())
        let mode = try FileManager.default.attributesOfItem(atPath: socket.path)[.posixPermissions] as? Int
        expect(mode == 0o600, "Only this user can connect")
        let bell = try host.client()
        expect(try bell.dip() == .init(ok: false, state: "off", reason: "", host: "Test Host"))
        expect(host.demands.value.isEmpty, "Off asks the engine for nothing")
        expect(eventually { host.row("Bell")?.access == [.lowerSpotify: .waiting] }, "Same developer also needs explicit approval")
        host.service.choose(host.row("Bell")!.id, .lowerSpotify, true)
        expect(host.report.value.state == "off")

        host.service.allow(true)
        expect(eventually { host.demands.value.last?.dips == true }, "One allowed app keeps one output ready")
        expect(try bell.status().state == "idle")
        host.board.set(.music, .listening)
        expect(try bell.status() == .init(ok: false, state: "connecting", reason: "listening", host: "Test Host"))
        host.board.set(.music, .unavailable("access"))
        expect(try bell.dip().state == "unavailable")

        let speaker = Speaker()
        defer { speaker.stop() }
        host.board.attach(.music, output: speaker.buffer, levels: speaker.bands)
        expect(eventually { speaker.level == 1 } && eventually { host.report.value.state == "ready" })
        expect(try bell.status().ok)
        let asked = DispatchTime.now().uptimeNanoseconds
        expect(try bell.dip() == .init(ok: true, state: "dipping", reason: "", host: "Test Host"))
        expect(eventually { speaker.firstDrop(since: asked) != nil })
        let wait = Double(speaker.firstDrop(since: asked)! - asked) / 1_000_000
        expect(wait < 100, "The music started down after \(wait) ms")
        expect(eventually { host.report.value.state == "dipping" && host.report.value.reductionDb == 5 }, "\(host.report.value)")
        expect(host.report.value.app == "Bell" && host.report.value.dips == 1)
        let bellID = host.row("Bell")!.id
        expect(host.report.value.lastDips[bellID] != nil)
        expect(host.report.value.activeDips == [bellID])
        expect(host.report.value.subscriptions[bellID] == nil, "A rendered dip is not a subscription")
        expect(eventually { abs(speaker.level - level(5)) < 0.001 } && abs(speaker.lowest(since: asked) - level(5)) < 0.001)
        expect(eventually { speaker.level == 1 } && eventually { host.report.value.state == "ready" })
        let whole = Double(DispatchTime.now().uptimeNanoseconds - asked) / 1_000_000_000
        expect(whole > 1.7, "Back after \(whole) s")

        // Ending early, and turning the switch off, both bring the music back quickly.
        expect(try bell.dip(holdMs: 3000, releaseMs: 3000).ok && eventually { speaker.level < 0.6 })
        expect(try bell.request("cancel", ["releaseMs": 50]).ok && eventually(0.5) { speaker.level == 1 })
        expect(try bell.dip(db: 12, holdMs: 3000).ok && eventually { speaker.level < 0.3 })
        host.service.allow(false)
        expect(eventually(1) { speaker.level == 1 } && host.demands.value.last?.dips == false)
        expect(try bell.dip().state == "off")
        host.service.allow(true)

        // The user's own choice beats the same-developer default, and lasts.
        let id = host.row("Bell")!.id
        host.service.choose(id, .lowerSpotify, false)
        expect(eventually { host.demands.value.last?.dips == false }, "With nobody allowed, let go of Spotify")
        expect(try bell.dip().state == "denied" && host.report.value.reason == "denied")
        let stranger = PlaybackPeer(rule: "another developer", name: "Visitor", team: "ZYXWV98765")
        host.peer.value = stranger
        let visitor = try host.client()
        expect(try visitor.dip().state == "approval" && eventually { host.report.value.reason == "approval" })
        expect(host.row("Visitor")?.sameDeveloper == false && host.demands.value.last?.dips == false)
        host.service.choose(host.row("Visitor")!.id, .lowerSpotify, true)
        expect(try visitor.dip().ok)
        let file = directory.appendingPathComponent("soundpost-access.json")
        expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        // Stopping removes the socket and the demand. A late call can't bring either back.
        host.service.stop()
        expect(!FileManager.default.fileExists(atPath: socket.path) && host.demands.value.last == PlaybackDemand())
        let count = host.demands.value.count
        host.service.allow(false)
        host.service.allow(true)
        host.service.choose(id, .lowerSpotify, true)
        usleep(100_000)
        expect(host.demands.value.count == count, "Without the lease, never ask for the audio again")
        do { _ = try visitor.dip(); expect(false) } catch { expect(error as? PlaybackClient.Fault == .noReply) }
    }

    static func limits(_ directory: URL) throws {
        _ = try folder(directory)
        let peer = PlaybackPeer(rule: "one", name: "One", team: "ABCDE12345")
        var host: Host? = try Host(directory, team: "ABCDE12345", peer: peer)
        do { _ = try PlaybackHost(directory: directory); expect(false) } catch { expect(error as? PlaybackHost.Fault == .busy, "One owner") }
        expect(host!.service.start())
        host!.service.allow(true)
        let speaker = Speaker()
        defer { speaker.stop() }
        host!.board.attach(.music, output: speaker.buffer, levels: speaker.bands)

        // Replies keep their order and carry the request's own ID, however the bytes arrive.
        let client = try host!.client()
        expect(try client.status().state == "approval")
        expect(eventually { host!.row("One") != nil })
        host!.service.choose(host!.row("One")!.id, .lowerSpotify, true)
        try client.write(Data(#"{"v":1,"op":"status","id":"1"}"#.utf8) + [10] + Data(#"{"v":1,"op":"nope","id":"2"}"#.utf8) + [10] +
                         Data(#"{"v":1,"op":"dip","id":"3","app":"com.apple.Music"}"#.utf8))
        let replies = try (0..<3).map { _ in try client.next() }
        expect(replies.map { $0["id"] as? String } == ["1", "2", "3"])
        expect(replies.map { $0["reason"] as? String } == [nil, "op", "app"], "Only Spotify has a safe route for lowering")
        let controls = replies[0]["controls"] as? [String: [String: Int]]
        expect(controls?["db"] == ["default": 5, "min": 1, "max": 12] && controls?["releaseMs"]?["default"] == 1500)

        // Each app has six quick dips, shared by all its connections. The refused one above counts.
        let answers = try (0..<8).map { _ in try client.dip() }
        expect(answers.prefix(5).allSatisfy(\.ok) && answers.last?.reason == "rate", "\(answers.map(\.state))")
        let second = try host!.client()
        expect(try second.dip().reason == "rate", "Reconnecting doesn't reset it")
        host!.peer.value = PlaybackPeer(rule: "two", name: "Two", team: "ABCDE12345")
        let other = try host!.client()
        expect(try other.status().state == "approval")
        expect(eventually { host!.row("Two") != nil })
        host!.service.choose(host!.row("Two")!.id, .lowerSpotify, true)
        expect(try other.dip().ok, "One noisy app can't block another")
        host!.peer.value = peer
        let third = try host!.client()
        _ = try? third.status()
        expect(try host!.client().next()["reason"] as? String == "connections", "Three connections for each app")

        // A flood is closed, and so is a line that never ends. Neither one stops the service.
        for _ in 0..<80 { guard (try? client.status()) != nil else { break } }
        do { _ = try client.status(); expect(false, "A flood keeps its connection") } catch {}
        host!.peer.value = PlaybackPeer(rule: "three", name: "Three", team: "")
        let endless = try host!.client()
        for _ in 0..<2 { try? endless.write(Data(repeating: 120, count: 4000)) }
        expect(try endless.next()["reason"] as? String == "json")
        host!.peer.value = nil
        expect(try other.status().ok, "Everyone else carries on")

        // A new host finds the same choices. A socket left behind by a crash isn't in the way.
        let id = host!.row("One")!.id
        host!.service.choose(id, .lowerSpotify, false)
        expect(eventually { host!.row("One")?.access[.lowerSpotify] == .denied })
        host!.service.stop()
        FileManager.default.createFile(atPath: directory.appendingPathComponent("playback.sock").path, contents: Data())
        host = nil
        let next = try Host(directory, name: "Next Host", team: "ABCDE12345", peer: peer)
        expect(!next.service.start(), "A regular file is never a stale socket")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("playback.sock"))
        expect(next.service.start())
        next.service.allow(true)
        expect(try next.client().dip() == .init(ok: false, state: "denied", reason: "", host: "Next Host"))
        next.service.forget(id)
        expect(eventually { next.row("One") == nil })
        next.service.stop()
    }

    static func activity(_ directory: URL) throws {
        _ = try folder(directory)
        let host = try Host(directory, peer: PlaybackPeer(rule: "lamp", name: "Lamp", team: "test"))
        expect(host.service.start())
        let options = ["id": "x", "app": "com.example.player"]
        var a: PlaybackClient? = try host.client()
        expect(try a!.request("levels", options).state == "off")
        expect(host.report.value.activity.isEmpty)
        host.service.allow(true)
        expect(try a!.request("levels", options).state == "approval")
        expect(eventually { host.report.value.activity.first?.connected == false })
        let id = host.row("Lamp")!.id
        host.service.choose(id, .soundLevels, true)
        expect(eventually { host.row("Lamp")?.access[.soundLevels] == .allowed })
        expect(host.report.value.activity.first?.connected == false, "A grant is not a session")
        expect(try a!.request("levels", options).state == "listening")
        expect(eventually { host.report.value.activity.first?.connected == true })
        var second: PlaybackClient? = try host.client()
        expect(try second!.request("levels", options).state == "listening")
        a = nil
        host.peer.value = PlaybackPeer(rule: "bell", name: "Bell", team: "test")
        expect(try host.client().status().state == "approval")
        expect(eventually { host.report.value.activity.map(\.name) == ["Lamp", "Bell"] })
        expect(host.report.value.activity.map(\.connected) == [true, false])
        second = nil
        expect(eventually { host.report.value.activity.count == 2 && host.report.value.activity.allSatisfy { !$0.connected } })
        host.service.forget(id)
        expect(eventually { host.report.value.activity.map(\.name) == ["Bell"] })
        let voice = try host.client()
        expect(try voice.request("activity", ["id":"voice"]).state == "approval")
        let bell = host.row("Bell")!.id
        host.service.choose(bell, .replyActivity, true)
        expect(eventually { host.row("Bell")?.access[.replyActivity] == .allowed })
        expect(try voice.request("activity", ["id":"voice"]).state == "listening")
        expect(eventually { host.report.value.activity.first?.connected == true })
        expect(try voice.request("stop", ["id":"voice"]).state == "stopped")
        expect(eventually { host.report.value.activity.first?.connected == false })
        expect(try voice.request("activity", ["id":"voice"]).state == "listening")
        host.service.choose(bell, .replyActivity, false)
        expect(eventually { host.report.value.activity.first?.connected == false })
        host.service.allow(false)
        expect(eventually { host.report.value.activity.isEmpty && !host.report.value.apps.isEmpty })
        host.service.allow(true)
        expect(eventually { host.report.value.enabled && host.report.value.activity.isEmpty })
        host.service.stop()
    }

    static func levels(_ directory: URL) throws {
        _ = try folder(directory)
        let peer = PlaybackPeer(rule: "lamp", name: "Lamp", team: "ABCDE12345")
        let host = try Host(directory, team: "ABCDE12345", peer: peer)
        expect(host.service.start())
        host.service.allow(true)
        let client = try host.client(), player = "com.example.player"
        let wanted: [String: Any] = ["app": player, "id": "x"]
        expect(try client.request("levels", wanted).state == "approval", "Listening always needs its own approval")
        expect(host.demands.value.last?.levels.isEmpty != false)
        for hidden in ["com.openai.codex", "com.openai.codex.helper", "com.ethansk.HeyChat", "com.ethansk.LumaBeat", "not an app"] {
            expect(try client.request("levels", ["app": hidden, "id": "x"]).reason == "app", "\(hidden) is never measured")
        }
        expect(eventually { host.row("Lamp") != nil })
        host.service.choose(host.row("Lamp")!.id, .soundLevels, true)
        expect(eventually { host.row("Lamp")?.access[.soundLevels] == .allowed })
        expect(try client.request("levels", ["app": player]).reason == "id")
        expect(try client.request("levels", wanted).state == "listening")
        let source = AudioSource(player: player)!
        expect(host.demands.value.last?.levels == [source] && host.demands.value.last?.dips == false,
               "Measuring an app never mutes or replaces it")
        let quiet = try client.next()
        expect(quiet["event"] as? String == "quiet" && quiet["state"] as? String == "idle", "\(quiet)")
        let speaker = Speaker()
        defer { speaker.stop() }
        host.board.attach(source, output: nil, levels: speaker.bands)
        let reading = try client.next()
        expect(Set(reading.keys) == ["event", "high", "id", "low", "mid", "v"], "Three figures and nothing else")
        expect((reading["low"] as? Double ?? 0) > 0.3 && reading["id"] as? String == "x", "\(reading)")
        expect(try client.request("stop", ["id": "x"]).state == "stopped" && host.demands.value.last?.levels.isEmpty == true)
        expect(try client.request("levels", wanted).ok)
        host.service.choose(host.row("Lamp")!.id, .soundLevels, false)
        var last = try client.next()
        while last["event"] as? String == "levels" { last = try client.next() }
        expect(last["event"] as? String == "ended" && last["state"] as? String == "denied", "Taking access away stops it now")
        expect(eventually { host.demands.value.last?.levels.isEmpty == true })
        host.service.stop()
    }

    static func slowChecks(_ directory: URL) throws {
        _ = try folder(directory)
        let host = try Host(directory, team: "ABCDE12345", peer: PlaybackPeer(rule: "bell", name: "Bell", team: "ABCDE12345"))
        expect(host.service.start())
        host.service.allow(true)
        let speaker = Speaker()
        defer { speaker.stop() }
        host.board.attach(.music, output: speaker.buffer, levels: speaker.bands)
        expect(eventually { speaker.level == 1 })

        expect(try host.client().status().state == "approval")
        expect(eventually { host.row("Bell") != nil })
        host.service.choose(host.row("Bell")!.id, .lowerSpotify, true)
        host.checking.value = 0.4
        let late = try host.client(), asked = DispatchTime.now().uptimeNanoseconds
        expect(try late.dip() == .init(ok: false, state: "connecting", reason: "", host: "Test Host"), "Its sound has already played")
        usleep(100_000)
        expect(speaker.lowest(since: asked) == 1 && host.board.dips == 0, "Never lower the music late")
        expect(try late.dip().ok, "The next sound is on time")
        expect(eventually { host.board.dips == 1 })

        // Connecting while the sound loads leaves time for a slow check. So does a quick one.
        let early = try host.client()
        usleep(1_000_000)
        expect(try early.dip().ok)
        host.checking.value = 0.05
        expect(try host.client().dip().ok)
        host.service.stop()
    }

    // MARK: Separate processes

    static func hostUntilKilled(_ directory: URL) throws {
        let host = try Host(directory, name: "Crashing Host")
        guard host.service.start() else { exit(1) }
        host.service.allow(true)
        print("ready")
        fflush(stdout)
        withExtendedLifetime(host) { while true { sleep(60) } }
    }
    static func run(_ tool: URL, _ arguments: [String]) throws -> [String] {
        let process = Process(), output = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    static func processes(_ directory: URL, _ tool: URL) throws {
        _ = try folder(directory)
        // A host that is killed leaves its socket behind but not its lease.
        let crashing = Process(), output = Pipe()
        crashing.executableURL = Bundle.main.executableURL
        crashing.arguments = ["--host", directory.path]
        crashing.standardOutput = output
        try crashing.run()
        expect(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) == "ready\n")
        let socket = directory.appendingPathComponent("playback.sock").path
        do { _ = try PlaybackHost(directory: directory); expect(false) } catch { expect(error as? PlaybackHost.Fault == .busy) }
        expect(try run(tool, [socket, "dip"]) == ["false|approval||Crashing Host"], "A separate app, with its own real identity")
        kill(crashing.processIdentifier, SIGKILL)
        crashing.waitUntilExit()
        expect(FileManager.default.fileExists(atPath: socket))
        expect(try run(tool, [socket, "dip"]) == ["false|notRunning||"], "A dead host never holds up a sound")

        let host = try Host(directory)
        expect(host.service.start())
        host.service.allow(true)
        let speaker = Speaker()
        defer { speaker.stop() }
        host.board.attach(.music, output: speaker.buffer, levels: speaker.bands)
        expect(eventually { speaker.level == 1 })
        let name = tool.lastPathComponent
        expect(try run(tool, [socket, "status"]) == ["false|approval||Test Host"])
        expect(eventually { host.row(name)?.access == [.lowerSpotify: .waiting] }, "The name comes from the app, not the request")
        host.service.choose(host.row(name)!.id, .lowerSpotify, true)
        let asked = DispatchTime.now().uptimeNanoseconds
        expect(try run(tool, [socket, "status", "dip"]) == ["true|ready||Test Host", "true|dipping||Test Host"])
        expect(eventually { abs(speaker.lowest(since: asked) - level(5)) < 0.001 }, "The dip outlives the app that asked")
        expect(eventually { speaker.level == 1 } && host.report.value.dips == 1)

        // The same name in a different build is a different app until the user allows it.
        let copy = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: tool, to: copy)
        let signing = Process()
        signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signing.arguments = ["--force", "--sign", "-", "--identifier", "another.build", copy.path]
        signing.standardError = FileHandle.nullDevice
        try signing.run()
        signing.waitUntilExit()
        expect(signing.terminationStatus == 0)
        expect(try run(copy, [socket, "dip"]) == ["false|approval||Test Host"])
        expect(eventually { host.report.value.apps.filter { $0.name == name }.count == 2 })
        host.service.stop()
    }
}
