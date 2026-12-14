import CoreBluetooth
import FrankBeanCore
import Observation
import OpenBeanKit
import UIKit

@MainActor @Observable
final class BeanBLEManager {
    let store: OutboxStore
    let uploader: TwoStageUploader
    private(set) var battery: Int?
    private(set) var caseBattery: Int?
    private(set) var charging = false
    private(set) var caseCharging = false
    private(set) var message: String?
    private var nearby: [Discovered] = []
    private(set) var scanning = false
    private var pendingEvents: [(BeanEvent, Date)] = []
    private var checkingRecording = false
    var candidates: [RecorderCandidate] {
        nearby.map {
            RecorderCandidate(id: $0.peripheral.identifier, name: $0.name, mac: $0.mac, rssi: $0.rssi)
        }
    }
    private let link: Link
    private var session: D3200Session?
    private var connectionTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var window: UIBackgroundTaskIdentifier = .invalid
    #if DEBUG
    private struct DebugRecorderBootstrap: Decodable {
        let advertisedMAC: String
        let serial: String
    }
    #endif

    init(store: OutboxStore, uploader: TwoStageUploader) {
        self.store = store
        self.uploader = uploader
        let link = Link(restoreIdentifier: ConnectPlan.restoreIdentifier)
        self.link = link
        // This slot survives D3200Session.download, which owns onPacket. observeEvents would
        // overwrite onEvent and fold pause into stop. Install before power-on / GATT / handshake.
        link.sync {
            link.logHandler = { _ in }
            link.onEvent = { [weak self] packet in
                guard packet.type == 1 || packet.type == 0x18 || packet.id == Rx.recordStatus,
                      let event = ProtocolFilter.parse(packet.raw) else { return }
                let at = Date()
                DispatchQueue.main.async { self?.receive(event, at: at) }
            }
            link.onDisconnect = { [weak self] in
                DispatchQueue.main.async { self?.disconnected() }
            }
        }
        #if DEBUG
        if store.machine.recorderIdentity != nil {
            clearDebugRecorderBootstrap(matching: nil)
        }
        let hasBootstrap = store.machine.recorderIdentity == nil &&
            FileManager.default.fileExists(atPath: debugRecorderBootstrapURL.path)
        if store.machine.connectionTarget() != nil || hasBootstrap { connect() }
        #else
        if store.machine.connectionTarget() != nil { connect() }
        #endif
    }

    func confirm(_ id: UUID) {
        guard store.machine.recorderIdentity == nil,
              let selected = nearby.first(where: { $0.peripheral.identifier == id }) else { return }
        connect(confirmed: selected)
    }

    func connect() { connect(confirmed: nil) }

