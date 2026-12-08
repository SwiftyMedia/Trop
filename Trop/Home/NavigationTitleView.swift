//
//  NavigationTitleView.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import SwiftUI

/// Apple Music-style shelf header: a bold title above the shelf
struct NavigationTitleView: View {
    var title: String

    var body: some View {
        Text(LocalizedStringKey(title))
            .font(.title2.bold())
            .foregroundStyle(.primary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.screenHPadding)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}
