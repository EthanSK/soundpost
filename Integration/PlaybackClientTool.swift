// The smallest separate app that can use the playback service. The test compiles this with
// PlaybackClient.swift and nothing else, exactly as another project would.
import Foundation

@main enum PlaybackClientTool {
    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count > 2 else { exit(64) }
        do {
            let host = try PlaybackClient(socket: URL(fileURLWithPath: arguments[1]), timeout: 2)
            for operation in arguments.dropFirst(2) {
                let reply = try host.request(operation)
                print([String(reply.ok), reply.state, reply.reason, reply.host].joined(separator: "|"))
            }
        } catch { print("false|\(error)||") }
    }
}
