import CoreBluetooth
import FrankBeanCore
import Observation
import OpenBeanKit
import UIKit

@MainActor @Observable
final class BeanBLEManager {
    let store: OutboxStore
    let uploader: TwoStageUploader
    let minutesStore: MinutesStore
    let minutesUploader: MinutesUploader
    var released: Bool { !minutesStore.routing.allowsConnection }
    private(set) var hardwareRecording = false
    private var recordingOutsideMinutes: Bool {
        BLEHandoverState.recordingOutsideMinutes(frankRecording: store.machine.recording != nil,
                                                hardwareRecording: hardwareRecording,
                                                pendingEvents: pendingEvents.lazy.map(\.event))
    }
    var isRecording: Bool { recordingOutsideMinutes || minutesStore.machine.recording != nil }
    private var connectionGeneration: UInt64 = 0
    private var powerWait: Task<Void, Error>?
    private var retryDownloadTask: Task<Void, Never>?
    private var downloadingMinutes: UUID?
    private var wrapping: Set<UUID> = []
    private var verificationWindows: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var needsQuiet = true
    private var lastRelink: Date?
    private var countingFiles = false
    private(set) var battery: Int?
    private(set) var caseBattery: Int?
    private(set) var charging = false
    private(set) var caseCharging = false
    private(set) var message: String?
    private var nearby: [Discovered] = []
    private(set) var scanning = false
    private var pendingEvents: [(event: BeanEvent, at: Date, destination: CaptureDestination,
                                 frankMode: BeanMode, gatewayKey: String?)] = []
    private let restoredCleanup = RestoredPeripheralCleanup()
    private var restoredWhileActive: [CBPeripheral] = []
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

    init(store: OutboxStore, uploader: TwoStageUploader, minutesStore: MinutesStore, minutesUploader: MinutesUploader) {
        self.minutesStore = minutesStore
        self.minutesUploader = minutesUploader
        self.store = store
        self.uploader = uploader
        let link = Link(restoreIdentifier: ConnectPlan.restoreIdentifier)
        self.link = link
        link.sync { link.logHandler = { _ in } }
        guard !released else {
            detachRestored()
            // CoreBluetooth may deliver willRestoreState after the initializer returns.
            Task { try? await waitForPower() }
            return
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

    private func current(_ generation: UInt64) -> Bool {
        generation == connectionGeneration && !released
    }

    // Link holds a single power continuation. A quick release/reclaim must not replace it.
    private func waitForPower() async throws {
        if let powerWait { return try await powerWait.value }
        let task = Task { try await link.waitPoweredOn() }
        powerWait = task
        defer {
            powerWait = nil
            if released { detachRestored() }
        }
        try await task.value
    }

    func routingChanged() {
        if !released && !restoredCleanup.isPending { installCallbacks(connectionGeneration) }
    }

    private func installCallbacks(_ generation: UInt64) {
        // onEvent survives downloads, which temporarily own onPacket.
        let destination = minutesStore.routing.destination
        let frankMode = store.machine.mode
        let key = uploader.pairing?.gatewayKey
        link.sync {
            link.onEvent = { [weak self] packet in
                guard packet.type == 1 || packet.type == 0x18 || packet.id == Rx.recordStatus,
                      let event = ProtocolFilter.parse(packet.raw) else { return }
                let at = Date()
                DispatchQueue.main.async {
                    guard let self, self.current(generation) else { return }
                    // Apply a stop once at arrival. Replay must not override a newer deviceInfo.
                    if event == .stopped { self.hardwareRecording = false }
                    self.receive(event, at: at, destination: destination, frankMode: frankMode, gatewayKey: key)
                }
            }
            link.onDisconnect = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.current(generation) else { return }
                    self.disconnected()
                }
            }
        }
    }

