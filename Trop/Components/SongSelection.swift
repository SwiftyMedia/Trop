//
//  SongSelection.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI

/// Batch actions for multi-select in playlists, history, downloads and the queue
@MainActor
private enum SongBatch {
    /// Inserts the songs after the current one, in order
    static func playNext(_ songs: [SongItem]) {
        guard !songs.isEmpty else { return }
        let np = NowPlaying.shared
        if np.queueSongs.isEmpty {
            PlaybackQueue.play(songs, log: Log.nowPlaying, context: "batchPlayNext")
            return
        }
        let insertIndex = min(np.queueIndex + 1, np.queueSongs.count)
        np.queueSongs.insert(contentsOf: songs, at: insertIndex)
        np.repairQueueIndex()
        np.persistQueueState()
    }

    static func download(_ songs: [SongItem]) {
        let manager = DownloadManager.shared
        // A playlist can hold a song twice; one download each
        var queued = Set<String>()
        let pending = songs.filter {
            !manager.isDownloaded(videoId: $0.videoId) && queued.insert($0.videoId).inserted
        }
        guard !pending.isEmpty else { return }
        for song in pending {
            Task { await manager.download(song: song) }
        }
    }
}

extension Set {
    /// Inserts `member`, or removes it if already present
    mutating func toggle(_ member: Element) {
        if remove(member) == nil {
            insert(member)
        }
    }
}

// MARK: - Rows

/// Round check in front of a selectable row, done the way Aidoku does it: UIKit, with the checkmark always in place
private struct SelectionCheckmark: UIViewRepresentable {
    @Environment(\.settingsStore) private var settings
    let isSelected: Bool

    private let diameter: CGFloat = 21

    func makeUIView(context: Context) -> SelectionCheckView {
        let view = SelectionCheckView()
        view.fillColor = UIColor(settings.accentColor)
        view.setSelected(isSelected, animated: false)
        return view
    }

    func updateUIView(_ view: SelectionCheckView, context: Context) {
        view.fillColor = UIColor(settings.accentColor)
        view.setSelected(isSelected, animated: true)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectionCheckView, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }
}

/// Grey ring when unpicked; picked fills with the accent at once and draws a white checkmark on
/// Unpicking makes the checkmark disappear while the fill fades out
final class SelectionCheckView: UIView {
    private let ring = UIView()
    private let fill = UIView()
    private let checkmark = UIImageView(
        image: UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
    )
    private var isSelected = false

    var fillColor: UIColor = .tintColor {
        didSet { fill.backgroundColor = fillColor }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        ring.layer.borderColor = UIColor.systemGray3.cgColor
        ring.layer.borderWidth = 1.5
        fill.backgroundColor = fillColor
        fill.isHidden = true
        checkmark.tintColor = .white
        checkmark.contentMode = .scaleAspectFit
        checkmark.isHidden = true
        // Starts drawn off, or the first draw-on doesn't animate
        checkmark.addSymbolEffect(.disappear, animated: false)
        [ring, fill, checkmark].forEach(addSubview)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ring.frame = bounds
        fill.frame = bounds
        ring.layer.cornerRadius = bounds.width / 2
        fill.layer.cornerRadius = bounds.width / 2
        let side = bounds.width * 2 / 3
        checkmark.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        fill.layer.removeAllAnimations()
        if selected {
            fill.alpha = 1
            fill.isHidden = false
            checkmark.isHidden = false
            checkmark.addSymbolEffect(.drawOn, animated: animated)
            return
        }
        checkmark.addSymbolEffect(.disappear, animated: animated)
        guard animated else {
            hideFill()
            return
        }
        UIView.animate(withDuration: CATransaction.animationDuration() / 2) {
            self.fill.alpha = 0
        } completion: { finished in
            if finished { self.hideFill() }
        }
    }

    private func hideFill() {
        checkmark.isHidden = true
        fill.isHidden = true
        fill.alpha = 1
    }
}

extension EnvironmentValues {
    /// True inside a `SelectableRow`: rows hide their trailing buttons
    @Entry var isRowSelectionActive = false
    /// True when that row is picked; unpicked rows dim their artwork
    @Entry var isRowSelected = false
}

