import SwiftUI

/// Machined Double-Bezel card reserved strictly for the primary live hardware / active voice module.
struct DoubleBezelCard<Content: View>: View {
    var darkObsidian: Bool = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(VibeSpace.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VibeSpace.bezelOuterRadius - VibeSpace.bezelInset, style: .continuous)
                .fill(darkObsidian ? VibeColor.obsidianSurface : VibeColor.card)
                .overlay(
                    RoundedRectangle(cornerRadius: VibeSpace.bezelOuterRadius - VibeSpace.bezelInset, style: .continuous)
                        .strokeBorder(
                            darkObsidian ? Color.white.opacity(0.10) : Color.white.opacity(0.65),
                            lineWidth: 0.75
                        )
                )
        )
        .padding(VibeSpace.bezelInset)
        .background(
            RoundedRectangle(cornerRadius: VibeSpace.bezelOuterRadius, style: .continuous)
                .fill(darkObsidian ? Color(red: 0.12, green: 0.12, blue: 0.14) : VibeColor.bezelOuter)
                .overlay(
                    RoundedRectangle(cornerRadius: VibeSpace.bezelOuterRadius, style: .continuous)
                        .strokeBorder(darkObsidian ? Color.white.opacity(0.08) : VibeColor.hairline, lineWidth: 1)
                )
        )
    }
}

/// Clean flat surface container for focused cards and grouped compact lists.
struct VibeSurfaceCard<Content: View>: View {
    var accentBorder: Color? = nil
    var padding: CGFloat = VibeSpace.cardPadding
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VibeSpace.cardRadius, style: .continuous)
                .fill(VibeColor.card)
                .overlay(
                    RoundedRectangle(cornerRadius: VibeSpace.cardRadius, style: .continuous)
                        .strokeBorder(accentBorder ?? VibeColor.hairline, lineWidth: 1)
                )
        )
    }
}

struct VibeHairline: View {
    var inset: CGFloat = 0
    var body: some View {
        Rectangle()
            .fill(VibeColor.hairline)
            .frame(height: 1 / UIScreen.main.scale)
            .padding(.leading, inset)
    }
}

enum VibeBadgeStyle {
    case neutral, cobalt, decision, danger, settled
}

struct VibeBadge: View {
    let text: String
    var style: VibeBadgeStyle = .neutral

    var body: some View {
        Text(text)
            .font(VibeType.micro)
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(background)
            )
    }

    private var foreground: Color {
        switch style {
        case .neutral: VibeColor.inkSecondary
        case .cobalt: VibeColor.cobalt
        case .decision: VibeColor.decisionInk
        case .danger: VibeColor.recordingInk
        case .settled: VibeColor.settledInk
        }
    }

    private var background: Color {
        switch style {
        case .neutral: VibeColor.subtle
        case .cobalt: VibeColor.cobaltTint
        case .decision: VibeColor.decisionTint
        case .danger: VibeColor.recordingTint
        case .settled: VibeColor.settledTint
        }
    }
}

/// Minimal four-stage horizontal progress rail matching Frank desktop task semantics.
struct TaskProgressRail: View {
    let stage: Int // 1...4
    var isWarning: Bool = false
    var isSettled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(1...4, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(segmentColor(for: index))
                    .frame(height: 3)
            }
        }
        .accessibilityHidden(true)
    }

    private func segmentColor(for index: Int) -> Color {
        if isSettled { return VibeColor.settledInk }
        if index < stage { return VibeColor.ink }
        if index == stage { return isWarning ? VibeColor.decisionInk : VibeColor.cobalt }
        return VibeColor.hairline
    }
}

enum BeanVisualState: Equatable {
    case ready, disconnected, connecting, recording, paused, syncing, attention
}

/// Bespoke geometric pebble-bean hardware symbol echoing Concept 1 (Obsidian Bean + 3 optical pills).
struct BeanGlyph: View {
    let state: BeanVisualState
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            Capsule(style: .continuous)
                .fill(fillColor)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: state == .disconnected ? 1.5 : 0.75)
                )
                .frame(width: size * 0.78, height: size)
                .rotationEffect(.degrees(16))

            innerMark
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var innerMark: some View {
        switch state {
        case .ready:
            HStack(spacing: size * 0.08) {
                Capsule().fill(VibeColor.card).frame(width: size * 0.10, height: size * 0.28)
                Capsule().fill(VibeColor.sapphireGlow).frame(width: size * 0.12, height: size * 0.44)
                Capsule().fill(VibeColor.card).frame(width: size * 0.10, height: size * 0.28)
            }
        case .recording:
            Circle()
                .fill(VibeColor.recordingInk)
                .frame(width: size * 0.34, height: size * 0.34)
        case .paused:
            HStack(spacing: size * 0.10) {
                Capsule().fill(VibeColor.card).frame(width: size * 0.11, height: size * 0.36)
                Capsule().fill(VibeColor.card).frame(width: size * 0.11, height: size * 0.36)
            }
        case .connecting, .syncing:
            Circle()
                .trim(from: 0.1, to: 0.8)
                .stroke(VibeColor.cobalt, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .frame(width: size * 0.42, height: size * 0.42)
        case .attention:
            Circle()
                .fill(VibeColor.decisionInk)
                .frame(width: size * 0.32, height: size * 0.32)
        case .disconnected:
            Rectangle()
                .fill(VibeColor.inkTertiary)
                .frame(width: size * 0.52, height: 1.4)
                .rotationEffect(.degrees(-32))
        }
    }

    private var fillColor: Color {
        switch state {
        case .disconnected: return .clear
        case .connecting, .syncing: return VibeColor.subtle
        case .recording: return VibeColor.obsidianSurface
        default: return VibeColor.ink
        }
    }

    private var strokeColor: Color {
        switch state {
        case .disconnected: return VibeColor.inkTertiary
        case .recording: return VibeColor.recordingInk.opacity(0.6)
        default: return VibeColor.hairline
        }
    }
}

/// Frank persona avatar used consistently in replies and escalation cards.
struct FrankAvatarBadge: View {
    var size: CGFloat = 24

    var body: some View {
        Image("FrankAvatar")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .strokeBorder(VibeColor.hairline, lineWidth: 0.5)
            )
            .accessibilityHidden(true)
    }
}

/// Honest breathing crimson indicator for active hardware recording (never fake audio waveform).
struct BreathingDot: View {
    var color: Color = VibeColor.recordingInk
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .scaleEffect(pulsing ? 0.78 : 1.0)
            .opacity(pulsing ? 0.42 : 1.0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
            .accessibilityHidden(true)
    }
}