    private func connect(confirmed: Discovered?) {
        guard connectionTask == nil, session == nil else { return }
        #if DEBUG
        let bootstrap = (confirmed == nil && store.machine.recorderIdentity == nil) ? loadDebugRecorderBootstrap() : nil
        #endif
        let initialTargetID = store.machine.connectionTarget(confirmedID: confirmed?.peripheral.identifier)
        scanning = initialTargetID == nil
        nearby = []
        message = nil
        connectionTask = Task {
            defer { connectionTask = nil; scanning = false }
            var attempt = 0
            repeat {
                do {
                    try store.update { try $0.connect(.connecting) }
                    try await link.waitPoweredOn()
                    var activeConfirmed = store.machine.recorderIdentity == nil ? confirmed : nil
                    var activeTargetID = store.machine.connectionTarget(confirmedID: activeConfirmed?.peripheral.identifier)
                    let restored = link.takeRestored()
                    // Link delivers events without an origin ID. Detach unrelated restored peripherals.
                    let unrelated = restored.filter { $0.identifier != activeTargetID }
                    if !unrelated.isEmpty {
                        link.sync { for peripheral in unrelated { peripheral.delegate = nil } }
                        pendingEvents.removeAll()
                    }
                    if activeTargetID == nil {
                        scanning = true
                        let found = await scan(attempt: attempt)
                        let legacyID = store.machine.peripheralID
                        nearby = found.filter { legacyID == nil || $0.peripheral.identifier == legacyID }
                        #if DEBUG
                        if let expected = bootstrap?.spec,
                           let matched = nearby.first(where: { $0.mac?.uppercased() == expected.advertisedMAC }) {
                            activeConfirmed = matched
                            activeTargetID = matched.peripheral.identifier
                            nearby = []
                            scanning = false
                        }
                        #endif
                    }
                    guard let resolvedTargetID = activeTargetID else {
                        try store.update { try $0.connect(.disconnected) }
                        if nearby.isEmpty { message = "没找到录音豆，请取出录音豆并靠近手机后重新扫描。" }
                        return
                    }

                    let resolvedConfirmedID = activeConfirmed?.peripheral.identifier
                    let restoredTarget = restored.first { $0.identifier == resolvedTargetID }
                    let mac = try await open(resolvedTargetID, confirmed: activeConfirmed, restored: restoredTarget, attempt: attempt)
                    let candidate = D3200Session(link: link)
                    let active = store.machine.recording
                    guard let info = try await candidate.deviceInfo() else { throw LinkError.missing("设备信息") }
                    #if DEBUG
                    if let expected = bootstrap?.spec, store.machine.recorderIdentity == nil,
                       info.serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != expected.serial {
                        throw BeanIssue.recorderMismatch
                    }
                    #endif
                    let identity = try RecorderIdentity(id: resolvedTargetID, serial: info.serial, caseMAC: info.caseMac,
                                                        advertisedMAC: mac)
                    if let saved = store.machine.recorderIdentity, !saved.matches(identity) {
                        throw BeanIssue.recorderMismatch
                    }
                    _ = await link.waitForWriteLimit()
                    try await candidate.handshake()
                    try? await candidate.syncTime()
                    guard link.sync({ link.isConnected }) else { throw LinkError.disconnected }
                    try store.update {
                        try $0.verifyRecorder(identity, confirmedID: resolvedConfirmedID)
                        try $0.connect(.ready)
                    }
                    #if DEBUG
                    if let rawData = bootstrap?.rawData { clearDebugRecorderBootstrap(matching: rawData) }
                    #endif
                    battery = info.micBattery
                    caseBattery = info.caseBattery
                    charging = info.micCharging
                    caseCharging = info.caseCharging
                    checkingRecording = true
                    session = candidate
                    message = nil
                    // Replay only after serial/MAC verification, including a stop during restoration.
                    for (event, at) in pendingEvents { receive(event, at: at) }
                    pendingEvents.removeAll()
                    var recovered: RecordingFile?
                    if let active, store.machine.recording?.id == active.id, info.recording == false {
                        recovered = try await recover(active, from: candidate)
                    }
                    checkingRecording = false
                    drain(recovered: recovered)
                    return
                } catch {
                    session = nil
                    checkingRecording = false
                    pendingEvents.removeAll()
                    link.dropConnection()
                    try? store.update { try $0.connect(.disconnected) }
                    if (error as? BeanIssue) == .recorderMismatch {
                        #if DEBUG
                        if let rawData = bootstrap?.rawData { clearDebugRecorderBootstrap(matching: rawData) }
                        #endif
                        message = "无法核对录音豆身份，已停止接收。请确认设备后重新连接。"
                        return
                    }
                    message = "请检查蓝牙权限，把录音豆取出充电盒并靠近手机。"
                    guard store.machine.connectionTarget() != nil else { return }
                    attempt += 1
                    try? await Task.sleep(for: .seconds(min(attempt * 2, 20)))
                }
            } while !Task.isCancelled
        }
    }

    private func scan(attempt: Int) async -> [Discovered] {
        let background = UIApplication.shared.applicationState == .background
        let plan = ConnectPlan.iOS(knownDevice: false, background: background, attempt: attempt)
        guard case let .scan(seconds, servicesOnly) = plan else { return [] }
        let found = await link.scan(seconds: seconds, services: servicesOnly ? [UUIDs.service] : nil)
        return found.filter(\.serviceMatch)
    }

    private func open(_ id: UUID, confirmed: Discovered?, restored: CBPeripheral?, attempt: Int) async throws -> String? {
        if let confirmed {
            guard confirmed.peripheral.identifier == id else { throw BeanIssue.recorderMismatch }
            try await link.connect(confirmed.peripheral)
            return confirmed.mac
        }
        let background = UIApplication.shared.applicationState == .background
        let target = restored ?? link.retrieve(id)
        let plan = ConnectPlan.iOS(knownDevice: target != nil, background: background, attempt: attempt)
        if case let .direct(timeout, assist, fallback) = plan, let target, target.identifier == id {
            do {
                try await link.connect(target, timeout: timeout, scanAssist: assist, scanServices: [UUIDs.service])
                return nil
            } catch {
                guard fallback else { throw error }
                pendingEvents.removeAll()
            }
        }
        let found = await scan(attempt: attempt)
        guard let device = found.first(where: { $0.peripheral.identifier == id })
        else { throw LinkError.missing("已绑定的录音豆") }
        try await link.connect(device.peripheral)
        return device.mac
    }

    private func recover(_ active: BeanCommand, from current: D3200Session) async throws -> RecordingFile? {
        let file: RecordingFile?
        do {
            file = try await finalized(active.fileId, from: current)
        } catch BeanIssue.incomplete {
            file = nil // A successful list still lacks the file after the normal finalization grace period.
        }
        guard current === session, link.sync({ link.isConnected }) else { throw LinkError.disconnected }
        try store.update { $0.recoverRecording(active.id, isRecording: false, finalizedFileID: file?.id) }
        if store.machine[active.id]?.issue == .interruptedRecording { FailureNotice.post(active.id) }
        return file
    }

    private func disconnected() {
        session = nil
        battery = nil
        caseBattery = nil
        try? store.update { try $0.connect(.disconnected) }
        pendingEvents.removeAll()
        if store.machine.connectionTarget() != nil { connect() }
    }