extension View {
    /// Dims row artwork while in select mode but not picked
    func selectionDimmedArtwork(active: Bool, selected: Bool) -> some View {
        opacity(active && !selected ? 0.5 : 1)
            .animation(.easeOut(duration: 0.2), value: selected)
            .animation(.easeOut(duration: 0.2), value: active)
    }
}

/// Wraps a song row for selection: checkmark in front, a faint accent wash when picked, and a tap anywhere toggles instead of playing
struct SelectableRow<Content: View>: View {
    @Environment(\.settingsStore) private var settings
    let isSelected: Bool
    let onToggle: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            SelectionCheckmark(isSelected: isSelected)
                .padding(.leading, 18)
                .padding(.trailing, 2)
            content()
                .environment(\.isRowSelectionActive, true)
                .environment(\.isRowSelected, isSelected)
                .allowsHitTesting(false)
        }
        .background(settings.accentColor.opacity(isSelected ? 0.15 : 0))
        .animation(.easeOut(duration: 0.2), value: isSelected)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Chrome

/// Tells the root view a screen is selecting, so it hides the mini player with the tab bar (Files-app pattern)
@MainActor
@Observable
final class SelectionChromeState {
    static let shared = SelectionChromeState()

    var isSelecting = false

    private init() {}
}

/// Shared animation so the tab bar, mini player and selection toolbar swap places together
enum SelectionAnimation {
    static let swap = Animation.spring(response: 0.38, dampingFraction: 0.86)
}

/// Select-mode texts, worded like Photos and Files
enum SelectionTitle {
    /// Navigation title: "Select Songs" until something is picked, then "3 Selected"
    static func text(count: Int) -> Text {
        count == 0 ? Text("Select Songs") : Text("\(count) Selected")
    }

    static func songCount(_ count: Int) -> Text {
        count == 1 ? Text("1 song selected") : Text("\(count) songs selected")
    }
}

/// Done and Select All for a screen's `.toolbar` while selecting
struct SelectionTopBarItems<ID: Hashable>: ToolbarContent {
    let selection: Binding<Set<ID>>
    /// What Select All picks: the rows on screen, so a search narrows it
    let selectableIDs: [ID]
    let onDone: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            SelectionDoneButton(action: onDone)
        }
        ToolbarItem(placement: .topBarLeading) {
            let ids = Set(selectableIDs)
            let allSelected = !ids.isEmpty && ids.isSubset(of: selection.wrappedValue)
            Button(allSelected ? "Deselect All" : "Select All") {
                if allSelected {
                    selection.wrappedValue.subtract(ids)
                } else {
                    selection.wrappedValue.formUnion(ids)
                }
            }
        }
    }
}

/// The system Done (confirm) button: a prominent glass checkmark in the accent colour
private struct SelectionDoneButton: View {
    @Environment(\.settingsStore) private var settings
    let action: () -> Void

    var body: some View {
        Button("Done", systemImage: "checkmark", role: .confirm, action: action)
            .tint(settings.accentColor)
    }
}

extension View {
    /// Files-style select mode: hides the back button, tab bar and mini player and puts batch actions in the bottom toolbar
    /// Leaving the screen ends select mode
    func songSelectionToolbar(
        isSelecting: Bool,
        songs: [SongItem],
        removeTitle: String? = nil,
        removeIcon: String = "trash",
        onRemove: (() -> Void)? = nil,
        onFinish: @escaping () -> Void
    ) -> some View {
        modifier(SongSelectionToolbarModifier(
            isSelecting: isSelecting,
            songs: songs,
            removeTitle: removeTitle,
            removeIcon: removeIcon,
            onRemove: onRemove,
            onFinish: onFinish
        ))
    }

    /// Asks before running the destructive batch action
    fileprivate func selectionRemoveConfirmation(
        _ title: String,
        isPresented: Binding<Bool>,
        count: Int,
        onConfirm: @escaping () -> Void
    ) -> some View {
        confirmationDialog(Text(LocalizedStringKey(title)), isPresented: isPresented, titleVisibility: .visible) {
            Button(LocalizedStringKey(title), role: .destructive, action: onConfirm)
            Button("Cancel", role: .cancel) {}
        } message: {
            SelectionTitle.songCount(count)
        }
    }
}

private struct SongSelectionToolbarModifier: ViewModifier {
    let isSelecting: Bool
    let songs: [SongItem]
    let removeTitle: String?
    let removeIcon: String
    let onRemove: (() -> Void)?
    let onFinish: () -> Void

