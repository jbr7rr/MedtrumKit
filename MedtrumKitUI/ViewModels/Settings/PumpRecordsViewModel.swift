import LoopKit
import SwiftUI

struct TrackedDose: Identifiable {
    let id: String
    let kind: String
    let start: Date
    let detail: String
}

struct ReportedDose: Identifiable {
    var id: String { identity }
    let identity: String
    let tag: String
    let reports: [EmittedDose]

    var latest: EmittedDose { reports[reports.count - 1] }
}

class PumpRecordsViewModel: ObservableObject, PumpManagerStatusObserver {
    private let processQueue = DispatchQueue(label: "com.nightscout.medtrumkit.pumpRecordsViewModel")

    @Published var doses: [TrackedDose] = []
    @Published var syncedSequence: Int = 0
    @Published var currentSequence: Int = 0
    @Published var historyPatch: UInt64?

    let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private let pumpManager: MedtrumPumpManager?
    private let showHistory: (UInt64) -> Void

    init(pumpManager: MedtrumPumpManager?, showHistory: @escaping (UInt64) -> Void = { _ in }) {
        self.pumpManager = pumpManager
        self.showHistory = showHistory

        guard let pumpManager else {
            return
        }

        updateState(pumpManager.state)
        pumpManager.addStatusObserver(self, queue: processQueue)
    }

    func toFullHistory() {
        guard let historyPatch else {
            return
        }
        showHistory(historyPatch)
    }

    deinit {
        pumpManager?.removeStatusObserver(self)
    }

    var pendingRecords: Int {
        max(0, currentSequence - syncedSequence)
    }

    func pumpManager(
        _ pumpManager: any LoopKit.PumpManager,
        didUpdate _: LoopKit.PumpManagerStatus,
        oldStatus _: LoopKit.PumpManagerStatus
    ) {
        guard let pumpManager = pumpManager as? MedtrumPumpManager else {
            return
        }

        DispatchQueue.main.async {
            self.updateState(pumpManager.state)
        }
    }

    private func updateState(_ state: MedtrumPumpState) {
        syncedSequence = state.syncedSequenceNumber
        currentSequence = state.currentSequenceNumber
        historyPatch = pumpManager?.currentHistoryPatch

        var doses: [TrackedDose] = []

        if let bolus = state.bolusDose {
            doses.append(TrackedDose(
                id: "bolus",
                kind: "BOLUS",
                start: bolus.startDate,
                detail: "requested=\(units(bolus.value)) delivered=\(units(bolus.deliveredUnits)) " +
                    "ends=\(dateFormatter.string(from: bolus.estimatedEndDate))"
            ))
        }

        let basal = state.basalDose
        var detail: String = switch basal.type {
        case .tempBasal:
            "rate=\(units(basal.value))/h ends=\(dateFormatter.string(from: basal.estimatedEndDate))"
        case .basal:
            "rate=\(units(basal.value))/h"
        default:
            "-"
        }

        detail += " ourStart=\(dateFormatter.string(from: basal.startDate))"

        if let pumpStartTime = basal.pumpStartTime {
            let skew = pumpStartTime.timeIntervalSince(basal.startDate)
            detail += " patchStart=\(dateFormatter.string(from: pumpStartTime))"
            detail += " skew=\(String(format: "%+.1f", skew))s"
        } else {
            detail += " patchStart=-"
        }

        doses.append(TrackedDose(
            id: "basal",
            kind: basal.type.rawValue.uppercased(),
            start: basal.startDate,
            detail: detail
        ))

        if let pending = state.unconfirmedTempBasal {
            doses.append(TrackedDose(
                id: "unconfirmed-tempbasal",
                kind: "TEMPBASAL (unconfirmed)",
                start: pending.startDate,
                detail: "rate=\(units(pending.value))/h sent=\(pending.sentAt.map { dateFormatter.string(from: $0) } ?? "-")"
            ))
        }

        for dose in state.awaitingRecord {
            let snapshot = dose.snapshot
            var detail = "programmed=\(units(dose.value))" + (dose.type == .tempBasal ? "/h" : "")
            if dose.type == .bolus {
                detail += " delivered=\(units(snapshot.deliveredUnits))"
                detail += " record=\(snapshot.recordSequence.map { "#\($0)" } ?? "-")"
            }
            detail += " \(snapshot.finishReason?.rawValue ?? "-")"
            detail += " ended=\(snapshot.observedEndDate.map { dateFormatter.string(from: $0) } ?? "unseen")"
            detail += " patchStart=\(snapshot.pumpStartTime.map { dateFormatter.string(from: $0) } ?? "-")"
            if snapshot.recordMatchDisabled {
                detail += " noRecordMatch"
            }
            if let finalEndDate = snapshot.finalEndDate {
                detail += " final=\(snapshot.finalDeliveredUnits.map { units($0) } ?? "-")"
                detail += " finalEnd=\(dateFormatter.string(from: finalEndDate))"
            }

            doses.append(TrackedDose(
                id: "awaiting-\(dose.type.rawValue)-\(dose.startDate.timeIntervalSince1970)",
                kind: "\(dose.type.rawValue.uppercased()) (\(snapshot.isFinalized ? "final, unconfirmed" : "awaiting record"))",
                start: dose.startDate,
                detail: detail
            ))
        }

        self.doses = doses
    }

    func reportedDoses(_ emitted: [EmittedDose]) -> [ReportedDose] {
        var order: [String] = []
        var reports: [String: [EmittedDose]] = [:]

        for dose in emitted {
            if reports[dose.identity] == nil {
                order.append(dose.identity)
            }
            reports[dose.identity, default: []].insert(dose, at: 0)
        }

        return order.map { identity in
            ReportedDose(identity: identity, tag: Self.tag(for: identity), reports: reports[identity] ?? [])
        }
    }

    func position(of dose: EmittedDose, in groups: [ReportedDose]) -> (index: Int, count: Int, tag: String)? {
        guard let group = groups.first(where: { $0.identity == dose.identity }),
              let index = group.reports.firstIndex(where: { $0.id == dose.id })
        else {
            return nil
        }
        return (index + 1, group.reports.count, group.tag)
    }

    private static func tag(for identity: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in identity.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return String(format: "%04x", hash & 0xFFFF)
    }

    func describe(_ dose: EmittedDose) -> String {
        var fields = ["programmed=\(units(dose.programmed))"]

        if let delivered = dose.delivered {
            fields.append("delivered=\(units(delivered))")
        } else {
            fields.append("delivered=pending")
        }

        fields.append("end=\(dateFormatter.string(from: dose.end))")

        return fields.joined(separator: " ")
    }

    private func units(_ value: Double) -> String {
        String(format: "%.2fU", value)
    }
}
