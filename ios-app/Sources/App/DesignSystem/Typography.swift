import SwiftUI

enum VibeType {
    static let displayTitle = Font.system(size: 28, weight: .semibold, design: .default)
    static let sheetTitle = Font.system(size: 20, weight: .semibold, design: .default)
    static let sectionEyebrow = Font.system(size: 12.5, weight: .semibold, design: .default)
    static let itemTitle = Font.system(size: 16, weight: .semibold, design: .default)
    static let body = Font.system(size: 15, weight: .regular, design: .default)
    static let caption = Font.system(size: 13, weight: .medium, design: .default)
    static let micro = Font.system(size: 11.5, weight: .semibold, design: .default)
}

enum VibeSpace {
    static let pageHorizontal: CGFloat = 20
    static let sectionGap: CGFloat = 24
    static let cardPadding: CGFloat = 16
    static let cardRadius: CGFloat = 16
    static let bezelOuterRadius: CGFloat = 22
    static let bezelInset: CGFloat = 5
    static let buttonHeight: CGFloat = 48
    static let compactButtonHeight: CGFloat = 38
    static let minTapTarget: CGFloat = 44
}
