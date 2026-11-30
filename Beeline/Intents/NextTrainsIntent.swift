import AppIntents
import Foundation

/// "Show next trains" for Shortcuts: a saved line's next trains on the Lock Screen, live, from
/// where you get on. For automations ("When I arrive at Paddington", "When I leave work"), Siri,
/// or a button. Runs without opening Beeline. With the alerts server it starts there and is kept
/// up to date from there; without, Beeline starts it with TfL's times.
struct ShowNextTrainsIntent: LiveActivityIntent {
    static var title: LocalizedStringResource { "Show Next Trains" }
    static var description: IntentDescription {
        IntentDescription("Puts a saved line's next trains on the Lock Screen, live, from the station you get on at.")
    }

    @Parameter(title: "Saved line")
    var line: SavedLineEntity

    @Parameter(title: "Way", default: .automatic)
    var way: TrainWay

    static var parameterSummary: some ParameterSummary {
        Summary("Show next trains for \(\.$line) \(\.$way)")
    }

    init() {}

    init(line: SavedLineEntity, way: TrainWay = .automatic) {
        self.line = line
        self.way = way
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let alert = AlertStore.shared.alerts.first(where: { $0.id == line.id }) else {
            return .result(dialog: "That saved line isn't in Beeline any more.")
        }
        let asked = way.direction
        // The time on now that goes the way asked, as the server picks it; else a time going that way.
        let window = alert.activeWindows(at: .now).first { asked == nil || (alert.way(of: $0) == .back) == (asked == .back) }
        let chosen = window ?? RouteAlert.TimeWindow(start: 0, end: 1, direction: asked ?? .out)
        guard let stop = alert.boardingStation(for: chosen)?.name else {
            return .result(dialog: "TfL has no live times for \(alert.displayName) that way.")
        }
        switch await AlertStore.shared.startNextTrains(for: alert.id, way: asked, anyTime: true) {
        case .started:
            return .result(dialog: "Showing the next trains from \(stop).")
        case .notNow(let why):
            return .result(dialog: "\(why)")
        case .noServer:
            let ends = Date.now.addingTimeInterval(90 * 60)
            guard let request = await NextTrains.request(for: alert, window: chosen, ends: ends) else {
                return .result(dialog: "TfL has no live times for \(alert.displayName).")
            }
            NextTrains.shared.start(request)
            if let problem = NextTrains.shared.problem { return .result(dialog: "\(problem)") }
            return .result(dialog: "Showing the next trains from \(stop).")
        }
    }
}

/// Which way to show: the time on now's, or one asked for.
enum TrainWay: String, AppEnum {
    case automatic, out, back

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Way" }
    static var caseDisplayRepresentations: [TrainWay: DisplayRepresentation] {
        [.automatic: "for the time now", .out: "going out", .back: "coming back"]
    }

    var direction: RouteAlert.Direction? {
        switch self {
        case .automatic: nil
        case .out: .out
        case .back: .back
        }
    }
}

/// A saved line with stations on a line TfL has live times for, as Shortcuts lists it.
struct SavedLineEntity: AppEntity, Identifiable {
    var id: String
    var name: String
    var detail: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Saved line" }
    static var defaultQuery: SavedLineQuery { SavedLineQuery() }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(detail)") }

    init(_ alert: RouteAlert) {
        id = alert.id
        name = alert.displayName
        detail = alert.segments.map { $0.line.name }.uniqued().formatted(.list(type: .and))
    }
}

struct SavedLineQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SavedLineEntity] {
        await MainActor.run {
            AlertStore.shared.alerts.filter { identifiers.contains($0.id) && $0.canStartLiveActivity }.map(SavedLineEntity.init)
        }
    }

    func suggestedEntities() async throws -> [SavedLineEntity] {
        await MainActor.run { AlertStore.shared.alerts.filter(\.canStartLiveActivity).map(SavedLineEntity.init) }
    }
}

struct BeelineShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShowNextTrainsIntent(), phrases: ["Show next trains in \(.applicationName)", "Next trains in \(.applicationName)"],
                    shortTitle: "Next Trains", systemImageName: "tram.fill")
    }
}
