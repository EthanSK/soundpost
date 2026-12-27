import XCTest

@testable import SoundpostKit

final class HelperLabelTests: XCTestCase {
  func testProductIsShownOnlyForMatchingHelper() {
    let rule =
      #"anchor apple generic and identifier "org.example.ToneStudio.SendPlayer" and certificate leaf[subject.OU] = "TESTTEAM01""#
    XCTAssertEqual(
      PlaybackApps.label(name: "SendPlayer", rule: rule, team: "TESTTEAM01"),
      "Tone Studio · SendPlayer")
    XCTAssertEqual(PlaybackApps.label(name: "SendPlayer", rule: rule, team: ""), "SendPlayer")
    XCTAssertEqual(PlaybackApps.label(name: "My App", rule: rule, team: "TESTTEAM01"), "My App")
    XCTAssertEqual(PlaybackApps.label(name: "My App", rule: "cdhash H\"0000\"", team: ""), "My App")
  }
}
