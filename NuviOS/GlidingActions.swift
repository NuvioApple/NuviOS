#if !os(tvOS)
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One button in a `GlidingActions` row.
struct GlidingAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    var isProminent = false
    /// Faces shown in place of the icon, for the cast button. Holding it, or a
    /// right-click, offers the same people by name.
    var people: [CastMember] = []
    var openPerson: ((CastMember) -> Void)?
    let perform: () -> Void
}

/// The television's row of actions for a pointer or a finger: round icons, one
/// of them open to show its word, and a single highlight that glides between
/// them.
///
/// On the Mac the highlight follows the pointer. On a phone it follows a finger
/// slid along the row, and letting go chooses, as in the system's tab bar.
/// The Mac's row is all icons until the pointer is on one, and again once it
/// leaves. A phone, with nothing to hover, keeps the first action open.
///
/// Every open button is the same width, so the row never changes size and
/// nothing slides out from under the pointer.
struct GlidingActions: View {
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let actions: [GlidingAction]
    /// Room for the longest word in the row.
    var openWidth: CGFloat = 146

    private let side: CGFloat = 46
    private let gap: CGFloat = 8

    @State private var openID: String?
    /// Which way the highlight last set off; its front edge leads.
    @State private var movesForward = true
    @State private var isTracking = false
    @State private var settle: Task<Void, Never>?
    /// The button being held has its people listed.
    @State private var listsPeople = false

    private var openIndex: Int? {
        if let index = actions.firstIndex(where: { $0.id == openID }) { return index }
        #if os(macOS)
        return nil
        #else
        return actions.isEmpty ? nil : 0
        #endif
    }
    private var rowWidth: CGFloat {
        openWidth + CGFloat(max(actions.count - 1, 0)) * (side + gap)
    }

    private var spring: Animation {
        if reduceMotion { return .easeOut(duration: 0.15) }
        #if os(macOS)
        // A pointer crosses several buttons in one sweep, so no bounce to
        // still be settling when the next one opens.
        return .smooth(duration: 0.26)
        #else
        return .spring(duration: 0.34, bounce: 0.2)
        #endif
    }
    private var leadingEdge: Animation { edge(isFront: !movesForward) }
    private var trailingEdge: Animation { edge(isFront: movesForward) }

    private func edge(isFront: Bool) -> Animation {
        #if os(macOS)
        // Exactly with the button: under a pointer, a highlight arriving apart
        // from its word reads as jitter.
        return spring
        #else
        return reduceMotion ? spring : .spring(duration: isFront ? 0.24 : 0.42, bounce: 0.16)
        #endif
    }

