import CoreBluetooth
import Foundation

public enum CaptureDestination: String, Codable, Sendable, CaseIterable {
    case frankAI = "frank_ai"
    case feishuMinutes = "feishu_minutes"
}

public enum BLEHandoverState: String, Codable, Sendable {
    case vibeBeanActive = "vibebean_active"
    case releasedToOfficialApp = "released_to_official_app"

    public static func recordingOutsideMinutes(frankRecording: Bool, hardwareRecording: Bool,
                                               pendingEvents: some Sequence<BeanEvent>) -> Bool {
        if frankRecording || hardwareRecording { return true }
        return pendingEvents.contains { event in
            if case .started = event { return true }
            return false
        }
    }
}

/// Link owns only one peripheral at a time. Finish each cancellation before binding another or reclaiming.
@MainActor
public final class RestoredPeripheralCleanup {
    private var pending: Task<Void, Never>?
    public init() {}

    public func detach<Peripheral>(_ peripherals: [Peripheral],
                                   state: @escaping (Peripheral) -> CBPeripheralState,
                                   clearDelegate: @escaping (Peripheral) -> Void,
                                   cancel: @escaping @MainActor (Peripheral) async -> Void) {
        guard !peripherals.isEmpty else { return }
        for peripheral in peripherals { clearDelegate(peripheral) }
        let previous = pending
        pending = Task {
            await previous?.value
            for peripheral in peripherals {
                let current = state(peripheral)
                guard current == .connected || current == .connecting else { continue }
                await cancel(peripheral)
                clearDelegate(peripheral)
            }
        }
    }

    public var isPending: Bool { pending != nil }

    public func wait() async {
        while let task = pending {
            await task.value
            if pending == task { pending = nil }
        }
    }
}

public enum BLEHandoverError: Error, LocalizedError, Equatable, Sendable {
    case recordingInProgress, persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .recordingInProgress: "请先停止当前录音再释放蓝牙"
        case .persistenceFailed: "无法保存蓝牙让权状态，请检查手机存储空间后重试"
        }
    }
}

public struct BeanRoutingState: Codable, Equatable, Sendable {
    public var destination: CaptureDestination
    public var bleHandover: BLEHandoverState
    public var minutesConsentAccepted: Bool

    public init(destination: CaptureDestination = .frankAI, bleHandover: BLEHandoverState = .vibeBeanActive,
                minutesConsentAccepted: Bool = false) {
        self.destination = destination
        self.bleHandover = bleHandover
        self.minutesConsentAccepted = minutesConsentAccepted
    }

    public var allowsConnection: Bool { bleHandover == .vibeBeanActive }
}
