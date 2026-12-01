import SwiftUI

/// One station's trains on one line, as the boards there say them: yours first (the ones that call
/// where you get off), then every platform's own board. Lit amber on black like the real thing,
/// counting down by itself and asking TfL again every 20 seconds. Opened by a tap on the
/// next-train Live Activity.
struct TrainBoardView: View {
    var link: TrainBoardLink
    var appKey: String?

    @Environment(\.dismiss) private var dismiss
    @State private var board: TrainBoard?
    @State private var status: TrainBoardProvider.Status?
    @State private var fullBoard = false
    @State private var failed = false

    static let amber = Color(red: 1, green: 0.71, blue: 0.1)
    static let ink = Color(red: 0.05, green: 0.05, blue: 0.06)

    private var follow: NextTrainAttributes.Follow { link.alertID.map { AlertStore.shared.currentFollow(link.follow, for: "alert:\($0)") } ?? link.follow }
    private var lineColor: Color { RGB(hex: link.color).map(Color.init) ?? Theme.tint }
    private var departureBoard: Bool { TrainBoardProvider.usesDepartureBoard(follow.mode) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    Picker("Departures", selection: $fullBoard) {
                        Text("My trains").tag(false)
                        Text("Full board").tag(true)
                    }.pickerStyle(.segmented)
                    if let status { LineStatusBanner(status: status) }
                    content
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .refreshable { await load() }
            .background(Color.black.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }.tint(.white)
                }
                ToolbarItem(placement: .principal) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(context.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
                            .font(.system(.headline, design: .monospaced).weight(.semibold))
                            .foregroundStyle(Self.amber)
                            .accessibilityLabel("Now \(context.date.formatted(date: .omitted, time: .shortened))")
                    }
                }
            }
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .task(id: link) {
            // Again every 20 seconds while it's open, as the boards themselves do.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func load() async {
        let follow = follow
        async let status = TrainBoardProvider.status(follow.line.id, appKey: appKey)
        do {
            let latest = try await TrainBoardProvider.load(follow, appKey: appKey)
            guard !Task.isCancelled, latest.updated >= (board?.updated ?? .distantPast) else { return }
            board = latest
            failed = false
            await NextTrains.shared.updateFromBoard(latest, link: link, destination: follow.destination)
        } catch {
            failed = true
        }
        self.status = await status
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(link.line)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle((RGB(hex: link.color)?.luminance ?? 0) > 0.6 ? .black : .white)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 24)
                    .background(lineColor, in: .rect(cornerRadius: 6))
                if let board {
                    Text("Updated \(board.updated, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(follow.from.name)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.white)
            Text("Trains to \(follow.to.name)")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        if let board {
            TimelineView(.periodic(from: .now, by: 10)) { context in
                VStack(alignment: .leading, spacing: 18) {
                    let yours = board.matching(follow.destination).filter { $0.expected > context.date.addingTimeInterval(-30) }
                    if !fullBoard {
                        Section {
                            if yours.isEmpty {
                                AmberPanel { AmberMessage(text: follow.destination.map { "No \($0) trains for now" } ?? "No trains to \(follow.to.name) for now") }
                            } else {
                                AmberPanel {
                                    ForEach(Array(yours.prefix(6).enumerated()), id: \.element.id) { index, train in
                                        AmberRow(index: index + 1, train: train, now: context.date, departureBoard: departureBoard, showsPlatform: true, isYours: true)
                                    }
                                }
                            }
                        } header: {
                            AmberTitle(text: follow.destination ?? "To \(follow.to.name)")
                        }
                    } else {
                        ForEach(board.platforms, id: \.name) { platform in
                            let trains = platform.trains.filter { $0.expected > context.date.addingTimeInterval(-30) }
                            if !trains.isEmpty {
                                Section {
                                    AmberPanel {
                                        ForEach(Array(trains.prefix(5).enumerated()), id: \.element.id) { index, train in
                                            AmberRow(index: index + 1, train: train, now: context.date, departureBoard: departureBoard, showsPlatform: false,
                                                     isYours: train.callsThere == true)
                                        }
                                    }
                                } header: {
                                    AmberTitle(text: platform.name.isEmpty ? "Platform not known yet" : platform.name)
                                }
                            }
                        }
                    }
                    Text("Trains in amber go to \(follow.to.name). Times from TfL.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } else if failed {
            AmberPanel { AmberMessage(text: "Couldn't get the trains from TfL. Pull down to try again.") }
        } else {
            AmberPanel {
                HStack(spacing: 10) {
                    ProgressView().tint(Self.amber)
                    Text("Asking TfL…").font(.system(.body, design: .monospaced)).foregroundStyle(Self.amber)
                }
                .frame(maxWidth: .infinity, minHeight: 60)
            }
        }
    }
}

/// One line of a platform's board: its place in the queue, where it's going, and how soon. The
/// Elizabeth line's and the Overground's boards lead with the time and say whether it's on time.
private struct AmberRow: View {
    var index: Int
    var train: TrainBoard.Train
    var now: Date
    var departureBoard: Bool
    var showsPlatform: Bool
    var isYours: Bool

    var body: some View {
        let color = isYours ? TrainBoardView.amber : TrainBoardView.amber.opacity(0.45)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if departureBoard {
                    Text(train.scheduled ?? train.expected, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                        .strikethrough(train.cancelled)
                } else {
                    Text("\(index)")
                        .frame(minWidth: 16, alignment: .leading)
                }
                Text(train.destination)
                    .lineLimit(1)
                    .strikethrough(train.cancelled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(when)
                    .foregroundStyle(train.cancelled || train.late != nil ? Color.orange : color)
                    .fixedSize()
            }
            .font(.system(.callout, design: .monospaced).weight(.semibold))
            .foregroundStyle(color)
            let details = detail
            if !details.isEmpty {
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, departureBoard ? 0 : 26)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// "2 min" on the Tube's boards; "On time", "Exp 18:47", "Cancelled" on the others.
    private var when: String {
        if train.cancelled { return "Cancelled" }
        let minutes = Int(train.expected.timeIntervalSince(now) / 60)
        let countdown = minutes < 1 ? "Due" : "\(minutes) min"
        guard departureBoard else { return countdown }
        if let late = train.late { return "Exp \(train.expected.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))) +\(late)" }
        return countdown
    }

    private var detail: String {
        var parts: [String] = []
        if showsPlatform, let platform = train.platform { parts.append("Platform \(platform)") }
        if let location = train.location { parts.append(location) }
        if departureBoard, !train.cancelled, train.late == nil { parts.append("On time") }
        return parts.joined(separator: " · ")
    }

    private var spoken: String {
        var parts = [train.destination]
        if train.cancelled { parts.append("cancelled") } else { parts.append(when == "Due" ? "due now" : "in \(when)") }
        if let late = train.late { parts.append("\(late) minutes late") }
        if let platform = train.platform { parts.append("platform \(platform)") }
        if isYours { parts.append("goes to your stop") }
        return parts.joined(separator: ", ")
    }
}

private struct AmberPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TrainBoardView.ink, in: .rect(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12)))
    }
}

private struct AmberMessage: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.system(.body, design: .monospaced))
            .foregroundStyle(TrainBoardView.amber)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
    }
}

private struct AmberTitle: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

/// TfL's word on the line, when it isn't good service.
private struct LineStatusBanner: View {
    var status: TrainBoardProvider.Status

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(status.summary, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(status.severity <= 5 ? Color.red : Color.orange)
            if let reason = status.reason, !reason.isEmpty {
                Text(reason)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}
