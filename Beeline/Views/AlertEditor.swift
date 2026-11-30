import SwiftUI

/// One alert: which lines, between where, on which days and at what times.
struct AlertEditor: View {
    @State var alert: RouteAlert
    var isNew: Bool

    @Environment(AlertStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var choosingTrains = false
    @State private var returnTrains = false
    @State private var addingLine = false
    @State private var showsOptions = false
    /// The alert as it opened, to tell whether it has been edited.
    @State private var original: RouteAlert?
    private var watch: StationWatch { .shared }

    /// Under a time: how its next trains come on the Lock Screen, a tap to change. None where TfL
    /// has no live times for where it boards.
    @ViewBuilder
    private func lockScreenTag(_ index: Int) -> some View {
        let window = alert.windows[index]
        if let station = alert.boardingStation(for: window) {
            let mode = alert.lockScreen(of: window)
            let start = RouteAlert.clock(window.start)
            Menu {
                Picker("Next trains on Lock Screen", selection: Binding { mode } set: { choice in
                    alert.setLockScreen(choice, at: index)
                    if choice == .station, !watch.canWatch, !watch.askedAlways { watch.requestAlways() }
                }) {
                    Label("When I get to \(station.name)", systemImage: "mappin").tag(RouteAlert.LockScreenStart.station)
                    Label("At \(start)", systemImage: "clock").tag(RouteAlert.LockScreenStart.time)
                    Label("Off", systemImage: "lock.slash").tag(RouteAlert.LockScreenStart.off)
                }
            } label: {
                let on = mode != .off
                HStack(spacing: 5) {
                    Image(systemName: mode == .station ? "mappin" : mode == .time ? "clock" : "lock.slash")
                    Text(mode == .station ? "Lock Screen at \(station.name)" : mode == .time ? "Lock Screen at \(start)" : "Lock Screen off")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(on ? Theme.tint : Color.secondary)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(on ? Theme.tint.opacity(0.15) : Color(uiColor: .tertiarySystemFill), in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(mode == .station ? "Next trains on Lock Screen when you get to \(station.name)" : mode == .time ? "Next trains on Lock Screen at \(start)" : "Next trains on Lock Screen off")
            .accessibilityHint("Changes how this time's next trains come on the Lock Screen")
        }
    }

    /// The usual sets of days, one tap each; any other set is tapped out on the days themselves.
    enum Days: String, CaseIterable, Identifiable {
        case weekdays = "Weekdays", everyDay = "Every day", weekends = "Weekends"
        var id: Self { self }
        var days: [Int] {
            switch self {
            case .weekdays: Array(1...5)
            case .everyDay: Array(1...7)
            case .weekends: [6, 7]
            }
        }
    }

    var body: some View {
        let saveProblem = store.saveProblem(for: alert)
        Form {
            if !isNew, let status = store.status[alert.id] { now(status) }

            // In the order you'd say it: which line, which days, what times, how much to hear.
            Section {
                if alert.segments.isEmpty {
                    Button {
                        addingLine = true
                    } label: {
                        Label("Choose a line", systemImage: "plus.circle.fill").font(.headline)
                    }
                } else {
                    ForEach(alert.segments) { segment in
                        HStack(spacing: 10) {
                            LinePill(mode: segment.legMode, line: segment.line.name, color: segment.color, compact: true)
                            Text(segment.stretch).lineLimit(2)
                        }
                    }
                    .onDelete { alert.segments.remove(atOffsets: $0) }
                    Button("Add another line", systemImage: "plus") { addingLine = true }
                        .disabled(alert.segments.count >= RouteAlert.maxSegments)
                    if alert.ends != nil {
                        Picker("Direction", selection: $alert.way) {
                            ForEach([RouteAlert.Direction.both, .out, .back], id: \.self) { Text(alert.label($0)).tag($0) }
                        }
                    }
                }
            } header: {
                Text("Route")
            }

            Section {
                HStack(spacing: 6) {
                    ForEach([1, 2, 3, 4, 5, 6, 7], id: \.self) { day in
                        let on = alert.days.contains(day)
                        Button {
                            if on { alert.days.removeAll { $0 == day } } else { alert.days.append(day) }
                            alert.days.sort()
                        } label: {
                            Text(Calendar.current.veryShortWeekdaySymbols[day % 7])
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(on ? Color.white : Theme.ink)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(on ? Theme.tint : Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 10))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Calendar.current.weekdaySymbols[day % 7])
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                FlowLayout(spacing: 8) {
                    ForEach(Days.allCases) { choice in
                        let on = Set(alert.days) == Set(choice.days)
                        Button {
                            alert.days = choice.days
                        } label: {
                            Text(choice.rawValue)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(on ? Theme.tint : Color.secondary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(on ? Theme.tint.opacity(0.15) : Color(uiColor: .tertiarySystemFill), in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            } header: {
                Text("Days")
            } footer: {
                if alert.days.isEmpty { Text("Choose at least one day.").foregroundStyle(Theme.warning) }
            }

            Section {
                // By position, so editing a time doesn't remake its row mid-edit.
                ForEach(alert.windows.indices, id: \.self) { index in
                    let from = DatePicker("From", selection: minutes(slot(index, \.start)), displayedComponents: .hourAndMinute).labelsHidden()
                    let to = DatePicker("To", selection: minutes(slot(index, \.end)), displayedComponents: .hourAndMinute).labelsHidden()
                    let times = HStack {
                        from
                        Text("to").foregroundStyle(.secondary)
                        to
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 8) {
                        if alert.ends != nil {
                            // The way beside the times when it fits, under them when it doesn't, and
                            // everything stacked at the largest text sizes.
                            ViewThatFits(in: .horizontal) {
                                HStack {
                                    times
                                    Spacer(minLength: 8)
                                    wayMenu(index)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    times
                                    wayMenu(index)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    from
                                    Text("to").foregroundStyle(.secondary)
                                    to
                                    wayMenu(index, wraps: true)
                                }
                            }
                        } else {
                            HStack {
                                times
                                Spacer(minLength: 0)
                            }
                        }
                        lockScreenTag(index)
                        let back = alert.way(of: alert.windows[index]) == .back
                        if let follow = (back ? alert.segments.last : alert.segments.first)?.trainFollow(back: back) {
                            Button {
                                returnTrains = back
                                choosingTrains = true
                            } label: {
                                HStack(spacing: 8) {
                                    Label("Trains", systemImage: "line.3.horizontal.decrease")
                                    Spacer(minLength: 4)
                                    Text(follow.destination ?? "All eligible trains").foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .font(.subheadline)
                                .frame(minHeight: 40)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Choose train destinations from " + follow.from.name)
                        }
                    }
                }
                .onDelete { alert.windows.remove(atOffsets: $0) }
                Button("Add a time", systemImage: "plus") {
                    let last = alert.windows.last?.end ?? 8 * 60
                    alert.windows.append(RouteAlert.TimeWindow(start: min(last + 60, 22 * 60), end: min(last + 180, 23 * 60 + 45)))
                }
                .disabled(alert.windows.count >= RouteAlert.maxWindows)
            } header: {
                Text("Times")
            } footer: {
                if alert.windows.isEmpty {
                    Text("Add a time you travel.").foregroundStyle(Theme.warning)
                } else if alert.startsWhenThere, !watch.canWatch {
                    Button(watch.askedAlways ? "Set Location to Always in Settings for station starts" : "Allow Location Always for station starts",
                           systemImage: "location.fill") { watch.requestAlways() }
                        .font(.footnote.weight(.semibold))
                }
            }

            Section {
                DisclosureGroup("More options", isExpanded: $showsOptions) {
                    TextField("Alert name", text: $alert.name, prompt: Text(alert.defaultName))
                    Toggle("Include minor delays", isOn: $alert.minorDelays)
                    LabeledContent("Planned works", value: "7 pm the day before")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let saveProblem, !isNew || !alert.segments.isEmpty || !alert.name.isEmpty {
                Label(saveProblem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            } else if !alert.segments.isEmpty, !store.isConfigured {
                Label("Saved locally · Push alerts off", systemImage: "bell.slash").foregroundStyle(.secondary)
            }

            if !isNew {
                Section {
                    Button("Delete alert", role: .destructive) {
                        store.delete(alert.id)
                        dismiss(or: isNew ? paneClose : nil)
                    }
                }
            }
        }
        .onAppear { if original == nil { original = alert } }
        // A page pushed inside a sheet, or an edit not yet saved.
        .keepsSheetWhenUnfolded(!isNew || (original.map { $0 != alert } ?? false))
        .navigationTitle(isNew ? "New alert" : alert.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isNew {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss(or: isNew ? paneClose : nil) } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark") {
                    if store.save(alert) { dismiss(or: isNew ? paneClose : nil) }
                }
                .disabled(saveProblem != nil)
            }
        }
        .paneSheet(isPresented: $choosingTrains, id: "alert-trains") {
            DestinationSettings(source: .draft($alert, back: returnTrains))
        }
        .paneSheet(isPresented: $addingLine, id: "line-picker") {
            LinePicker { segment in
                if alert.segments.count < RouteAlert.maxSegments, !alert.segments.contains(segment) { alert.segments.append(segment) }
            }
        }
    }

    /// A time's way: the alert's (shown quieter) until you pick one, which then stays as picked.
    private func wayMenu(_ index: Int, wraps: Bool = false) -> some View {
        let own = alert.windows.indices.contains(index) && alert.windows[index].direction != nil
        let current = alert.windows.indices.contains(index) ? alert.way(of: alert.windows[index]) : alert.way
        return Menu {
            Picker("Direction", selection: Binding {
                current
            } set: { choice in
                // Kept as chosen, even when it matches Which way now.
                guard alert.windows.indices.contains(index) else { return }
                alert.windows[index].direction = choice
            }) {
                ForEach([RouteAlert.Direction.both, .out, .back], id: \.self) { Text(alert.label($0)).tag($0) }
            }
            if own {
                Section {
                    Button("Use default direction") {
                        guard alert.windows.indices.contains(index) else { return }
                        alert.windows[index].direction = nil
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(alert.label(current)).lineLimit(wraps ? nil : 1).multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .fixedSize(horizontal: !wraps, vertical: true)
            .foregroundStyle(own ? AnyShapeStyle(Theme.tint) : AnyShapeStyle(.secondary))
        }
        .accessibilityLabel("Direction for this time")
        .accessibilityValue(alert.label(current))
    }

    @ViewBuilder private func now(_ status: AlertStatus.Entry) -> some View {
        Section("Now") {
            if status.issues.isEmpty {
                Label("Good service", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.live)
            }
            ForEach(status.issues) { AlertIssueRow(issue: $0) }
        }
        if !status.upcoming.isEmpty {
            Section("Planned, when you travel") {
                ForEach(status.upcoming) { AlertIssueRow(issue: $0, planned: true) }
            }
        } else if status.upcomingUnknown {
            Section("Planned, when you travel") {
                Label("Planned works couldn't be checked", systemImage: "calendar.badge.exclamationmark").foregroundStyle(.secondary)
            }
        }
    }

    /// A time's start or end, safe while a deleted row is still on screen.
    private func slot(_ index: Int, _ field: WritableKeyPath<RouteAlert.TimeWindow, Int>) -> Binding<Int> {
        Binding {
            alert.windows.indices.contains(index) ? alert.windows[index][keyPath: field] : 0
        } set: { value in
            guard alert.windows.indices.contains(index) else { return }
            alert.windows[index][keyPath: field] = value
        }
    }

    private func minutes(_ value: Binding<Int>) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: value.wrappedValue / 60, minute: value.wrappedValue % 60, second: 0, of: .now) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            value.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}

/// Choose a line, then where you get on and off.
struct LinePicker: View {
    var dismissesAfterPick = true
    var onPick: (RouteAlert.Segment) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var lines: [TfLLines.Line]?
    @State private var problem: String?
    @State private var search = ""

    private static let groups: [(String, String)] = [
        ("tube", "Underground"), ("elizabeth-line", "Elizabeth line"), ("overground", "Overground"),
        ("dlr", "DLR"), ("tram", "Tram"), ("national-rail", "National Rail"),
    ]

    var body: some View {
        NavigationStack {
            List {
                if let lines {
                    ForEach(Self.groups, id: \.0) { mode, title in
                        let shown = lines.filter { $0.mode == mode && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
                            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                        if !shown.isEmpty {
                            Section(title) {
                                ForEach(shown) { line in
                                    NavigationLink {
                                        StationPicker(line: line, from: nil) { segment in
                                            onPick(segment)
                                            if dismissesAfterPick { dismiss(or: paneClose) }
                                        }
                                    } label: {
                                        HStack(spacing: 10) {
                                            LinePill(mode: line.legMode, line: nil, color: LineColors.color(line: line.name, mode: line.legMode), compact: true)
                                                .frame(width: 32)
                                            Text(line.name)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if let problem {
                    LoadProblem(text: problem) { await load() }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .searchable(text: $search, prompt: "Line")
            .keepsSheetWhenUnfolded(!search.isEmpty)
            .navigationTitle("Choose a line")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss(or: paneClose) } } }
            .task { await load() }
        }
    }

    private func load() async {
        problem = nil
        do { lines = try await TfLLines.lines() } catch { problem = "Couldn't get TfL's lines." }
    }
}

/// Where you get on (or the whole line), then where you get off.
struct StationPicker: View {
    var line: TfLLines.Line
    /// Nil while choosing where you get on.
    var from: TfLLines.Station?
    var onPick: (RouteAlert.Segment) -> Void

    @State private var route: TfLLines.Route?
    @State private var problem: String?
    @State private var search = ""

    var body: some View {
        List {
            if let route {
                if from == nil, search.isEmpty {
                    Section {
                        Button {
                            onPick(route.segment(line, from: nil, to: nil))
                        } label: {
                            Label("Whole line", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        }
                    }
                }
                Section {
                    ForEach(route.stations.filter { $0 != from && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }) { station in
                        if let from {
                            Button(station.name) { onPick(route.segment(line, from: from, to: station)) }
                                .foregroundStyle(.primary)
                        } else {
                            NavigationLink(station.name) { StationPicker(line: line, from: station, onPick: onPick) }
                        }
                    }
                }
            } else if let problem {
                LoadProblem(text: problem) { await load() }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .searchable(text: $search, prompt: "Station")
        // Pushed inside the line picker.
        .keepsSheetWhenUnfolded(true)
        .navigationTitle(from == nil ? "Board at" : "Get off at")
        .navigationSubtitle(from.map { "\(line.name) · From \($0.name)" } ?? line.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        problem = nil
        do { route = try await TfLLines.route(line.id) } catch { problem = "Couldn't get the \(line.name)'s stations." }
    }
}

private struct LoadProblem: View {
    var text: String
    var retry: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).foregroundStyle(.secondary)
            Button("Try again") { Task { await retry() } }
        }
    }
}
