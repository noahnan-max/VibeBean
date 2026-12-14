import FrankBeanCore
import SwiftUI

/// Primary 3-Tab shell for VibeBean ("此刻" / "任务" / "录音") with persistent hardware pill, quick dispatch & 5s undo toast.
struct AppShell: View {
    let vm: WorkspaceViewModel

    enum Tab: Hashable {
        case now
        case tasks
        case recordings

        var headerTitle: String {
            switch self {
            case .now: "VibeBean"
            case .tasks: "任务"
            case .recordings: "录音"
            }
        }
    }

    @State private var selectedTab: Tab = .now
    @State private var showDeviceSheet = false
    @State private var showSettingsSheet = false
    @State private var showOnboardingSheet = false
    @State private var showQuickDispatchSheet = false
    @State private var selectedItem: ItemSelection?
    @State private var selectedCommandId: String?

    private struct ItemSelection: Identifiable {
        let item: UnifiedItem
        var id: String { item.itemRef }
    }

    private struct CommandSelection: Identifiable {
        let id: String
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                tabPage(title: Tab.now.headerTitle) {
                    NowView(
                        vm: vm,
                        onOpenDevice: { showDeviceSheet = true },
                        onOpenOnboarding: { showOnboardingSheet = true },
                        onOpenSettings: { showSettingsSheet = true },
                        onOpenQuickDispatch: { showQuickDispatchSheet = true },
                        onSwitchToTasks: { selectedTab = .tasks },
                        onSelectItem: { selectedItem = ItemSelection(item: $0) },
                        onSelectCommand: { selectedCommandId = $0 }
                    )
                }
                .tabItem {
                    Label("此刻", systemImage: "dot.radiowaves.left.and.right")
                }
                .tag(Tab.now)
                .badge(decisionBadgeCount)

                tabPage(title: Tab.tasks.headerTitle) {
                    TasksView(
                        vm: vm,
                        onSelectItem: { selectedItem = ItemSelection(item: $0) }
                    )
                }
                .tabItem {
                    Label("任务", systemImage: "checklist")
                }
                .tag(Tab.tasks)

                tabPage(title: Tab.recordings.headerTitle) {
                    RecordingsView(
                        vm: vm,
                        onSelectCommand: { selectedCommandId = $0 }
                    )
                }
                .tabItem {
                    Label("录音", systemImage: "waveform")
                }
                .tag(Tab.recordings)
            }
            .tint(VibeColor.cobalt)

            if let toast = vm.undoToast {
                HStack(spacing: 14) {
                    Text(toast.message)
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.toastForeground)
                        .lineLimit(1)
                    Button("撤销") {
                        VibeFeedback.mediumImpact()
                        Task { await vm.executeUndo() }
                    }
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.sapphireGlow)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(
                    Capsule(style: .continuous)
                        .fill(VibeColor.toastBackground)
                )
                .padding(.bottom, 64)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let banner = vm.bannerMessage {
                Text(banner)
                    .font(VibeType.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(VibeColor.toastForeground)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 18).fill(VibeColor.toastBackground))
                    .padding(.horizontal, VibeSpace.pageHorizontal)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(VibeMotion.snappy, value: vm.bannerMessage)
        .animation(VibeMotion.snappy, value: vm.undoToast)
        .sheet(isPresented: $showDeviceSheet) {
            DeviceSheetView(
                vm: vm,
                onOpenSettings: { showSettingsSheet = true },
                onOpenOnboarding: { showOnboardingSheet = true }
            )
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsView(vm: vm)
        }
        .sheet(isPresented: $showOnboardingSheet) {
            OnboardingView(vm: vm)
        }
        .sheet(isPresented: $showQuickDispatchSheet) {
            QuickDispatchSheet(vm: vm)
        }
        .sheet(item: $selectedItem) { selection in
            TaskDetailSheet(
                item: selection.item,
                vm: vm,
                onSelectCommand: { cmdId in
                    selectedCommandId = cmdId
                }
            )
        }
        .sheet(item: Binding(
            get: { selectedCommandId.map(CommandSelection.init(id:)) },
            set: { selectedCommandId = $0?.id }
        )) { selection in
            RecordingDetailSheet(
                commandId: selection.id,
                vm: vm,
                onSelectItem: { item in
                    selectedItem = ItemSelection(item: item)
                }
            )
        }
    }

    private var decisionBadgeCount: Int {
        let decisions = vm.decisionItems.count
        let approvals = vm.approvalSummary?.available == true ? (vm.approvalSummary?.pendingCount ?? 0) : 0
        return decisions + approvals
    }

    private func tabPage<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        BeanStatusPill(bean: vm.bean, isOffline: vm.isOffline) {
                            showDeviceSheet = true
                        }
                    }
                }
        }
    }
}
