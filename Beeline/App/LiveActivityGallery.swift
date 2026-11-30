#if DEBUG
import SwiftUI

/// The next-train Live Activity's cards, drawn by the same views the widget extension uses, with
/// canned trains: for checking the design where a simulator can't show Live Activities.
/// Launch with `-demoCards`.
struct LiveActivityGallery: View {
    private let now = Date.now

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                caption("Lock Screen · on its way")
                card(central(), state(central: true))
                caption("Lock Screen · trouble on the line")
                card(central(), state(central: true, trouble: true))
                caption("Lock Screen · Elizabeth line, late and cancelled")
                card(elizabeth(), state(central: false))
                caption("Lock Screen · no signal for a while")
                card(central(), state(central: true, updatedAgo: 20 * 60), isStale: true)
                caption("Dynamic Island")
                island(central(), state(central: true, trouble: true))
                compact(central(), state(central: true))
                caption("A tap on any of them opens the station's board in Beeline.")
            }
            .padding(16)
        }
        .background(LinearGradient(colors: [Color(red: 0.12, green: 0.16, blue: 0.3), Color(red: 0.05, green: 0.25, blue: 0.3)],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.8)).padding(.top, 6)
    }

    private func card(_ attributes: NextTrainAttributes, _ state: NextTrainAttributes.ContentState, isStale: Bool = false) -> some View {
        NextTrainLockScreen(attributes: attributes, state: state, isStale: isStale)
            .background(Palette.background, in: .rect(cornerRadius: 24))
    }

    /// As the Dynamic Island draws it when pressed: the station and the countdown either side of
    /// the camera, the trains under it.
    private func island(_ attributes: NextTrainAttributes, _ state: NextTrainAttributes.ContentState) -> some View {
        let trains = state.upcoming(at: now)
        let next = trains.first { !$0.cancelled }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    NextTrainLineDot(attributes: attributes, size: 24)
                    Text(attributes.stop).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                Spacer()
                if let next { TrainCountdown(train: next).font(.title3.weight(.bold)) }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(trains.prefix(3).enumerated()), id: \.offset) { _, train in
                    NextTrainRow(train: train, attributes: attributes, now: now, isNext: false, compact: true)
                }
                if let trouble = state.troubleLine {
                    TrainTroubleLine(text: trouble, color: state.trouble.map(Palette.trouble) ?? Palette.warning, lines: 1)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(.black, in: .rect(cornerRadius: 44))
    }

    private func compact(_ attributes: NextTrainAttributes, _ state: NextTrainAttributes.ContentState) -> some View {
        let next = state.upcoming(at: now).first { !$0.cancelled }
        return HStack {
            NextTrainLineDot(attributes: attributes, size: 22)
            Spacer()
            if let next { TrainCountdown(train: next).font(.footnote.weight(.semibold)).foregroundStyle(.white) }
        }
        .padding(.horizontal, 10)
        .frame(width: 250, height: 37)
        .background(.black, in: .capsule)
        .frame(maxWidth: .infinity)
    }

    private func central() -> NextTrainAttributes {
        NextTrainAttributes(key: "alert:demo", line: "Central", symbol: LegMode.tube.symbol, color: "E32017", stop: "Stratford", towards: "Gants Hill",
                            follow: .init(line: .init(id: "central", name: "Central line"), mode: "tube",
                                          from: .init(id: "940GZZLUSTD", name: "Stratford"), to: .init(id: "940GZZLUGTH", name: "Gants Hill")),
                            ends: now.addingTimeInterval(3600).timeIntervalSince1970)
    }

    private func elizabeth() -> NextTrainAttributes {
        NextTrainAttributes(key: "alert:demo2", line: "Elizabeth", symbol: LegMode.elizabeth.symbol, color: "6950A1", stop: "Paddington", towards: "Stratford",
                            follow: nil, ends: now.addingTimeInterval(3600).timeIntervalSince1970)
    }

    private func state(central: Bool, trouble: Bool = false, updatedAgo: TimeInterval = 20) -> NextTrainAttributes.ContentState {
        typealias Train = NextTrainAttributes.ContentState.Train
        let at = { (minutes: Double) in now.addingTimeInterval(minutes * 60).timeIntervalSince1970.rounded() }
        let trains: [Train] = central
            ? [Train(at: at(2.9), cancelled: false, to: "Hainault via Newbury Park", platform: "3"),
               Train(at: at(6.9), cancelled: false, to: "Woodford via Hainault", platform: "3"),
               Train(at: at(10.9), cancelled: false, to: "Hainault via Newbury Park", platform: "3")]
            : [Train(at: at(4.4), cancelled: false, late: 3, to: "Shenfield", platform: "B"),
               Train(at: at(8.4), cancelled: true, to: "Abbey Wood", platform: "B"),
               Train(at: at(11.4), cancelled: false, to: "Shenfield", platform: "B")]
        return .init(trains: trains, notice: trouble ? "Severe delays" : nil,
                     trouble: trouble ? .init(severity: "delays", from: "Leytonstone", to: "Hainault", cause: "Train cancellations", span: [0.4, 1]) : nil,
                     updated: now.timeIntervalSince1970 - updatedAgo, live: true)
    }
}
#endif