    private func receive(_ event: BeanEvent, at: Date) {
        guard session != nil else {
            if connectionTask != nil && !scanning { pendingEvents.append((event, at)) }
            return
        }
        switch event {
        case let .battery(bean, box):
            battery = bean
            caseBattery = box
        case let .charging(bean, box):
            charging = bean
            caseCharging = box
        case .started, .paused:
            _ = try? store.update { $0.handle(event, at: at) }
        case .stopped:
            holdWindow()
            do {
                let id = try store.update { $0.handle(event, at: at) }
                if id != nil {
                    drain()
                } else if downloadTask == nil && !hasPending {
                    endWindow()
                }
            } catch { endWindow() }
        }
    }

    private func holdWindow() {
        guard window == .invalid else { return }
        window = UIApplication.shared.beginBackgroundTask(withName: "FrankBean.download") { [weak self] in
            self?.endWindow()
        }
    }

    private func endWindow() {
        guard window != .invalid else { return }
        UIApplication.shared.endBackgroundTask(window)
        window = .invalid
    }

    private var hasPending: Bool { store.machine.commands.contains { $0.state == .waitingFileFinalized } }

    func retry(_ id: UUID) {
        do {
            try store.update { try $0.retry(id) }
            if hasPending {
                if session == nil { connect() }
                drain()
            }
            uploader.wake()
        } catch { message = "暂时无法重试，请检查队列状态。" }
    }

    private func drain(recovered: RecordingFile? = nil) {
        guard !checkingRecording, downloadTask == nil, session != nil, hasPending, store.machine.recording == nil else { return }
        holdWindow()
        downloadTask = Task {
            defer {
                downloadTask = nil
                endWindow()
            }
            while let current = session, store.machine.recording == nil,
                  let job = store.machine.commands.last(where: { $0.state == .waitingFileFinalized }) {
                do {
                    let file: RecordingFile
                    if let recovered, recovered.id == job.fileId { file = recovered }
                    else { file = try await finalized(job.fileId, from: current) }
                    guard current === session, store.machine.recording == nil else { continue }
                    let keep = try store.update {
                        try $0.finalize(job.id, fileId: file.id, durationMs: Int(file.durationMs))
                    }
                    guard keep else { continue }
                    let audio = try await download(file, id: job.id, from: current)
                    try store.enqueue(job.id, audio: audio)
                    uploader.wake()
                } catch {
                    do {
                        if current !== session || store.machine.recording != nil {
                            if store.machine[job.id]?.state != .waitingFileFinalized {
                                try store.update { try $0.resumeDownload(job.id) }
                            }
                            continue
                        }
                        let reason: BeanIssue = (error as? BeanIssue) == .tooLarge ? .tooLarge : .incomplete
                        try store.update { try $0.downloadFailed(job.id, issue: reason) }
                        FailureNotice.post(job.id)
                    } catch { break }
                }
            }
        }
    }

    private func finalized(_ id: UInt32, from session: D3200Session) async throws -> RecordingFile {
        for delay in [250, 600, 1_200, 2_400] {
            try await Task.sleep(for: .milliseconds(delay))
            guard session === self.session else { throw LinkError.disconnected }
            // Only the file named by 1A/06 can proceed, even if a newer row exists.
            let files = try await session.listFiles()
            if let file = ProtocolFilter.finalizedFile(id, in: files) {
                return file
            }
        }
        throw BeanIssue.incomplete
    }

    private func download(_ file: RecordingFile, id: UUID, from session: D3200Session) async throws -> VerifiedAudio {
        let url = store.directory.appending(path: id.uuidString + ".part")
        let spool = try FrameSpool(url: url, keepExisting: false)
        defer { spool.remove() }
        let done = link.latch { Rx.isTransport($0) && $0.id == Rx.fileDone }
        let result: DownloadResult
        do {
            result = try await session.download(file, spool: spool, idle: 10, behavior: .backgroundSafe,
                                                shouldCancel: { Task.isCancelled }, progress: { _ in })
        } catch {
            _ = await link.value(of: done, timeout: 0)
            throw error
        }
        let end = await link.value(of: done, timeout: 0)
        try store.update { try $0.verifying(id) }
        guard let end, ProtocolFilter.isFileDone(end, for: file.id) else { throw BeanIssue.incomplete }
        return try await Task.detached(priority: .userInitiated) {
            try VerifiedAudio.wrap(file: file, result: result, spool: spool)
        }.value
    }

    #if DEBUG
    private var debugRecorderBootstrapURL: URL {
        FileManager.default.temporaryDirectory.appending(path: "bootstrap-recorder.json")
    }

    private func loadDebugRecorderBootstrap() -> (spec: DebugRecorderBootstrap, rawData: Data)? {
        let url = debugRecorderBootstrapURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard (1...4_096).contains(size),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode(DebugRecorderBootstrap.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let mac = raw.advertisedMAC.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let serial = raw.serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !mac.isEmpty, !serial.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (DebugRecorderBootstrap(advertisedMAC: mac, serial: serial), data)
    }

    private func clearDebugRecorderBootstrap(matching expectedData: Data?) {
        let url = debugRecorderBootstrapURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if let expectedData, (try? Data(contentsOf: url)) != expectedData { return }
        try? FileManager.default.removeItem(at: url)
    }
    #endif
}
