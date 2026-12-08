//
//  HorizontalSection.swift
//  Trop
//
//  Created by 686udjie on 2/07/2026.
//

import SwiftUI

/// Apple Music-style shelf for Home and Explore: a bold header over a per-item snapping row, inset to line up with it
struct HorizontalSection<Content: View>: View {
    let title: String
    var vSpacing: CGFloat = 0
    var contentVerticalPadding: CGFloat = 4
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: vSpacing) {
            NavigationTitleView(title: title)
            ScrollView(.horizontal, showsIndicators: false) {
                content()
                    .scrollTargetLayout()
                    .padding(.vertical, contentVerticalPadding)
            }
            .contentMargins(.horizontal, DesignTokens.screenHPadding, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }
}
