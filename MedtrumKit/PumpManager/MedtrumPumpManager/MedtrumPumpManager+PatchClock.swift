import Foundation

public extension MedtrumPumpManager {
    /// How far apart a temp basal's end on the patch clock - taken to ours through the skew - and where we saw it end
    /// may be and still be the same: the skew is known to a few seconds only (`unansweredStartSlack`), and an answer
    /// takes a second or two to come back. Further apart, the patch had stopped it earlier: the gap is the schedule's.
    internal static let patchEndTolerance: TimeInterval = unansweredStartSlack

    /// No final ends this close to its start by an end we worked out: it would be dropped by the host as 0-duration, and
    /// what it delivered with it - our observed end stands instead
    internal static let shortestComputedDuration: TimeInterval = 1

    internal func stopBeforeCancel(of dose: UnfinalizedDose, patchEnd: Date, cancelSentAt: Date, logging: Bool = true) -> Date? {
        let running = dose.snapshot
        guard let pumpStartTime = running.pumpStartTime, !running.firstSegmentUncertain else {
            return nil
        }
        let patchElapsed = max(0, patchEnd.timeIntervalSince(pumpStartTime))
        let ourElapsed = cancelSentAt.timeIntervalSince(dose.startDate)
        guard patchElapsed < ourElapsed - Self.patchEndTolerance else {
            return nil
        }
        guard patchElapsed >= Self.shortestComputedDuration else {
            guard logging else {
                return nil
            }
            log.warning(
                "The cancel of the temp basal of \(dose.startDate) says the patch ran it \(Int(patchElapsed)) s: not ended " +
                    "on that, it would end where it started - where we saw it end instead"
            )
            return nil
        }
        let stoppedAt = dose.startDate.addingTimeInterval(patchElapsed)
        if logging {
            log.warning(
                "The cancel of the temp basal of \(dose.startDate) says the patch ran it \(Int(patchElapsed)) s, we had it " +
                    "running \(Int(ourElapsed)) s: the patch had stopped it at \(stoppedAt) - it ends there, the schedule ran since"
            )
        }
        return stoppedAt
    }

    internal func cancelSegmentOnPatch(
        at ourTime: Date,
        cancel: CancelTempBasalPacketResponse,
        cancelSentAt: Date?,
        tempBasal: UnfinalizedDose
    ) -> Date? {
        guard tempBasal.type == .tempBasal else {
            guard let runningOnPatch = tempBasal.pumpStartTime else {
                return nil
            }
            guard cancel.basalStartTime == runningOnPatch else {
                return cancel.basalStartTime
            }
            return runningOnPatch.addingTimeInterval(ourTime.timeIntervalSince(tempBasal.startDate))
        }
        guard let cancelSentAt,
              let stoppedAt = stopBeforeCancel(of: tempBasal, patchEnd: cancel.basalStartTime, cancelSentAt: cancelSentAt, logging: false)
        else {
            return cancel.basalStartTime
        }
        return cancel.basalStartTime.addingTimeInterval(ourTime.timeIntervalSince(stoppedAt))
    }

    internal func patchTimePaired(with ourTime: Date, endOf dose: UnfinalizedDose, at patchTime: Date) -> Date? {
        let running = dose.snapshot
        guard dose.type == .tempBasal, let pumpStartTime = running.pumpStartTime, !running.firstSegmentUncertain,
              dose.startDate.addingTimeInterval(max(0, patchTime.timeIntervalSince(pumpStartTime))) == ourTime
        else {
            return nil
        }
        return patchTime
    }

    internal static func statusPredatesCommand(
        of dose: UnfinalizedDose.State,
        receivedAt: Date,
        receivedUptime: TimeInterval
    ) -> Bool {
        if let sentUptime = dose.writtenUptime ?? dose.sentUptime {
            return receivedUptime < sentUptime
        }
        if let sentAt = dose.writtenAt ?? dose.sentAt {
            return receivedAt < sentAt
        }
        return false
    }

    internal func endOnOurClock(of dose: UnfinalizedDose, patchTime: Date, notAfter: Date) -> Date {
        let running = dose.snapshot
        guard dose.type == .tempBasal, let pumpStartTime = running.pumpStartTime, !running.firstSegmentUncertain else {
            return patchTimeOnOurClock(patchTime, notBefore: dose.startDate, notAfter: notAfter)
        }
        let ended = dose.startDate.addingTimeInterval(max(0, patchTime.timeIntervalSince(pumpStartTime)))
        return max(min(ended, notAfter), dose.startDate)
    }

    internal func suspendOnOurClock(of dose: UnfinalizedDose, patchTime: Date, notAfter: Date) -> Date {
        guard dose.type != .tempBasal else {
            return endOnOurClock(of: dose, patchTime: patchTime, notAfter: notAfter)
        }
        let earliest = Self.earliestAfter(dose)
        let unconfirmed = state.unconfirmedTempBasal?.snapshot
        let anchor: (ours: Date, patch: Date)?
        if let basalBefore = unconfirmed?.basalBefore, let onPatch = unconfirmed?.basalBeforeOnPatch {
            anchor = (basalBefore, onPatch)
        } else if let pumpStartTime = dose.snapshot.pumpStartTime {
            anchor = (dose.startDate, pumpStartTime)
        } else {
            anchor = nil
        }
        guard let anchor else {
            return patchTimeOnOurClock(patchTime, notBefore: earliest, notAfter: notAfter)
        }
        let suspended = anchor.ours.addingTimeInterval(patchTime.timeIntervalSince(anchor.patch))
        return max(min(suspended, notAfter), earliest)
    }

    internal func patchTimeOnOurClock(_ patchTime: Date, notBefore: Date, notAfter: Date) -> Date {
        max(min(patchTime.addingTimeInterval(-state.patchClockSkew), notAfter), notBefore)
    }

    internal static func crossesPatchMidnight(from start: Date, to end: Date, utcOffset: TimeInterval) -> Bool {
        let day: TimeInterval = .hours(24)
        let localStart = start.timeIntervalSince1970 + utcOffset
        let nextMidnight = (floor(localStart / day) + 1) * day
        return end.timeIntervalSince1970 + utcOffset > nextMidnight
    }

    internal var reportedBasalDoses: [UnfinalizedDose] {
        var doses: [UnfinalizedDose] = state.basalDoseIsPlaceholder ? [] : [state.basalDose]
        doses += state.awaitingRecord.filter { $0.type != .bolus }
        doses += state.heldBasalDoses.map(\.dose).filter { $0.type == .suspend || $0.type == .resume }
        return doses
    }

    internal var reportedBasalPatchStart: Date? {
        reportedBasalStart != nil ? state.basalDose.pumpStartTime : nil
    }

    internal var reportedBasalStart: Date? {
        state.basalDose.type != .tempBasal && !state.basalDoseIsPlaceholder ? state.basalDose.startDate : nil
    }

    /// How far after a dose of another basal kind a temp basal is dated at the earliest, when its start would be the same
    /// instant: just after, the order unmistakable
    internal static let afterFinal: TimeInterval = 0.001

    internal static func earliestAfter(_ dose: UnfinalizedDose) -> Date {
        dose.type == .resume ? dose.startDate.addingTimeInterval(afterFinal) : dose.startDate
    }

    internal static func earliestResume(after suspendStart: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: suspendStart.timeIntervalSinceReferenceDate.rounded(.down) + 1)
    }

    internal static func isPatchMidnight(_ time: Date, utcOffset: TimeInterval) -> Bool {
        (time.timeIntervalSince1970 + utcOffset).truncatingRemainder(dividingBy: .hours(24)) == 0
    }
}
