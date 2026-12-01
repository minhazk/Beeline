import SwiftUI

/// The next-train Live Activity's Lock Screen card and its parts, drawn by the widget extension
/// (`NextTrainLiveActivity`) and, in debug builds, by the app's preview of it (`Demo`).

struct NextTrainLockScreen: View {
    var attributes: NextTrainAttributes
    var state: NextTrainAttributes.ContentState
    var isStale: Bool

    var body: some View {
        let now = Date.now
        let trains = state.upcoming(at: now)
        let next = trains.first { !$0.cancelled }
        let outdated = isStale || state.hasOutdatedPredictions(at: now)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                NextTrainLinePill(attributes: attributes)
                Text(attributes.towards.map { "\(attributes.stop) → \($0)" } ?? attributes.stop)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                TrainFreshness(state: state, isStale: outdated)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(attributes.towards.map { "\(attributes.line) from \(attributes.stop) to \($0)" } ?? "\(attributes.line) from \(attributes.stop)")
            if trains.isEmpty {
                Text(outdated ? "Open Beeline for the latest trains" : "No trains for now")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondaryLabel)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(trains.enumerated()), id: \.offset) { _, train in
                        NextTrainRow(train: train, attributes: attributes, now: now, isNext: train == next, compact: false)
                    }
                }
            }
            if let trouble = state.troubleLine {
                TrainTroubleLine(text: trouble, color: state.trouble.map(Palette.trouble) ?? Palette.warning, lines: 2)
            }
        }
        .foregroundStyle(Palette.label)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

/// One train, as a line of the platform's board: where it's going and from which platform, when
/// it leaves, and how long until then. The next one counts down to the second.
struct NextTrainRow: View {
    var train: NextTrainAttributes.ContentState.Train
    var attributes: NextTrainAttributes
    var now: Date
    var isNext: Bool
    /// The Dynamic Island's narrower rows: no clock time.
    var compact: Bool
    @ScaledMetric(relativeTo: .body) private var countdownWidth = 52.0

    var body: some View {
        let color = Palette.line(attributes.color) ?? Palette.accent
        let warn = train.cancelled || train.late != nil
        HStack(spacing: 7) {
            Capsule()
                .fill(train.cancelled ? Palette.hairline : color)
                .frame(width: 4, height: isNext ? 15 : 12)
            Text(train.to ?? attributes.towards ?? "Train")
                .font(isNext ? .callout.weight(.semibold) : .subheadline)
                .foregroundStyle(train.cancelled ? Palette.secondaryLabel : Palette.label)
                .strikethrough(train.cancelled)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let platform = train.platform {
                Text("Plat \(platform)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Palette.secondaryLabel)
                    .lineLimit(1)
                    .fixedSize()
            }
            if !compact {
                Text(train.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(warn ? Palette.warning : Palette.secondaryLabel)
                    .fixedSize()
            }
            Group {
                if train.cancelled {
                    Text("Cancelled").fixedSize()
                } else if isNext {
                    TrainCountdown(train: train)
                        .frame(width: countdownWidth, alignment: .trailing)
                } else {
                    Text(train.minutes(at: now)).fixedSize()
                }
            }
            .font(isNext ? .body.weight(.bold) : .subheadline.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(warn ? Palette.warning : Palette.label)
            .frame(minWidth: countdownWidth, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        let time = train.date.formatted(date: .omitted, time: .shortened)
        var parts = ["\(train.to ?? "Train") at \(time)"]
        if let platform = train.platform { parts.append("platform \(platform)") }
        if train.cancelled { parts.append("cancelled") } else if let late = train.late { parts.append("\(late) minutes late") }
        return parts.joined(separator: ", ")
    }
}

/// Time to go, counting down by itself ("4:52") and holding at 0:00; "Due" once it's under half
/// a minute when drawn. SwiftUI's self-updating minutes only come as "13 minutes".
struct TrainCountdown: View {
    var train: NextTrainAttributes.ContentState.Train

    var body: some View {
        let now = Date.now
        if train.date.timeIntervalSince(now) < 30 {
            Text("Due")
        } else {
            Text(timerInterval: now...train.date, countsDown: true, showsHours: false)
                .monospacedDigit()
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Live times get a green dot; times the phone hasn't heard about for a while say how old they are.
struct TrainFreshness: View {
    var state: NextTrainAttributes.ContentState
    var isStale: Bool

    var body: some View {
        let updated = Date(timeIntervalSince1970: state.updated)
        if isStale {
            Label {
                Text(updated, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)).monospacedDigit()
            } icon: {
                Image(systemName: "clock")
            }
            .font(.caption)
            .foregroundStyle(Palette.secondaryLabel)
            .fixedSize()
            .accessibilityLabel("Times from \(updated.formatted(date: .omitted, time: .shortened))")
        } else if state.live {
            HStack(spacing: 4) {
                Circle().fill(Palette.live).frame(width: 7, height: 7)
                Text("Live").font(.caption2.weight(.semibold)).foregroundStyle(Palette.secondaryLabel)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Live times")
        }
    }
}

/// Trouble on the way, in a line: how bad, where, and why.
struct TrainTroubleLine: View {
    var text: String
    var color: Color
    var lines: Int

    var body: some View {
        Label {
            Text(text).lineLimit(lines)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The line as the app's pills show it: the mode and its short name on the line's colour.
struct NextTrainLinePill: View {
    var attributes: NextTrainAttributes

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: attributes.symbol).imageScale(.small)
            Text(attributes.line).lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Palette.isPale(attributes.color) ? Color.black : .white)
        .padding(.horizontal, 6)
        .frame(minHeight: 20)
        .background(Palette.line(attributes.color) ?? Palette.accent, in: .rect(cornerRadius: 6))
        .fixedSize()
    }
}

/// The mode in a circle of the line's colour, where there's only room for that.
struct NextTrainLineDot: View {
    var attributes: NextTrainAttributes
    var size: CGFloat

    var body: some View {
        Image(systemName: attributes.symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(Palette.isPale(attributes.color) ? Color.black : .white)
            .frame(width: size, height: size)
            .background(Palette.line(attributes.color) ?? Palette.accent, in: .circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 1))
    }
}
