import Foundation
import SoundpostClient

func printLine(_ value: [String: Any]) throws {
  let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  FileHandle.standardOutput.write(bytes + Data([10]))
}
let args = Array(CommandLine.arguments.dropFirst())
let usage =
  "Usage: soundpostctl status | dip [dB] | cancel | levels BUNDLE_ID | activity | settings"
if args == ["--help"] {
  print(usage)
  exit(0)
}
guard let op = args.first,
  ["status", "dip", "cancel", "levels", "activity", "settings"].contains(op)
else {
  print(usage)
  exit(64)
}
var options: [String: Any] = [:]
if op == "levels" {
  guard args.count == 2 else {
    print(usage)
    exit(64)
  }
  options["app"] = args[1]
} else if op == "dip", args.count == 2, let db = Int(args[1]) {
  options["db"] = db
} else if args.count != 1 {
  print(usage)
  exit(64)
}
let stream = op == "levels" || op == "activity"
if stream { options["id"] = "cli" }
do {
  let client = try PlaybackClient(timeout: stream ? 60 : 1)
  let result = try client.exchange(op, options)
  try printLine(result)
  guard result["ok"] as? Bool == true else { exit(2) }
  while stream {
    let event = try client.next()
    try printLine(event)
    if event["event"] as? String == "ended" { break }
  }
} catch {
  try? printLine([
    "ok": false, "state": "unavailable", "reason": "Open Soundpost and check app access.",
  ])
  exit(1)
}
