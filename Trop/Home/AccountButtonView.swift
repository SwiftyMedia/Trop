//
//  AccountButtonView.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import SwiftUI

struct AccountButtonView: View {
    var isLoggedIn: Bool
    var accountImageUrl: String?
    var size: CGFloat = 28
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            if isLoggedIn {
                AsyncImageView(url: accountImageUrl)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                fallback
            }
        }
        .buttonStyle(.plain)
    }

    private var fallback: some View {
        Circle()
            .fill(Color.themed(\.fill, else: Color(.systemGray4)))
            .frame(width: size, height: size)
            .overlay(
                Text("T")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
            )
    }
}