    @State private var showPlaylistPicker = false
    @State private var confirmRemove = false

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(isSelecting)
            .toolbar(isSelecting ? .hidden : .automatic, for: .tabBar)
            .toolbar {
                if isSelecting {
                    actionItems
                }
            }
            .onChange(of: isSelecting) { _, newValue in
                SelectionChromeState.shared.isSelecting = newValue
            }
            .onDisappear {
                // A link can push another screen; coming back mid-selection would put the mini player over the toolbar
                guard isSelecting else { return }
                SelectionChromeState.shared.isSelecting = false
                onFinish()
            }
            .sheet(isPresented: $showPlaylistPicker, onDismiss: onFinish) {
                AddSongToPlaylistSheet(songs: songs)
            }
    }

    @ToolbarContentBuilder
    private var actionItems: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                SongBatch.playNext(songs)
                onFinish()
            } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            .disabled(songs.isEmpty)

            Button {
                showPlaylistPicker = true
            } label: {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
            .disabled(songs.isEmpty)

            Button {
                SongBatch.download(songs)
                onFinish()
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .disabled(songs.isEmpty)
        }

        if let removeTitle, let onRemove {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                // Attached to the button so the dialog pops over from it
                Button(role: .destructive) {
                    confirmRemove = true
                } label: {
                    Label(LocalizedStringKey(removeTitle), systemImage: removeIcon)
                }
                .tint(.red)
                .disabled(songs.isEmpty)
                .selectionRemoveConfirmation(removeTitle, isPresented: $confirmRemove, count: songs.count, onConfirm: onRemove)
            }
        }
    }
}

/// Inline selection actions for the queue in the full player, in place of the transport controls (no tab bar there)
struct SongSelectionActionBar: View {
    let songs: [SongItem]
    /// Title for the remove action ("Remove", "Delete Downloads"…); nil hides it
    var removeTitle: String?
    var onRemove: (() -> Void)?
    /// Leaves select mode
    let onFinish: () -> Void
    /// Replaces the default "insert after the current song"; the queue moves its own entries instead of copying
    var playNextAction: (() -> Void)?

    @State private var showPlaylistPicker = false
    @State private var confirmRemove = false

    var body: some View {
        VStack(spacing: 10) {
            SelectionTitle.songCount(songs.count)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.7))
                .contentTransition(.numericText())
                .animation(.snappy, value: songs.count)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    action(icon: "text.insert", title: "Play Next") {
                        if let playNextAction {
                            playNextAction()
                        } else {
                            SongBatch.playNext(songs)
                        }
                        onFinish()
                    }
                    action(icon: "text.badge.plus", title: "Add to Playlist") {
                        showPlaylistPicker = true
                    }
                    action(icon: "arrow.down.circle", title: "Download") {
                        SongBatch.download(songs)
                        onFinish()
                    }
                    if let removeTitle, onRemove != nil {
                        action(icon: "trash", title: removeTitle, destructive: true) {
                            confirmRemove = true
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .disabled(songs.isEmpty)
        .sheet(isPresented: $showPlaylistPicker, onDismiss: onFinish) {
            AddSongToPlaylistSheet(songs: songs)
        }
        .selectionRemoveConfirmation(removeTitle ?? "Remove", isPresented: $confirmRemove, count: songs.count) {
            onRemove?()
        }
    }

    private func action(
        icon: String,
        title: String,
        destructive: Bool = false,
        perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                Text(LocalizedStringKey(title))
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(destructive ? Color.red : Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(songs.isEmpty ? 0.45 : 1)
    }
}

// MARK: - Two-finger drag to select

/// On-screen row frames for two-finger drag hit testing; a plain class so scroll updates don't re-render anything
final class SelectionRowFrames {
    /// Tracks each frame's row view, so a plain row disappearing after its selectable twin registered can't clear the frame
    private var frames: [AnyHashable: (frame: CGRect, owner: ObjectIdentifier)] = [:]

    func set(_ frame: CGRect, for id: AnyHashable, owner: ObjectIdentifier) {
        frames[id] = (frame, owner)
    }

    func remove(_ id: AnyHashable, owner: ObjectIdentifier) {
        if frames[id]?.owner == owner {
            frames[id] = nil
        }
    }

    /// The row whose vertical extent contains `point`
    func id(at point: CGPoint) -> AnyHashable? {
        frames.first { $0.value.frame.minY <= point.y && point.y < $0.value.frame.maxY }?.key
    }
}

extension EnvironmentValues {
    @Entry var selectionRowFrames: SelectionRowFrames?
}

extension View {
    /// Registers this row with the surrounding `twoFingerSelection` container
    func selectionRowFrame(_ id: some Hashable) -> some View {
        modifier(SelectionRowFrameModifier(id: AnyHashable(id)))
    }

    /// Files-style trigger: a two-finger drag enters select mode and selects every row from the first to the current one
    /// Starting on a selected row deselects instead
    func twoFingerSelection<ID: Hashable>(
        order: [ID],
        selection: Binding<Set<ID>>,
        isSelecting: Bool,
        canSelect: @escaping (ID) -> Bool = { _ in true },
        onBegin: @escaping () -> Void
    ) -> some View {
        modifier(TwoFingerSelectionModifier(
            order: order,
            selection: selection,
            isSelecting: isSelecting,
            canSelect: canSelect,
            onBegin: onBegin
        ))
    }
}

private struct SelectionRowFrameModifier: ViewModifier {
    @Environment(\.selectionRowFrames) private var frames
    let id: AnyHashable

    /// Identifies this row view in `SelectionRowFrames`
    private final class Owner {}
    @State private var owner = Owner()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                frames?.set(frame, for: id, owner: ObjectIdentifier(owner))
            }
            .onDisappear {
                frames?.remove(id, owner: ObjectIdentifier(owner))
            }
    }
}

