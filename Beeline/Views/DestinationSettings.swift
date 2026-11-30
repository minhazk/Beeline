import SwiftUI

/// Preferences belong to the stretch and boarding direction, so the return journey can follow a different terminus.
struct DestinationSettings: View {
    enum Source {
        case saved(String)
        case draft(Binding<RouteAlert>, back: Bool)
    }
    let source: Source
    @Environment(AlertStore.self) private var alerts
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @State private var back = false
    @State private var board: TrainBoard?
    @State private var terminals: [String] = []
    @State private var failed = false
    @State private var problem: String?
    @State private var boardLink: TrainBoardLink?

    private var alert: RouteAlert? {
        switch source {
        case .saved(let id): alerts.alerts.first { $0.id == id }
        case .draft(let binding, _): binding.wrappedValue
        }
    }
    private var savedID: String? {
        if case .saved(let id) = source { return id }
        return nil
    }

    private var editingBack: Bool {
        if case .draft(_, let direction) = source { return direction }
        return back
    }
    private var segment: RouteAlert.Segment? { editingBack ? alert?.segments.last : alert?.segments.first }
    private var follow: NextTrainAttributes.Follow? { segment?.trainFollow(back: editingBack) }

    var body: some View {
        NavigationStack {
            List {
                if let alert, let segment, let follow {
                    if case .saved = source, let out = alert.segments.first?.trainFollow(back: false), let inbound = alert.segments.last?.trainFollow(back: true) {
                        Picker("Boarding at", selection: $back) {
                            Text(out.from.name).tag(false)
                            Text(inbound.from.name).tag(true)
                        }.pickerStyle(.segmented)
                    }
                    Section("\(follow.from.name) → \(follow.to.name)") {
                        option("All eligible trains", value: nil, follow: follow)
                        let destinations = options(follow)
                        ForEach(destinations, id: \.self) { name in
                            let any = destinations.contains { $0.lowercased().hasPrefix(name.lowercased() + " via ") }
                            option(any ? "Any \(name) train" : name, value: name, follow: follow)
                        }
                    }
                    Section("Lock Screen preview") {
                        if let board {
                            let attr = NextTrainAttributes(key: "alert:\(alert.id)", line: LinePill.shortName(segment.line.name),
                                symbol: segment.legMode.symbol, color: segment.color?.hex, stop: follow.from.name, towards: follow.to.name,
                                follow: follow, ends: Date.now.addingTimeInterval(3600).timeIntervalSince1970)
                            NextTrainLockScreen(attributes: attr, state: TrainBoardProvider.state(board, keeping: nil, destination: follow.destination), isStale: false)
                                .listRowBackground(Palette.background).listRowInsets(EdgeInsets())
                        } else if failed {
                            Text("TfL departures are unavailable. Pull down to try again.").foregroundStyle(.secondary)
                        } else { ProgressView("Loading departures…") }
                    }
                    Button("Open station board") {
                        boardLink = TrainBoardLink(follow: follow, line: LinePill.shortName(segment.line.name), color: segment.color?.hex, alertID: savedID)
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("Train destinations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss(or: paneClose) } } }
            .fullScreenCover(item: $boardLink) { TrainBoardView(link: $0, appKey: settings.tflKey) }
            .task(id: editingBack) { await load() }
            .refreshable { await load() }
        }
        .onAppear {
            if case .saved = source, let alert, let initial = alert.homeTrainFollow {
                back = alert.segments.first?.trainFollow(back: false) != initial
            }
        }
    }

    private func option(_ title: String, value: String?, follow: NextTrainAttributes.Follow) -> some View {
        Button {
            guard var alert, !alert.segments.isEmpty else { return }
            let index = editingBack ? alert.segments.count - 1 : 0
            if editingBack { alert.segments[index].returnDestination = value } else { alert.segments[index].destination = value }
            switch source {
            case .draft(let binding, _):
                binding.wrappedValue = alert
            case .saved:
                problem = alerts.saveProblem(for: alert)
                if problem == nil { alerts.save(alert) }
            }
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if follow.destination == value { Image(systemName: "checkmark").bold() }
            }
        }.accessibilityAddTraits(follow.destination == value ? .isSelected : [])
    }

    private func options(_ follow: NextTrainAttributes.Follow) -> [String] {
        var names = Set(terminals + (board?.yours.map(\.destination) ?? []))
        if let saved = follow.destination { names.insert(saved) }
        for name in names {
            if let via = name.range(of: " via ", options: .caseInsensitive) { names.insert(String(name[..<via.lowerBound])) }
        }
        return names.filter { !$0.isEmpty && $0.utf16.count <= 60 && $0 != "Check front of train" }.sorted()
    }

    private func load() async {
        guard let follow else { return }
        board = nil
        failed = false
        terminals = []
        if let route = try? await TfLLines.route(follow.line.id) {
            guard !Task.isCancelled else { return }
            let from = Set(follow.from.id.components(separatedBy: "|")), to = Set(follow.to.id.components(separatedBy: "|"))
            var names = Set<String>()
            for path in route.sequences {
                guard let start = path.firstIndex(where: from.contains), let end = path.firstIndex(where: to.contains), start != end else { continue }
                let run = start < end ? Array(path[start...]) : Array(path[...start].reversed())
                if let last = run.last, let terminal = route.stations.first(where: { $0.ids.contains(last) }) {
                    names.insert(terminal.name)
                    if follow.line.id == "central", terminal.name == "Hainault", run.contains("940GZZLUNBP") {
                        names.insert("Hainault via Newbury Park")
                    }
                }
            }
            terminals = Array(names)
        }
        let result = try? await TrainBoardProvider.load(follow, appKey: settings.tflKey)
        guard !Task.isCancelled else { return }
        board = result
        failed = result == nil
    }
}
