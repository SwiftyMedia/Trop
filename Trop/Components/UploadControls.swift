//
//  UploadControls.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import SwiftUI

/// Picks audio files to upload; a spinner while uploads are going, still tappable to queue more
struct UploadToolbarButton: View {
    @Binding var showPicker: Bool
    @State private var uploads = UploadLibrary.shared

    var body: some View {
        Button {
            showPicker = true
        } label: {
            if let status = uploads.statusText {
                ProgressView()
                    .accessibilityLabel(status)
            } else {
                Label("Upload", systemImage: "icloud.and.arrow.up")
            }
        }
    }
}

/// An empty Uploaded playlist: why, when fetching failed, else a prompt to upload some
struct UploadsEmptyState: View {
    let message: String?
    @Binding var showPicker: Bool
    let onRetry: () -> Void

    @Environment(\.settingsStore) private var settings
    @State private var uploads = UploadLibrary.shared

    var body: some View {
        ScrollView {
            Group {
                if let message {
                    ContentUnavailableView {
                        Label("Uploaded", systemImage: "exclamationmark.icloud")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Retry", action: onRetry)
                            .buttonStyle(.borderedProminent)
                            .tint(settings.accentColor)
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Uploads Yet", systemImage: "icloud.and.arrow.up")
                    } description: {
                        Text("Upload MP3, M4A, FLAC, OGG, Opus or WMA files under 300 MB to your YouTube Music library.")
                    } actions: {
                        uploadButton
                    }
                }
            }
            .containerRelativeFrame(.vertical)
        }
    }

    /// Shows progress while files send and process, since the top bar has no upload button here
    private var uploadButton: some View {
        Button {
            showPicker = true
        } label: {
            HStack(spacing: 8) {
                if let status = uploads.statusText {
                    ProgressView()
                        .tint(.white)
                    Text(status)
                } else {
                    Text("Upload Files")
                }
            }
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(settings.accentColor)
    }
}

extension View {
    /// The upload file picker plus the toast that reports each upload
    @ViewBuilder
    func uploadControls(showPicker: Binding<Bool>, enabled: Bool = true) -> some View {
        if enabled {
            modifier(UploadControlsModifier(showPicker: showPicker))
        } else {
            self
        }
    }
}

private struct UploadControlsModifier: ViewModifier {
    @Binding var showPicker: Bool
    @State private var uploads = UploadLibrary.shared

    func body(content: Content) -> some View {
        content
            .fileImporter(
                isPresented: $showPicker,
                allowedContentTypes: UploadLibrary.uploadTypes,
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    uploads.upload(urls)
                case .failure(let error):
                    Log.uploadLibrary.error("File picker failed: \(error.localizedDescription)")
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = uploads.notice {
                    UploadNoticeView(notice: notice)
                        .id(notice.id)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: uploads.notice)
    }
}

private struct UploadNoticeView: View {
    let notice: UploadLibrary.Notice

    var body: some View {
        Text(notice.text)
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 24)
            .padding(.bottom, 96)
            .onAppear { AccessibilityNotification.Announcement(notice.text).post() }
    }
}

/// "Delete Upload" for one of the account's uploads, confirmed first since it can't be undone
struct DeleteUploadRow: View {
    let song: SongItem
    let onDeleted: () -> Void

    @State private var confirming = false
    @State private var deleting = false
    @State private var failed = false

    var body: some View {
        MenuRow(icon: "trash", title: "Delete Upload", destructive: true) {
            failed = false
            confirming = true
        }
        .disabled(deleting)
        .alert("Delete this upload from YouTube Music?", isPresented: $confirming) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(failed ? "Delete failed" : "This action cannot be undone.")
        }
    }

    private func delete() {
        deleting = true
        Task {
            let deleted = await UploadLibrary.shared.delete(song)
            deleting = false
            if deleted {
                onDeleted()
            } else {
                failed = true
                confirming = true
            }
        }
    }
}