private struct TwoFingerSelectionModifier<ID: Hashable>: ViewModifier {
    let order: [ID]
    @Binding var selection: Set<ID>
    let isSelecting: Bool
    let canSelect: (ID) -> Bool
    let onBegin: () -> Void

    @State private var frames = SelectionRowFrames()
    @State private var anchor: ID?
    @State private var baseline: Set<ID> = []
    @State private var isAdding = true

    func body(content: Content) -> some View {
        content
            .environment(\.selectionRowFrames, frames)
            .gesture(TwoFingerPanGesture(
                onBegan: began(at:),
                onChanged: moved(to:),
                onEnded: { anchor = nil }
            ))
            .accessibilityAction(named: Text("Select Songs")) {
                if !isSelecting { onBegin() }
            }
    }

    private func row(at point: CGPoint) -> ID? {
        frames.id(at: point)?.base as? ID
    }

    private func began(at point: CGPoint) {
        let wasSelecting = isSelecting
        if !wasSelecting {
            onBegin()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        baseline = wasSelecting ? selection : []
        guard let id = row(at: point), canSelect(id) else {
            anchor = nil
            return
        }
        anchor = id
        isAdding = !baseline.contains(id)
        apply(through: id)
    }

    private func moved(to point: CGPoint) {
        guard anchor != nil, let id = row(at: point) else { return }
        apply(through: id)
    }

    private func apply(through current: ID) {
        guard let anchor,
              let start = order.firstIndex(of: anchor),
              let end = order.firstIndex(of: current) else { return }
        let range = Set(order[min(start, end)...max(start, end)].filter(canSelect))
        let updated = isAdding ? baseline.union(range) : baseline.subtracting(range)
        guard updated != selection else { return }
        selection = updated
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

/// Exactly-two-finger pan that takes over from the scroll view once it begins, so the list stops scrolling
private struct TwoFingerPanGesture: UIGestureRecognizerRepresentable {
    let onBegan: (CGPoint) -> Void
    let onChanged: (CGPoint) -> Void
    let onEnded: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let point = context.converter.location(in: .global)
        switch recognizer.state {
        case .began:
            context.coordinator.stopScrolling()
            onBegan(point)
        case .changed:
            onChanged(point)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var scrollPan: UIGestureRecognizer?

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if otherGestureRecognizer is UIPanGestureRecognizer, otherGestureRecognizer.view is UIScrollView {
                scrollPan = otherGestureRecognizer
            }
            return true
        }

        /// Cancels the scroll view's pan so two fingers select instead of scrolling
        func stopScrolling() {
            guard let scrollPan, scrollPan.isEnabled else { return }
            scrollPan.isEnabled = false
            scrollPan.isEnabled = true
        }
    }
}
