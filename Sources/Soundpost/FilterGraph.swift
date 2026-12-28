import Charts
import SoundpostClient
import SoundpostKit
import SwiftUI

// “What it’s reducing it by” is the difference between measured levels,
// not the lamp threshold or the strength of the selected playback feed.
// Keep only recent numbers in memory, never microphone audio. — GPT-6.3 Astra
struct FilterHistory {
  static let duration = 30.0
  private(set) var readings: [FilterReading] = []

  mutating func append(_ reading: FilterReading, now: Double) {
    guard reading.isFresh(at: now) else { return }
    if let last = readings.last {
      guard reading.at > last.at else { return }
      if reading.requested != last.requested || reading.source != last.source
        || reading.otherOutput != last.otherOutput
      {
        readings.removeAll(keepingCapacity: true)
      }
    }
    readings.removeAll { now - $0.at > Self.duration }
    // Bound storage even for a client sending timestamps much closer together
    // than the normal five readings per second.
    if readings.count >= 320 { readings.removeFirst() }
    readings.append(reading)
  }

  func measured(at now: Double) -> [FilterReading] {
    readings.filter { $0.state.isMeasured && now - $0.at <= Self.duration }
  }
}

struct GraphButton: View {
  static let windowID = "mic-reduction"
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    Button("Open graph", systemImage: "chart.xyaxis.line") {
      openWindow(id: Self.windowID)
    }
    .help("Open the microphone reduction graph in a separate window.")
    .accessibilityIdentifier("openFilterGraph")
  }
}

struct FilterGraphWindow: View {
  @ObservedObject var model: Coordinator
  var body: some View {
    FilterGraph(
      levels: model.levels, apps: model.report.apps,
      enabled: model.running && model.choice.apps)
  }
}

struct FilterGraph: View {
  @ObservedObject var levels: FilterLevels
  let apps: [PlaybackApp]
  let enabled: Bool
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label("Microphone reduction", systemImage: "chart.xyaxis.line")
            .font(.title3.weight(.semibold))
          Spacer()
          Text("Last 30 seconds").foregroundStyle(.secondary)
        }
        if let message = levels.message(enabled: enabled) {
          ContentUnavailableView(
            "No live readings", systemImage: "mic.slash",
            description: Text(message)
          )
          .frame(maxWidth: .infinity, minHeight: 210)
        } else {
          ForEach(apps) { app in
            if let reading = levels.readings[app.id] {
              ReductionPlot(
                name: app.name, history: levels.history[app.id] ?? FilterHistory(),
                reading: reading)
            }
          }
        }
        Text("Only the app’s microphone reading changes. Your calls and recordings stay the same.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
    }
    .frame(minWidth: 380, minHeight: 290)
    .background(Color(red: 0.106, green: 0.075, blue: 0.075))
    .preferredColorScheme(.dark)
  }
}

private struct ReductionPlot: View {
  let name: String
  let history: FilterHistory
  let reading: FilterReading
  private let playback = Color.mint
  private let noise = Color(red: 1, green: 0.72, blue: 0.39)

  private func measure(_ title: String, _ amount: Double, _ color: Color) -> some View {
    HStack(spacing: 5) {
      Circle().fill(color).frame(width: 8, height: 8)
      Text(title)
      Text(String(format: "%.1f dB", amount)).monospacedDigit().foregroundStyle(color)
    }.font(.callout).fixedSize()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Text(name).font(.headline)
        Spacer()
        if let input = reading.input, let output = reading.output {
          Text(String(format: "%.1f dB less", max(0, input - output)))
            .font(.title2.weight(.medium)).monospacedDigit()
        }
      }
      Text(LiveFilter.status(reading.state) + " · " + reading.source.label)
        .foregroundStyle(.secondary)
      if let removed = reading.playbackReduction, let steady = reading.noiseReduction {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 18) {
            measure("Playback", removed, playback)
            measure("Steady noise", steady, noise)
          }
          VStack(alignment: .leading) {
            measure("Playback", removed, playback)
            measure("Steady noise", steady, noise)
          }
        }
      }
      let points = history.measured(at: reading.at)
      // Each column covers a single measured interval. Gaps are missing
      // readings, not zero reduction or interpolated audio. — GPT-6.3 Astra
      Chart(points, id: \.at) { point in
        let seconds = point.at - reading.at
        let first = point.playbackReduction ?? 0
        let second = point.noiseReduction ?? 0
        RectangleMark(
          xStart: .value("Start", seconds - FilterReading.interval),
          xEnd: .value("End", seconds), yStart: .value("Base", 0.0),
          yEnd: .value("Playback", first)
        )
        .foregroundStyle(playback)
        RectangleMark(
          xStart: .value("Start", seconds - FilterReading.interval),
          xEnd: .value("End", seconds), yStart: .value("Playback", first),
          yEnd: .value("Total", first + second)
        )
        .foregroundStyle(noise)
        if first + second == 0 {
          PointMark(x: .value("Time", seconds), y: .value("Reduction", 0.0))
            .symbolSize(15).foregroundStyle(Color.white.opacity(0.8))
        }
      }
      .chartXScale(domain: -FilterHistory.duration...0)
      .chartYScale(
        domain:
          0...max(
            12,
            ceil(
              (points.map {
                ($0.playbackReduction ?? 0) + ($0.noiseReduction ?? 0)
              }.max() ?? 0) / 6) * 6)
      )
      .chartXAxis {
        AxisMarks(values: [-30.0, -20.0, -10.0, 0.0]) { value in
          AxisGridLine()
          AxisValueLabel(anchor: value.as(Double.self) == 0 ? .topTrailing : .topLeading) {
            if let time = value.as(Double.self) {
              Text(time == 0 ? "Now" : "\(Int(time)) s")
            }
          }
        }
      }
      .chartYAxis {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
          AxisGridLine()
          AxisValueLabel { if let dB = value.as(Double.self) { Text("\(dB.formatted()) dB") } }
        }
      }
      .chartPlotStyle { $0.padding(.bottom, 3).clipped() }
      .frame(height: 175)
      if let input = reading.input, let output = reading.output {
        Text(String(format: "Microphone %.1f dBFS  →  After filtering %.1f dBFS", input, output))
          .monospacedDigit().font(.callout)
      }
      Text("Taller bars mean more sound removed. Dots at 0 dB mean nothing was removed.")
        .fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(.secondary)
    }
    .padding(14).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
  }
}
