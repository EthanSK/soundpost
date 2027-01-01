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
  private var zoom = WindowZoom()
  var body: some View {
    let scale = zoom.scale
    ScrollView {
      ZoomLayout(scale: scale) {
        FilterGraph(levels: model.levels, context: FilterContext(model), sections: model.sections)
          .padding(14).scaleEffect(scale, anchor: .topLeading)
      }
    }
    .simultaneousGesture(zoom.gesture)
    .frame(minWidth: 380, minHeight: 290)
    .background(Color(red: 0.106, green: 0.075, blue: 0.075))
    .preferredColorScheme(.dark)
  }
}

private struct FilterGraph: View {
  @ObservedObject var levels: FilterLevels
  let context: FilterContext
  let sections: SettingsSections

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ViewThatFits(in: .horizontal) {
        HStack {
          Label("Microphone reduction", systemImage: "chart.xyaxis.line").fixedSize()
          Spacer()
          Text("Last 30 seconds").font(.callout).foregroundStyle(.secondary).fixedSize()
        }
        VStack(alignment: .leading) {
          Text("Microphone reduction")
          Text("Last 30 seconds").font(.callout).foregroundStyle(.secondary)
        }
      }.font(.title3.weight(.semibold))
      if let notice = context.notice(levels) {
        FilterNoticeView(notice: notice, sections: sections)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(16).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
      } else {
        ForEach(context.apps.filter(\.canReportFilter)) { app in
          if let reading = levels.readings[app.id] {
            ReductionPlot(
              name: app.name, history: levels.history[app.id] ?? FilterHistory(),
              reading: reading)
          }
        }
      }
      Text(FilterStyle.scope)
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct ReductionPlot: View {
  let name: String
  let history: FilterHistory
  let reading: FilterReading

  var body: some View {
    let points = history.measured(at: reading.at)
    let peak = points.compactMap(\.totalReduction).max() ?? 0
    VStack(alignment: .leading, spacing: 8) {
      FilterSummary(name: name, reading: reading, showHistoryKey: !points.isEmpty)
      if !points.isEmpty {
        Text("Most removed · \(FilterReading.amount(peak))")
          .monospacedDigit().font(.caption).foregroundStyle(.secondary)
        FilterTimeline(points: points, end: reading.at, kind: .removed)
          .frame(height: 145)
          .accessibilityLabel("Sound removed over the last 30 seconds")
          .accessibilityValue("Most removed, \(FilterReading.amount(peak))")
        Text("Taller bars mean more removed. Dots mean nothing removed. Gaps mean no reading.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
        Text("What got through").font(.headline)
        if let input = reading.input, let output = reading.output {
          Text(String(format: "Mic %.1f dBFS  →  After filtering %.1f dBFS", input, output))
            .monospacedDigit().font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        FilterTimeline(points: points, end: reading.at, kind: .levels)
          .frame(height: 97)
          .accessibilityLabel("Microphone level before and after filtering")
          .accessibilityValue(
            String(
              format: "Highest level after filtering, %.1f dBFS",
              points.compactMap(\.output).max() ?? 0))
        Text("White shows the mic level. Grey shows what’s left. Each app decides when to react.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      FilterSource(reading: reading)
    }
    .padding(12).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
  }
}

// Use the same time scale for “what it’s reducing it by” and what got
// through. One column per measured interval, never a line across a gap.
// These are levels before the app decides to light up. — GPT-6.3 Astra
struct FilterTimeline: View {
  enum Kind { case removed, levels }
  let points: [FilterReading]
  let end: Double
  let kind: Kind

  private var bounds: ClosedRange<Double> {
    switch kind {
    case .removed:
      return 0...max(30, ceil((points.compactMap(\.totalReduction).max() ?? 0) / 10) * 10)
    case .levels:
      let low = min(-72, floor((points.compactMap(\.output).min() ?? 0) / 12) * 12)
      let high = max(0, ceil((points.compactMap(\.input).max() ?? 0) / 12) * 12)
      return low...high
    }
  }

  var body: some View {
    GeometryReader { size in
      timeline(ticks: size.size.width < 225 ? [-30, 0] : [-30, -15, 0])
    }
  }

  // One vector per colour instead of hundreds of SwiftUI marks each tick.
  // Keep real time gaps, including zero-reduction dots. — GPT-6.3 Astra
  struct Column {
    let start, finish, base, height, top: Double
  }

  func columns(base: Double) -> [Column] {
    points.compactMap { point in
      let finish = point.at - end
      let start = finish - FilterReading.interval
      switch kind {
      case .removed:
        guard let speaker = point.playbackReduction, let noise = point.noiseReduction else {
          return nil
        }
        return Column(start: start, finish: finish, base: 0, height: speaker, top: speaker + noise)
      case .levels:
        guard let input = point.input, let output = point.output else { return nil }
        return Column(start: start, finish: finish, base: base, height: output, top: input)
      }
    }
  }

  private func timeline(ticks: [Double]) -> some View {
    let range = bounds
    let data = columns(base: range.lowerBound)
    return Chart {
      if kind == .removed {
        RectanglePlot(
          data, xStart: .value("Start", \.start), xEnd: .value("End", \.finish),
          yStart: .value("Base", \.base), yEnd: .value("Speakers", \.height)
        ).foregroundStyle(FilterStyle.speaker)
        RectanglePlot(
          data, xStart: .value("Start", \.start), xEnd: .value("End", \.finish),
          yStart: .value("Speakers", \.height), yEnd: .value("Total", \.top)
        ).foregroundStyle(FilterStyle.noise)
        PointPlot(
          data.filter { $0.top == 0 }, x: .value("Time", \.finish), y: .value("Reduction", \.base)
        ).symbolSize(15).foregroundStyle(Color.white.opacity(0.8))
      } else {
        RectanglePlot(
          data, xStart: .value("Start", \.start), xEnd: .value("End", \.finish),
          yStart: .value("Base", \.base), yEnd: .value("After filtering", \.height)
        ).foregroundStyle(FilterStyle.remaining.opacity(0.8))
        RulePlot(
          data, xStart: .value("Start", \.start), xEnd: .value("End", \.finish),
          y: .value("Microphone", \.top)
        ).lineStyle(StrokeStyle(lineWidth: 2)).foregroundStyle(.white)
      }
    }
    .chartXScale(
      domain: -FilterHistory.duration...0, range: .plotDimension(startPadding: 2, endPadding: 2)
    )
    .chartYScale(domain: range)
    .chartXAxis {
      AxisMarks(values: ticks) { value in
        AxisGridLine()
        AxisValueLabel(
          anchor: value.as(Double.self) == 0
            ? .topTrailing : (value.as(Double.self) == -15 ? .top : .topLeading)
        ) {
          if let time = value.as(Double.self) {
            Text(time == 0 ? "Now" : "\(Int(time)) s")
          }
        }
      }
    }
    .chartYAxis {
      AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine()
        AxisValueLabel {
          if let dB = value.as(Double.self) {
            Text("\(Int(dB)) \(kind == .removed ? "dB" : "dBFS")")
              .frame(width: 54, alignment: .trailing)
          }
        }
      }
    }
    .chartPlotStyle { $0.padding(.vertical, 3).clipped() }
    .accessibilityElement(children: .ignore)
  }
}
