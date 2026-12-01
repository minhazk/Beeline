import ActivityKit
import SwiftUI
import WidgetKit

/// The next trains from a station as its platform board says them: where each is going, from
/// which platform, when, and in how long, the first counting down by itself. Trouble on the way
/// is a line under the trains, never in their place. Pushes from the alerts server bring fresh
/// times each minute, and the stale date makes the phone draw it again as the first train leaves
/// if they stop (no signal underground). A tap opens the station's whole board in Beeline.
struct NextTrainLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NextTrainAttributes.self) { context in
            NextTrainLockScreen(attributes: context.attributes, state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Palette.background)
                .activitySystemActionForegroundColor(Palette.label)
                .widgetURL(context.attributes.boardURL)
        } dynamicIsland: { context in
            let attributes = context.attributes, state = context.state
            let now = Date.now
            let trains = state.upcoming(at: now)
            let next = trains.first { !$0.cancelled }
            let outdated = context.isStale || state.hasOutdatedPredictions(at: now)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        NextTrainLineDot(attributes: attributes, size: 24)
                        Text(attributes.stop).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let next {
                        TrainCountdown(train: next).font(.title3.weight(.bold)).padding(.trailing, 6)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if trains.isEmpty {
                            Text(outdated ? "Open Beeline for the latest trains" : "No trains for now")
                                .font(.subheadline).foregroundStyle(Palette.secondaryLabel)
                        } else {
                            ForEach(Array(trains.prefix(3).enumerated()), id: \.offset) { _, train in
                                NextTrainRow(train: train, attributes: attributes, now: now, isNext: false, compact: true)
                            }
                        }
                        if let trouble = state.troubleLine {
                            TrainTroubleLine(text: trouble, color: state.trouble.map(Palette.trouble) ?? Palette.warning, lines: 1)
                        }
                    }
                    .padding(.horizontal, 8)
                }
            } compactLeading: {
                NextTrainLineDot(attributes: attributes, size: 22).accessibilityLabel("\(attributes.line) from \(attributes.stop)")
            } compactTrailing: {
                if let next {
                    TrainCountdown(train: next)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(state.notice == nil ? Palette.label : state.trouble.map(Palette.trouble) ?? Palette.warning)
                        .frame(maxWidth: 54)
                } else {
                    Image(systemName: "moon.zzz.fill").foregroundStyle(Palette.secondaryLabel)
                }
            } minimal: {
                NextTrainLineDot(attributes: attributes, size: 22).accessibilityLabel("\(attributes.line) from \(attributes.stop)")
            }
            .keylineTint(Palette.line(attributes.color) ?? Palette.accent)
            .widgetURL(attributes.boardURL)
        }
    }
}