    private func detachRestored() {
        let link = self.link
        let restored = link.takeRestored()
        link.sync {
            link.onEvent = nil
            link.onDisconnect = nil
        }
        restoredCleanup.detach(restored + restoredWhileActive,
            state: { peripheral in link.sync { peripheral.state } },
            clearDelegate: { peripheral in link.sync { peripheral.delegate = nil } },
            cancel: { peripheral in
                // connect registers asynchronously. A zero timeout cancels on Link's own queue
                // as soon as the peripheral is registered, with no delayed timer left for reclaim.
                try? await link.connect(peripheral, timeout: 0)
                link.cancelConnect()
                link.dropConnection()
                // Wait briefly for CoreBluetooth to complete the disconnect before a reclaim reconnects.
                for _ in 0..<40 {
                    if link.sync({ peripheral.state == .disconnected }) { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            })
        restoredWhileActive.removeAll()
    }

    @discardableResult
    func releaseBLEToOfficialApp() -> Result<Void, BLEHandoverError> {
        let result = minutesStore.setHandover(.releasedToOfficialApp, frankRecording: recordingOutsideMinutes)
        guard case .success = result else { return result }
        connectionGeneration &+= 1
        connectionTask?.cancel()
        connectionTask = nil
        downloadTask?.cancel()
        retryDownloadTask?.cancel()
        session = nil
        pendingEvents.removeAll()
        hardwareRecording = false
        checkingRecording = false
        countingFiles = false
        nearby.removeAll()
        scanning = false
        battery = nil
        caseBattery = nil
        message = nil
        needsQuiet = true
        detachRestored()
        link.cancelConnect()
        link.dropConnection()
        try? store.update { machine in
            for job in machine.commands where job.state == .downloading || job.state == .verifying {
                try machine.resumeDownload(job.id)
            }
            try machine.connect(.disconnected)
        }
        endWindow()
        return .success(())
    }

    @discardableResult
    func reclaimBLEFromOfficialApp() -> Result<Void, BLEHandoverError> {
        let result = minutesStore.setHandover(.vibeBeanActive, frankRecording: false)
        if case .success = result { connect() }
        return result
    }

    func fetchBeanFileCount() async -> Int? {
        guard !released, !isRecording, !checkingRecording, !countingFiles, let session else { return nil }
        let generation = connectionGeneration
        countingFiles = true
        defer {
            if current(generation) { countingFiles = false; drain() }
        }
        let count = try? await session.listFiles().count
        return current(generation) && session === self.session ? count : nil
    }

    func resumeForeground() {
        guard !released else { detachRestored(); return }
        if session == nil, store.machine.connectionTarget() != nil { connect() }
        drain()
    }

    func confirm(_ id: UUID) {
        guard store.machine.recorderIdentity == nil,
              let selected = nearby.first(where: { $0.peripheral.identifier == id }) else { return }
        connect(confirmed: selected)
    }

    func connect() { connect(confirmed: nil) }

    private func connect(confirmed: Discovered?) {
        guard !released else { detachRestored(); return }
        guard connectionTask == nil, session == nil else { return }
        connectionGeneration &+= 1
        let generation = connectionGeneration
        let waitForCleanup = restoredCleanup.isPending
        if !waitForCleanup { installCallbacks(generation) }
        #if DEBUG
        let bootstrap = (confirmed == nil && store.machine.recorderIdentity == nil) ? loadDebugRecorderBootstrap() : nil
        #endif
        let initialTargetID = store.machine.connectionTarget(confirmedID: confirmed?.peripheral.identifier)
        scanning = initialTargetID == nil
        nearby = []
        message = nil
        connectionTask = Task {
            defer {
                if current(generation) { connectionTask = nil; scanning = false }
            }
            if waitForCleanup {
                await restoredCleanup.wait()
                guard current(generation), !Task.isCancelled else { return }
                installCallbacks(generation)
            }
            var attempt = 0
            repeat {
                guard current(generation), !Task.isCancelled else { return }
                do {
                    try store.update { try $0.connect(.connecting) }
                    try await waitForPower()
                    guard current(generation) else { return }
                    var activeConfirmed = store.machine.recorderIdentity == nil ? confirmed : nil
                    var activeTargetID = store.machine.connectionTarget(confirmedID: activeConfirmed?.peripheral.identifier)
                    let restored = link.takeRestored()
                    // takeRestored is destructive. Retain the full set for a later handover.
                    restoredWhileActive.append(contentsOf: restored)
                    // Link delivers events without an origin ID. Detach unrelated restored peripherals.
                    let unrelated = restored.filter { $0.identifier != activeTargetID }
                    if !unrelated.isEmpty {
                        link.sync { for peripheral in unrelated { peripheral.delegate = nil } }
                        pendingEvents.removeAll()
                    }
                    if activeTargetID == nil {
                        scanning = true
                        let found = await scan(attempt: attempt)
                        guard current(generation) else { return }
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
                    let mac = try await open(resolvedTargetID, confirmed: activeConfirmed, restored: restoredTarget, attempt: attempt, generation: generation)
                    guard current(generation) else { return }
                    let candidate = D3200Session(link: link)
                    let active = store.machine.recording
                    let activeMinutes = minutesStore.machine.recording
                    guard let info = try await candidate.deviceInfo() else { throw LinkError.missing("设备信息") }
                    guard current(generation) else { return }
                    if let recording = info.recording { hardwareRecording = recording }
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
                    guard current(generation) else { return }
                    try await candidate.handshake()
                    guard current(generation) else { return }
                    try? await candidate.syncTime()
                    guard current(generation) else { return }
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
                    for (event, at, destination, frankMode, key) in pendingEvents {
                        receive(event, at: at, destination: destination, frankMode: frankMode, gatewayKey: key)
                    }
                    pendingEvents.removeAll()
                    var recovered: RecordingFile?
                    if let active, store.machine.recording?.id == active.id, info.recording == false {
                        recovered = try await recover(active, from: candidate, generation: generation)
                    }
                    if let activeMinutes, minutesStore.machine.recording?.id == activeMinutes.id, info.recording == false {
                        recovered = try await recoverMinutes(activeMinutes, from: candidate, generation: generation)
                    }
                    guard current(generation) else { return }
                    checkingRecording = false
                    drain(recovered: recovered)
                    return
                } catch {
                    guard current(generation), !Task.isCancelled else { return }
                    session = nil
                    checkingRecording = false
                    pendingEvents.removeAll()
                    hardwareRecording = false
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

    private func open(_ id: UUID, confirmed: Discovered?, restored: CBPeripheral?, attempt: Int,
                      generation: UInt64) async throws -> String? {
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
                guard current(generation), fallback else { throw error }
                pendingEvents.removeAll()
            }
        }
        let found = await scan(attempt: attempt)
        guard current(generation) else { throw CancellationError() }
        guard let device = found.first(where: { $0.peripheral.identifier == id })
        else { throw LinkError.missing("已绑定的录音豆") }
        try await link.connect(device.peripheral)
        return device.mac
    }

    private func recover(_ active: BeanCommand, from candidate: D3200Session, generation: UInt64) async throws -> RecordingFile? {
        let file: RecordingFile?
        do {
            file = try await finalized(active.fileId, from: candidate)
        } catch BeanIssue.incomplete {
            file = nil // A successful list still lacks the file after the normal finalization grace period.
        }
        guard current(generation), candidate === session, link.sync({ link.isConnected }) else { throw LinkError.disconnected }
        try store.update { $0.recoverRecording(active.id, isRecording: false, finalizedFileID: file?.id) }
        if store.machine[active.id]?.issue == .interruptedRecording { FailureNotice.post(active.id) }
        return file
    }

    private func recoverMinutes(_ active: MinutesRecording, from candidate: D3200Session,
                                generation: UInt64) async throws -> RecordingFile? {
        let file: RecordingFile?
        do { file = try await finalized(active.fileId, from: candidate) }
        catch BeanIssue.incomplete { file = nil }
        guard current(generation), candidate === session, link.sync({ link.isConnected }) else {
            throw LinkError.disconnected
        }
        try minutesStore.update { $0.recoverRecording(active.id, isRecording: false, finalizedFileID: file?.id) }
        if minutesStore.machine[active.id]?.issue == .interruptedRecording { FailureNotice.post(active.id) }
        return file
    }

    private func disconnected() {
        hardwareRecording = false
        guard !released else { detachRestored(); return }
        session = nil
        battery = nil
        caseBattery = nil
        countingFiles = false
        needsQuiet = true
        downloadTask?.cancel()
        try? store.update { try $0.connect(.disconnected) }
        pendingEvents.removeAll()
        if store.machine.connectionTarget() != nil { connect() }
    }

    private func receive(_ event: BeanEvent, at: Date, destination: CaptureDestination,
                         frankMode: BeanMode, gatewayKey: String?) {
        guard !released else { return }
        guard session != nil else {
            if connectionTask != nil && !scanning { pendingEvents.append((event, at, destination, frankMode, gatewayKey)) }
            return
        }
        switch event {
        case let .battery(bean, box):
            battery = bean
            caseBattery = box
        case let .charging(bean, box):
            charging = bean
            caseCharging = box
        case .started, .paused, .stopped:
            do {
                try minutesStore.route(event, at: at, outbox: store, destination: destination,
                                       frankMode: frankMode, gatewayKey: gatewayKey)
                if case .started = event, isRecording {
                    if let currentKey = uploader.pairing?.gatewayKey, currentKey != gatewayKey {
                        try minutesStore.update { $0.checkGateway(currentKey) }
                    }
                    downloadTask?.cancel()
                    retryDownloadTask?.cancel()
                }
                if event == .stopped { drain() }
            } catch { message = "无法保存录音进度，请检查手机存储空间。" }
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

    private var frankPending: BeanCommand? {
        store.machine.commands.last { $0.state == .waitingFileFinalized }
    }

    func retry(_ id: UUID) {
        do {
            try store.update { try $0.retry(id) }
            if !released, frankPending != nil {
                if downloadingMinutes != nil { downloadTask?.cancel() }
                if session == nil { connect() }
                drain()
            }
            uploader.wake()
        } catch { message = "暂时无法重试，请检查队列状态。" }
    }

    func retryMinutes(_ id: UUID) {
        do {
            try minutesStore.update { try $0.retry(id) }
            if !released, minutesStore.machine[id]?.state == .waitingFileFinalized {
                if session == nil { connect() }
                drain()
            }
            minutesUploader.wake()
        } catch { message = "暂时无法重试，请检查手机存储空间。" }
    }

    func cancelMinutes(_ id: UUID) {
        minutesUploader.cancel(id)
        if downloadingMinutes == id && minutesStore.machine[id]?.state == .cancelled { downloadTask?.cancel() }
    }

    /// Re-evaluate the two queues after each transfer. Never replace a channel's onPacket before it returns.
    private func drain(recovered: RecordingFile? = nil) {
        guard !released, !checkingRecording, !countingFiles, downloadTask == nil,
              let candidate = session, !isRecording else { return }
        retryDownloadTask?.cancel()
        let generation = connectionGeneration
        let frank = frankPending
        let waiting = minutesStore.machine.recordings.filter {
            $0.state == .waitingFileFinalized && !wrapping.contains($0.id) && !$0.cancelPending
        }
        let minutes = waiting.last { ($0.retryAt ?? .distantPast) <= Date() }
        guard frank != nil || minutes != nil else {
            if let next = waiting.compactMap(\.retryAt).min() {
                retryDownloadTask = Task {
                    do { try await Task.sleep(for: .seconds(max(0.5, next.timeIntervalSinceNow))) } catch { return }
                    if current(generation) { drain() }
                }
            }
            return
        }
        holdWindow()
        downloadingMinutes = frank == nil ? minutes?.id : nil
        downloadTask = Task {
            defer {
                downloadingMinutes = nil
                downloadTask = nil
                endWindow()
                drain()
            }
            guard current(generation), !isRecording, !Task.isCancelled, session === candidate else { return }
            do {
                try await waitForQuiet(candidate)
                if let frank {
                    try await fetchFrank(frank, from: candidate, recovered: recovered)
                } else if let minutes {
                    try await fetchMinutes(minutes, from: candidate, recovered: recovered, generation: generation)
                }
            } catch {
                let interrupted = candidate !== session || isRecording || Task.isCancelled || !current(generation)
                if let frank {
                    guard let row = store.machine[frank.id] else { return }
                    if interrupted {
                        if [.downloading, .verifying].contains(row.state) {
                            try? store.update { try $0.resumeDownload(row.id) }
                        }
                    } else {
                        let reason: BeanIssue = (error as? BeanIssue) == .tooLarge ? .tooLarge : .incomplete
                        try? store.update { try $0.downloadFailed(row.id, issue: reason) }
                        FailureNotice.post(row.id)
                    }
                } else if let minutes, let row = minutesStore.machine[minutes.id],
                          [.waitingFileFinalized, .downloading, .verifying].contains(row.state) {
                    guard !released else { return }
                    if let issue = error as? MinutesIssue, !interrupted {
                        failMinutes(row.id, issue)
                    } else {
                        let retry = interrupted ? nil : Date().addingTimeInterval(8)
                        try? minutesStore.update { try $0.resumeDownload(row.id, retryAt: retry) }
                    }
                }
            }
        }
    }

    private func waitForQuiet(_ candidate: D3200Session) async throws {
        guard needsQuiet || (link.straySliceAge().age ?? .infinity) < StreamQuiet.quietWindow else { return }
        let started = Date()
        while !Task.isCancelled && session === candidate && !isRecording && !released {
            let now = Date()
            switch StreamQuiet.next(sinceLastStray: link.straySliceAge().age, listened: now.timeIntervalSince(started),
                                    sinceRelink: lastRelink.map { now.timeIntervalSince($0) }) {
            case .proceed: needsQuiet = false; return
            case .wait: try await Task.sleep(for: .milliseconds(250))
            case .relink:
                lastRelink = now
                link.dropConnection()
                disconnected()
                throw LinkError.disconnected
            case .giveUp: throw BeanIssue.incomplete
            }
        }
        throw CancellationError()
    }

    private func fetchFrank(_ job: BeanCommand, from candidate: D3200Session, recovered: RecordingFile?) async throws {
        let file: RecordingFile
        if let recovered, recovered.id == job.fileId { file = recovered }
        else { file = try await finalized(job.fileId, from: candidate) }
        guard candidate === session, !isRecording, !Task.isCancelled else { throw CancellationError() }
        let keep = try store.update { try $0.finalize(job.id, fileId: file.id, durationMs: Int(file.durationMs)) }
        guard keep else { return }
        let audio = try await download(file, id: job.id, from: candidate)
        guard candidate === session, !Task.isCancelled else { throw CancellationError() }
        try store.enqueue(job.id, audio: audio)
        uploader.wake()
    }

    private func fetchMinutes(_ job: MinutesRecording, from candidate: D3200Session, recovered: RecordingFile?,
                              generation: UInt64) async throws {
        let id = job.id
        guard job.recorderRef == store.machine.recorderIdentity?.recorderRef else { throw MinutesIssue.conflict }
        let file: RecordingFile
        if let recovered, recovered.id == job.fileId { file = recovered }
        else { file = try await finalized(job.fileId, from: candidate) }
        func allowed() -> Bool {
            current(generation) && !Task.isCancelled && !isRecording && candidate === session && frankPending == nil &&
                minutesStore.machine[id]?.state == .downloading
        }
        guard current(generation), !Task.isCancelled, !isRecording, frankPending == nil,
              candidate === session else { throw CancellationError() }
        guard try minutesStore.update({ try $0.finalize(id, fileId: file.id, durationMs: Int(file.durationMs)) })
        else { minutesStore.removePart(id); return }
        let url = try minutesStore.prepareDownload(id, expectedFrames: Int(file.durationMs) / 20)
        let spool = try await Task.detached(priority: .utility) {
            try FrameSpool(url: url, keepExisting: true)
        }.value
        defer {
            spool.close()
            if minutesStore.machine[id]?.state == .cancelled { minutesStore.removePart(id) }
        }
        guard allowed() else { throw CancellationError() }
        minutesStore.reportProgress(id, received: spool.count * OggOpus.frameSize, expected: file.audioBytes)
        var lastUpdate = Date.distantPast
        needsQuiet = true
        let result = try await candidate.download(file, spool: spool, idle: 20, behavior: .backgroundSafe,
            shouldCancel: { !allowed() }, progress: { [weak self] progress in
                guard let self, allowed(), Date().timeIntervalSince(lastUpdate) >= 0.5 else { return }
                lastUpdate = Date()
                self.minutesStore.reportProgress(id, received: progress.received, expected: progress.expected)
            })
        spool.close()
        guard allowed() else { throw CancellationError() }
        needsQuiet = TransferRecovery.needsQuiet(result.stop)
        let frames = Int(file.durationMs) / 20
        guard spool.writeError == nil else { throw MinutesIssue.insufficientLocalStorage }
        let complete = spool.count == frames && spool.received.contiguousCount(from: 0) == frames &&
            (result.check.verdict == .complete || result.gotDone) &&
            (result.head.map { $0.fileId == file.id && $0.errorCode == 0 } ?? true)
        guard complete else {
            if TransferRecovery.keepsPartial(stop: result.stop, verdict: result.check.verdict) {
                try minutesStore.update { try $0.resumeDownload(id, retryAt: Date().addingTimeInterval(5)) }
                return
            }
            minutesStore.removePart(id)
            throw MinutesIssue.damagedAudio
        }
        try minutesStore.update { try $0.verifying(id) }
        wrapMinutes(file: file, id: id, spool: spool, result: result)
    }

    private func wrapMinutes(file: RecordingFile, id: UUID, spool: FrameSpool, result: DownloadResult) {
        let output = minutesStore.audioURL(id)
        wrapping.insert(id)
        verificationWindows[id] = UIApplication.shared.beginBackgroundTask(withName: "VibeBean.verify") { [weak self] in
            self?.endVerificationWindow(id)
        }
        // Disk verification does not own the BLE channel. A short command can start immediately.
        Task {
            defer {
                wrapping.remove(id)
                endVerificationWindow(id)
                drain()
            }
            do {
                let audio = try await Task.detached(priority: .utility) {
                    try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool, destinationURL: output)
                }.value
                guard minutesStore.machine[id]?.state == .verifying else {
                    try? FileManager.default.removeItem(at: output)
                    return
                }
                try minutesStore.enqueue(id, audio: audio)
                minutesUploader.wake()
            } catch {
                guard minutesStore.machine[id]?.state == .verifying else { return }
                failMinutes(id, error as? MinutesIssue ?? .insufficientLocalStorage)
            }
        }
    }

    private func endVerificationWindow(_ id: UUID) {
        if let window = verificationWindows.removeValue(forKey: id), window != .invalid {
            UIApplication.shared.endBackgroundTask(window)
        }
    }

    private func failMinutes(_ id: UUID, _ issue: MinutesIssue) {
        try? minutesStore.update { try $0.fail(id, issue: issue) }
        FailureNotice.post(id)
    }

    private func finalized(_ id: UInt32, from session: D3200Session) async throws -> RecordingFile {
        for delay in [250, 600, 1_200, 2_400] {
            try await Task.sleep(for: .milliseconds(delay))
            guard session === self.session else { throw LinkError.disconnected }
            // Only the file named by 1A/06 can proceed, even if a newer row exists.
            let files = try await session.listFiles()
            guard !released, session === self.session, !Task.isCancelled else { throw LinkError.disconnected }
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
        needsQuiet = true
        do {
            result = try await session.download(file, spool: spool, idle: 10, behavior: .backgroundSafe,
                                                shouldCancel: { Task.isCancelled }, progress: { _ in })
        } catch {
            _ = await link.value(of: done, timeout: 0)
            throw error
        }
        let end = await link.value(of: done, timeout: 0)
        guard !Task.isCancelled, session === self.session else { throw CancellationError() }
        needsQuiet = TransferRecovery.needsQuiet(result.stop)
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
