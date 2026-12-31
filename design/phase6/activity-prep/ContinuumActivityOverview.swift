import SwiftUI

// Integrate as the existing renewal screen's overview. Keep its original
// action sections, confirmations, maintenance checks and history below it.
@available(iOS 17.0, *)
struct ContinuumActivityOverview: View {
    let readout: ActivityEngineReadout

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Activity")
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(detail).font(.body)
                if let date = readout.evidence.reportedAt {
                    LabeledContent("Last report") { Text(date, format: .dateTime.month().day().hour().minute()) }
                        .font(.caption)
                }
                expiry
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        switch readout.evidence.state {
        case .outcomeUnknown: return "Renewal outcome unknown"
        case .inProgress: return "Operation in progress"
        case .needsAttention: return "Last report needs attention"
        case .notChecked: return "Current status unavailable"
        case .recorded: return "Last renewal report"
        }
    }

    private var detail: String {
        switch readout.evidence.state {
        case .outcomeUnknown: return "An earlier operation may not have finished. Review its recorded status below."
        case .inProgress: return "Wait for the operation to finish. A result has not been established."
        case .needsAttention: return "Review the engine's recorded notices and available actions below."
        case .notChecked: return "The current signature status is not established here. The signing manager may have more information."
        case .recorded: return "A report was recorded. It does not establish the current signature status."
        }
    }

    @ViewBuilder private var expiry: some View {
        switch readout.evidence.expiry {
        case .notReported:
            Text("No host expiry reported").font(.caption).foregroundStyle(.secondary)
        case .storeRecord(let expiry):
            LabeledContent("Store-reported host expiry") { Text(expiry, style: .date) }
                .font(.subheadline)
        case .deviceObservation(let expiry, let observedAt):
            LabeledContent("Observed host expiry") { Text(expiry, style: .date) }
                .font(.subheadline)
            LabeledContent("Observed at") { Text(observedAt, format: .dateTime.month().day().hour().minute()) }
                .font(.caption)
        }
        if readout.evidence.lastReportIsStale {
            Text("Report is more than a day old.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
