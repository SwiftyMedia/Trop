//
//  View+App.swift
//  Trop
//
//  Created by 686udjie on 13/09/2026.
//

import SwiftUI

extension View {
    /// Keeps the mini player's inline layout in sync with this scroll container:
    /// collapsing when scrolled down and restoring when back at the top.
    func miniPlayerTracksScroll() -> some View {
        modifier(MiniPlayerInlineOnScrollModifier())
    }

    /// Registers DetailRoute navigation; pages opened from a `detailZoomSource(_:)` tile zoom out of it, others slide
    func detailRouteDestinations() -> some View {
        modifier(DetailRouteDestinationsModifier())
    }

    /// Marks this tile as the zoom source for its detail page; no-op outside `detailRouteDestinations()`
    func detailZoomSource(_ route: DetailRoute?, cornerRadius: CGFloat = DesignTokens.cardRadius) -> some View {
        modifier(DetailZoomSourceModifier(route: route, cornerRadius: cornerRadius))
    }

    /// Presents a DetailRoute destination in a NavigationStack
    func detailRouteSheet(item: Binding<DetailRoute?>) -> some View {
        self.sheet(item: item) { route in
            NavigationStack {
                DetailRouteDestinationView(route: route)
            }
        }
    }

    /// Standard sheet presentation: detents plus a visible drag indicator.
    func appSheetChrome(_ detents: Set<PresentationDetent> = [.medium, .large]) -> some View {
        presentationDetents(detents)
            .presentationDragIndicator(.visible)
            .themedSheet()
    }
}

// MARK: - Zoom navigation transitions

/// Route ids whose zoom source tile is on screen in this stack; only those zoom, others slide rather than zoom from off screen
/// Plain class so registering a tile doesn't redraw the stack
final class DetailZoomSources {
    /// Counted, as one page can have tiles in two shelves
    private var visible: [String: Int] = [:]

    func contains(_ id: String) -> Bool {
        visible[id] != nil
    }

    func appeared(_ id: String) {
        visible[id, default: 0] += 1
    }

    func disappeared(_ id: String) {
        guard let count = visible[id] else { return }
        visible[id] = count > 1 ? count - 1 : nil
    }
}

extension EnvironmentValues {
    @Entry var detailZoomNamespace: Namespace.ID?
    @Entry var detailZoomSources: DetailZoomSources?
}

private struct DetailRouteDestinationsModifier: ViewModifier {
    @Namespace private var namespace
    @State private var sources = DetailZoomSources()

    func body(content: Content) -> some View {
        content
            .environment(\.detailZoomNamespace, namespace)
            .environment(\.detailZoomSources, sources)
            .navigationDestination(for: DetailRoute.self) { route in
                DetailZoomDestination(route: route, namespace: namespace, zooms: sources.contains(route.id))
            }
    }
}

/// Picks zoom or slide once at push; the source tile leaves the screen next, and switching later would rebuild the page
private struct DetailZoomDestination: View {
    let route: DetailRoute
    let namespace: Namespace.ID
    @State private var zooms: Bool

    init(route: DetailRoute, namespace: Namespace.ID, zooms: Bool) {
        self.route = route
        self.namespace = namespace
        _zooms = State(initialValue: zooms)
    }

    var body: some View {
        if zooms {
            DetailRouteDestinationView(route: route)
                .navigationTransition(.zoom(sourceID: route.id, in: namespace))
        } else {
            DetailRouteDestinationView(route: route)
        }
    }
}

private struct DetailZoomSourceModifier: ViewModifier {
    let route: DetailRoute?
    let cornerRadius: CGFloat

    @Environment(\.detailZoomNamespace) private var namespace
    @Environment(\.detailZoomSources) private var sources

    func body(content: Content) -> some View {
        if let route, let namespace {
            content
                .matchedTransitionSource(id: route.id, in: namespace) { source in
                    source.clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                }
                .onAppear { sources?.appeared(route.id) }
                .onDisappear { sources?.disappeared(route.id) }
        } else {
            content
        }
    }
}
