import SwiftUI

struct PatchRecordRow: View {
    let title: String
    let time: String?
    let summary: String?
    let outcome: String?
    let isPlaceholder: Bool

    init(_ record: StoredPumpRecord, dateFormatter: DateFormatter) {
        title = "#\(record.id)  \(record.label ?? record.kind)"
        time = record.eventDate.map { dateFormatter.string(from: $0) }
        summary = record.summary
        outcome = record.outcome
        isPlaceholder = false
    }

    init(_ record: StoredRecord, dateFormatter: DateFormatter) {
        if record.isRecord {
            title = "#\(record.sequence)  \(record.label ?? record.kind)"
            time = record.eventDate.map { dateFormatter.string(from: $0) }
            summary = record.summary
        } else {
            title = Self.placeholderTitle(record.sequence)
            time = nil
            summary = nil
        }
        outcome = record.outcome
        isPlaceholder = !record.isRecord
    }

    static func placeholderTitle(_ sequence: Int) -> String {
        String(localized: "Record \(sequence) could not be read", comment: "patch history: a record number kept without its record")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption.bold())
                    .foregroundColor(isPlaceholder ? .secondary : .primary)
                Spacer()
                if let time {
                    Text(time)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            if let summary {
                Text(summary)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let outcome {
                Text(outcome)
                    .font(.caption2.monospaced())
                    .foregroundColor(outcomeColor(outcome))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .opacity(isPlaceholder ? 0.6 : 1)
    }

    private func outcomeColor(_ outcome: String) -> Color {
        if isPlaceholder || outcome == PatchRecordHistory.historyReadOutcome {
            return .secondary
        }
        return outcome == "unmatched" ? .orange : .green
    }
}