    var body: some View {
        HStack(spacing: gap) {
            ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                button(action, isOpen: index == openIndex)
            }
        }
        .animation(spring, value: openIndex)
        .frame(width: rowWidth, height: side)
        .background { highlight }
        .contentShape(.rect)
        #if os(macOS)
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let point):
                if let id = action(at: point.x) { open(id) }
            case .ended:
                // The list hangs from the open button, so that stays open.
                if !listsPeople { openID = nil }
            }
        }
        #else
        .gesture(SlideGesture(
            onMove: { point in
                settle?.cancel()
                isTracking = true
                if let id = action(at: point.x) { open(id) }
            },
            onEnd: { point in
                isTracking = false
                // Sliding off the row, up or down, is changing one's mind.
                if let point, (-50...(side + 50)).contains(point.y) {
                    if let openIndex { actions[openIndex].perform() }
                    rest(after: 1.2)
                } else {
                    rest(after: 0)
                }
            }
        ))
        .sensoryFeedback(.selection, trigger: openID) { _, _ in isTracking }
        #endif
        .animation(spring, value: actions.map(\.id))
    }

    private func button(_ action: GlidingAction, isOpen: Bool) -> some View {
        Button {
            #if os(iOS)
            open(action.id)
            rest(after: 1.2)
            #else
            // Letting go after a hold isn't a click.
            if listsPeople, !action.people.isEmpty { return }
            #endif
            action.perform()
        } label: {
            face(action, isOpen: isOpen)
                .frame(width: isOpen ? openWidth : side, height: side)
                .background { glass(isProminent: action.isProminent).opacity(isOpen ? 0 : 1) }
                .contentShape(.capsule)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(action.title)
        #if os(macOS)
        .modifier(CastMenu(people: action.people, open: action.openPerson, isListed: $listsPeople))
        .onChange(of: listsPeople) { _, isListed in
            if !isListed { openID = nil }
        }
        #endif
    }

    /// The lead's face while closed; open, the next two slide out from behind.
    private func faces(_ people: [CastMember], isOpen: Bool) -> some View {
        HStack(spacing: -16) {
            ForEach(Array(people.prefix(isOpen ? 3 : 1).enumerated()), id: \.element.id) { index, member in
                CastFace(member: member, size: 34)
                    .overlay { Circle().strokeBorder(.black.opacity(0.45), lineWidth: 1.5) }
                    .zIndex(Double(-index))
                    .transition(.opacity)
            }
        }
    }

    private func face(_ action: GlidingAction, isOpen: Bool) -> some View {
        let openColor: Color = action.isProminent ? palette.onAccent : .black
        let wordTransition: AnyTransition = reduceMotion ? .opacity : AnyTransition(.blurReplace)

        return HStack(spacing: isOpen ? 8 : 0) {
            if action.people.isEmpty {
                Image(systemName: action.icon)
                    .font(.system(size: 17, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
            } else {
                faces(action.people, isOpen: isOpen)
            }
            if isOpen {
                Text(action.title)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .transition(wordTransition)
            }
        }
        // Ahead of the glide, so nothing is white on the white highlight.
        .animation(.easeOut(duration: 0.1)) {
            $0.foregroundStyle(isOpen ? openColor : Color.white)
        }
    }

    /// The main action stays the brighter one while it is only an icon.
    private func glass(isProminent: Bool) -> some View {
        Color.clear
            .glassEffect(.regular, in: .capsule)
            .overlay { Capsule().fill(.white.opacity(isProminent ? 0.32 : 0)) }
            .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
    }

    /// On a phone each end has its own spring, the front one quicker, so the
    /// highlight stretches as it sets off and gathers itself as it lands.
    private var highlight: some View {
        ZStack {
            if let openIndex {
                let start = CGFloat(openIndex) * (side + gap)
                let end = CGFloat(actions.count - 1 - openIndex) * (side + gap)
                NuvioRowHighlight(isProminent: actions[openIndex].isProminent)
                    .animation(spring, value: openIndex)
                    .padding(.leading, start)
                    .animation(leadingEdge, value: openIndex)
                    .padding(.trailing, end)
                    .animation(trailingEdge, value: openIndex)
                    // From nothing open, it widens out of the icon with it.
                    .transition(WidenTransition(
                        from: side / openWidth,
                        anchor: UnitPoint(x: (start + openWidth / 2) / rowWidth, y: 0.5)
                    ))
            }
        }
        .frame(width: rowWidth, height: side)
        .animation(spring, value: openIndex)
        .allowsHitTesting(false)
    }

    /// The action under a point, or nil in the gaps, where the highlight stays.
    private func action(at x: CGFloat) -> String? {
        // With nothing open the icons sit centred, so each one opens about its
        // own middle and stays under the pointer.
        var start: CGFloat = openIndex == nil ? (openWidth - side) / 2 : 0
        for (index, action) in actions.enumerated() {
            let width = index == openIndex ? openWidth : side
            if x >= start, x <= start + width { return action.id }
            start += width + gap
        }
        return nil
    }

    private func open(_ id: String) {
        guard let target = actions.firstIndex(where: { $0.id == id }), target != openIndex else { return }
        movesForward = target > (openIndex ?? target)
        openID = id
    }

    private func rest(after seconds: Double) {
        settle?.cancel()
        settle = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let first = actions.first else { return }
            open(first.id)
        }
    }
}

#if os(macOS)
/// The first few of the cast by name, on a hold or a right-click.
private struct CastMenu: ViewModifier {
    let people: [CastMember]
    let open: ((CastMember) -> Void)?
    @Binding var isListed: Bool

    /// Menus only take ready-made images, so the photos are fetched for them.
    @State private var photos: [Int: NSImage] = [:]

    private var listed: [CastMember] { Array(people.prefix(6)) }

    func body(content: Content) -> some View {
        if let open, !people.isEmpty {
            content
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.4).onEnded { _ in isListed = true }
                )
                .popover(isPresented: $isListed, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(listed) { member in
                            CastListRow(member: member) {
                                isListed = false
                                open(member)
                            }
                        }
                    }
                    .padding(8)
                    .frame(width: 250)
                }
                .contextMenu {
                    ForEach(listed) { member in
                        Button { open(member) } label: {
                            Label {
                                Text(member.name)
                            } icon: {
                                photos[member.id].map { Image(nsImage: $0) } ?? Image(systemName: "person.crop.circle")
                            }
                        }
                        .labelStyle(.titleAndIcon)
                    }
                }
                .task(id: listed.map(\.id)) { await load() }
        } else {
            content
        }
    }

    private func load() async {
        for member in listed where photos[member.id] == nil {
            guard let url = member.profileURL,
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let photo = NSImage(data: data), photo.size.width > 0 else { continue }
            let side: CGFloat = 24
            // Fill the circle, keeping the top of a portrait: the face.
            let scale = max(side / photo.size.width, side / photo.size.height)
            let size = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
            photos[member.id] = NSImage(size: CGSize(width: side, height: side), flipped: false) { bounds in
                NSBezierPath(ovalIn: bounds).addClip()
                photo.draw(in: CGRect(
                    x: (side - size.width) / 2, y: (side - size.height) * 0.7, width: size.width, height: size.height
                ))
                return true
            }
        }
    }
}
#endif

#if os(macOS)
private struct CastListRow: View {
    let member: CastMember
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                CastFace(member: member, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(member.name).font(.system(size: 14, weight: .semibold))
                    if let character = member.character?.nilWhenEmpty {
                        Text(character).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(6)
            .background(.primary.opacity(isHovered ? 0.12 : 0), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
#endif

private struct WidenTransition: Transition {
    let from: CGFloat
    let anchor: UnitPoint

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(x: phase.isIdentity ? 1 : from, y: 1, anchor: anchor)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

#if os(iOS)
/// A sideways slide only, so the page still scrolls from on top of the row.
private struct SlideGesture: UIGestureRecognizerRepresentable {
    let onMove: (CGPoint) -> Void
    /// Nil when the system took the touch away.
    let onEnd: (CGPoint?) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed: onMove(context.converter.localLocation)
        case .ended: onEnd(context.converter.localLocation)
        case .cancelled, .failed: onEnd(nil)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }

        /// Ahead of the page's scrolling and its swipe back.
        func gestureRecognizer(
            _ gesture: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            other is UIPanGestureRecognizer
        }
    }
}
#endif

/// The system's share sheet, opened from a button that isn't a `ShareLink`.
@MainActor
enum SharePresenter {
    static func share(_ text: String) {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        // An iPad shows it as a popover, which has to point at something.
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1
        )
        top.present(sheet, animated: true)
        #else
        guard let window = NSApp.keyWindow, let view = window.contentView else { return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [text])
            .show(relativeTo: CGRect(origin: point, size: CGSize(width: 1, height: 1)), of: view, preferredEdge: .minY)
        #endif
    }
}
#endif
