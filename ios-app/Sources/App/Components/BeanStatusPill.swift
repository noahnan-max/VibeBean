import FrankBeanCore
import SwiftUI

/// Compact top-right hardware capsule; tap to open the half-sheet "我的录音豆".
struct BeanStatusPill: View {
    let bean: BeanBLEManager
    let isOffline: Bool
    let action: () -> Void

    private var machine: CommandStateMachine { bean.store.machine }

    var body: some View {
        Button {
            VibeFeedback.lightImpact()
            action()
        } label: {
            HStack(spacing: 7) {
                BeanGlyph(state: visualState, size: 15)
                Text(labelText)
                    .font(VibeType.caption)
                    .monospacedDigit()
                    .foregroundStyle(VibeColor.ink)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(VibeColor.card)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText)
    }

    private var visualState: BeanVisualState {
        if machine.connection == .ready, let rec = machine.recording {
            return rec.paused ? .paused : .recording
        }
        if bean.scanning || machine.connection == .connecting {
            return .connecting
        }
        if machine.connection == .ready {
            return isOffline ? .attention : .ready
        }
        return .disconnected
    }

    private var labelText: String {
        if machine.connection == .ready, let rec = machine.recording {
            return rec.paused ? "已暂停" : "录音中"
        }
        if bean.scanning { return "查找中" }
        if machine.connection == .connecting { return "连接中" }
        if machine.connection == .ready {
            if let battery = bean.battery {
                return isOffline ? "离线 · \(battery)%" : "豆 \(battery)%"
            }
            return isOffline ? "离线" : "已就绪"
        }
        return "未连接"
    }

    private var borderColor: Color {
        switch visualState {
        case .recording: VibeColor.recordingInk.opacity(0.45)
        case .attention: VibeColor.decisionInk.opacity(0.40)
        default: VibeColor.hairline
        }
    }

    private var accessibilityText: String {
        "我的录音豆，状态：\(labelText)，点击查看电量和录音用途"
    }
}

/// Live recording hero card using Double-Bezel obsidian hardware finish & honest elapsed timer.
struct LiveRecordingBezelCard: View {
    let recording: BeanCommand
    let mode: BeanMode

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let elapsed = max(0, Int(context.date.timeIntervalSince(recording.recordedAt)))
            DoubleBezelCard(darkObsidian: true) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        if recording.paused {
                            Image(systemName: "pause.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(VibeColor.obsidianMuted)
                        } else {
                            BreathingDot(color: VibeColor.recordingInk, size: 8)
                        }
                        Text(recording.paused ? "已暂停" : "正在录音")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.obsidianInk)
                        Text(Self.formatElapsed(elapsed))
                            .font(VibeType.itemTitle)
                            .monospacedDigit()
                            .foregroundStyle(VibeColor.obsidianInk.opacity(0.9))
                        Spacer(minLength: 8)
                        Text(mode == .command ? "交给 Frank" : "只做记录")
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.obsidianInk.opacity(0.85))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.white.opacity(0.12))
                            )
                    }
                    Text(recording.paused
                         ? "录音已暂停，继续或按停后将自动取回完整音频。"
                         : "说完再按一下录音豆即可自动取回，期间无需操作手机。")
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.obsidianMuted)
                }
            }
        }
    }

    private static func formatElapsed(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
