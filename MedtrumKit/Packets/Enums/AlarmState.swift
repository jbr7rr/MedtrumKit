enum AlarmState: UInt16, Codable {
    case None = 0
    case PumpLowBattery = 1
    case PumpLowReservoir = 2
    case PumpExpiresSoon = 4
    case LowBgSuspended
    case LowBgSuspended2
    case AutoSuspended
    case HourlyMaxSuspended
    case DailyMaxSuspended
    case Suspended
    case Paused
    case Occlusion
    case Expired
    case ReservoirEmpty
    case PatchFault
    case PatchFault2
    case BaseFault
    case BatteryOut
    case NoCalibration
}
