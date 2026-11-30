#if DEBUG
import ActivityKit
import Foundation

/// Launch with `-demo` to plan King's Cross → Canary Wharf straight away (add
/// `-demoDetail` to open the best journey, `-demoGo` to start it too), for
/// checking screens without tapping.
enum Demo {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-demo")
    static let opensDetail = ProcessInfo.processInfo.arguments.contains("-demoDetail") || startsTrip
    static let startsTrip = ProcessInfo.processInfo.arguments.contains("-demoGo")
    /// `-demoLeg 2` starts Go at that step (0-based), for shooting a ride, a change or the last leg.
    static let startLeg: Int? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoLeg"), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
    }()
    /// `-demoHeading` points the phone north-east, for the beam on your dot.
    static let heading: Double? = ProcessInfo.processInfo.arguments.contains("-demoHeading") ? 50 : nil
    /// `-demoNotices` adds two more TfL notices to every search, for the busiest routes page.
    static let addsNotices = ProcessInfo.processInfo.arguments.contains("-demoNotices")
    static let notices = [
        ServiceNotice(title: "Severe delays on the Elizabeth line", detail: "Severe delays between Paddington and Abbey Wood while we fix a signal failure.",
                      severity: .delays, source: .tfl, leg: UUID()),
        ServiceNotice(title: "Canary Wharf part closed (Jubilee line)", detail: "The westbound platform is closed. Use the eastbound platform and change at North Greenwich.",
                      severity: .closed, source: .tfl, leg: UUID()),
    ]
    /// `-demoReplan offer|wait|early`: opens Go on a canned trip, early onto the Bakerloo, with
    /// canned boards and a canned planner answer and no network at all (`ReplanDemo`).
    static let replan: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demoReplan"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    /// No searches, boards, nearby departures or buses: the canned trip carries its own boards.
    static var offline: Bool { replan != nil }
    static let origin = JourneyQuery.londonExample.origin
    static let destination = JourneyQuery.londonExample.destination

    /// `-demoNextTrain`: the next Central line trains from Stratford to Gants Hill on the Lock
    /// Screen, canned (one late, one cancelled), without the alerts server. `-demoTrouble` adds
    /// trouble on the way as the server says it. A tap opens Stratford's live board.
    static let showsNextTrain = ProcessInfo.processInfo.arguments.contains("-demoNextTrain")
    /// `-demoCards`: the next-train Live Activity's cards as the Lock Screen and Dynamic Island
    /// draw them, with canned trains, in place of the app (`LiveActivityGallery`).
    static let showsCards = ProcessInfo.processInfo.arguments.contains("-demoCards")

    @MainActor static func startNextTrain(now: Date = .now) async {
        func departure(_ minutes: Double, to headsign: String, platform: String = "3", late: Double = 0, cancelled: Bool = false) -> Departure {
            let scheduled = now.addingTimeInterval(minutes * 60)
            return Departure(id: "demo-\(minutes)", line: "Central", mode: .tube, lineColor: LineColors.color(line: "Central", mode: .tube),
                             headsign: headsign, stopName: "Stratford", stopCoordinate: Coordinate(latitude: 51.5416, longitude: -0.0042),
                             scheduled: scheduled, expected: scheduled.addingTimeInterval(late * 60), isRealtime: true, isCancelled: cancelled,
                             platform: platform)
        }
        let departures = [departure(2.9, to: "Hainault via Newbury Park"), departure(6.9, to: "Woodford via Hainault", late: 2),
                          departure(10.9, to: "Hainault via Newbury Park", cancelled: true), departure(13.9, to: "Hainault via Newbury Park")]
        let follow = NextTrainAttributes.Follow(line: .init(id: "central", name: "Central line"), mode: "tube",
                                                from: .init(id: "940GZZLUSTD", name: "Stratford"), to: .init(id: "940GZZLUGTH", name: "Gants Hill"))
        NextTrains.shared.start(NextTrains.Request(key: "demo", line: "Central", mode: .tube, color: departures[0].lineColor, stop: "Stratford",
                                                   towards: "Gants Hill", follow: follow, departures: departures, refresh: nil))
        guard ProcessInfo.processInfo.arguments.contains("-demoTrouble") else { return }
        var state = NextTrains.state(departures, live: true, now: now)
        state.notice = "Severe delays"
        state.trouble = .init(severity: "delays", from: "Leytonstone", to: "Hainault", cause: "Train cancellations", span: [0.4, 1])
        for activity in Activity<NextTrainAttributes>.activities {
            nonisolated(unsafe) let activity = activity
            await activity.update(ActivityContent(state: state, staleDate: state.staleDate(after: now)))
        }
    }
}
#endif
