import BackgroundTasks
import FrankBeanCore
import SwiftUI
import UserNotifications

@main
struct FrankBeanApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if let workspace = delegate.workspace {
                    ContentView(vm: workspace)
                        .task(id: ObjectIdentifier(workspace)) {
                            workspace.handleScenePhase(phase)
                        }
                } else {
                    ContentUnavailableView {
                        Label("暂时无法读取本地记录", systemImage: "lock")
                    } description: {
                        Text("请先解锁手机并确认还有可用存储空间。你之前的录音不会丢失。")
                    } actions: {
                        Button("重新加载") { delegate.start() }
                    }
                }
            }
            .onChange(of: phase) { _, newPhase in
                if newPhase == .active { delegate.start() }
                delegate.workspace?.handleScenePhase(newPhase)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, ObservableObject {
    @Published private(set) var bean: BeanBLEManager?
    @Published private(set) var workspace: WorkspaceViewModel?
    private var frankUploader: TwoStageUploader?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: TwoStageUploader.retryIdentifier, using: .main) { [weak self] job in
            MainActor.assumeIsolated {
                let work = Task { @MainActor in
                    guard let uploader = self?.frankUploader else { job.setTaskCompleted(success: false); return }
                    let minutesUploader = self?.bean?.minutesUploader
                    async let frank: Void = uploader.processPending()
                    async let minutes: Void? = minutesUploader?.processPending()
                    _ = await (frank, minutes)
                    job.setTaskCompleted(success: !Task.isCancelled)
                }
                job.expirationHandler = { work.cancel() }
            }
        }
        // A Scene restoration can start without launch options or a view.
        start()
        return true
    }

    func start() {
        if let bean {
            bean.uploader.wake()
            bean.minutesUploader.wake()
            return
        }
        let directory = URL.applicationSupportDirectory.appending(path: "FrankBean", directoryHint: .isDirectory)
        // Keep existing V1 transfers alive even when the separate routing index is locked.
        // Never assume Bluetooth ownership or select a destination until that index is readable.
        if frankUploader == nil, let store = try? OutboxStore(directory: directory) {
            frankUploader = TwoStageUploader(store: store)
            frankUploader?.start()
        }
        guard let uploader = frankUploader, let minutes = try? MinutesStore(deferChunkCleanup: true) else { return }
        let minutesUploader = MinutesUploader(store: minutes, pairing: uploader.pairing)
        let manager = BeanBLEManager(store: uploader.store, uploader: uploader,
                                     minutesStore: minutes, minutesUploader: minutesUploader)
        bean = manager
        workspace = WorkspaceViewModel(bean: manager, directory: directory)
        minutesUploader.start()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) { start() }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == TwoStageUploader.identifier, let frankUploader {
            frankUploader.handleEvents(completionHandler)
        } else if identifier == MinutesUploader.identifier, let bean {
            bean.minutesUploader.handleEvents(completionHandler)
        } else { completionHandler() }
    }
}

enum FailureNotice {
    static let preference = "notifyOnFailure"
    static func post(_ id: UUID) {
        guard UserDefaults.standard.bool(forKey: preference) else { return }
        let content = UNMutableNotificationContent()
        content.title = "VibeBean"
        content.body = "有一条录音需要你核对，请打开 VibeBean 查看。"
        let request = UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
