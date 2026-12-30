import SwiftUI

extension View {
    /// On a screen showing choices or a form taken from the open tree: a newer cloud copy waits until it closes.
    func defersCloudUpdate(_ viewModel: DatabaseViewModel) -> some View {
        modifier(CloudUpdateDeferral(viewModel: viewModel))
    }
}

private struct CloudUpdateDeferral: ViewModifier {
    let viewModel: DatabaseViewModel
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { viewModel.setEditorIsOpen(true, editorID: id) }
            .onDisappear { viewModel.setEditorIsOpen(false, editorID: id) }
    }
}

#if os(iOS)
/// Why a newer cloud copy waits: one compact card with Lock at its end when a fresh unlock opens it.
struct CloudUpdateNotice: View {
    let hold: CloudUpdateHold
    let providerName: String
    let onLock: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var circleSize = Theme.Size.tileCircle

    var body: some View {
        // Beside the button, accessibility sizes would leave the text a word per line.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.iconText))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.iconText))
        layout {
            HStack(spacing: Theme.Spacing.iconText) {
                Image(systemName: CloudUpdateHold.symbolName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.tileGlyph)
                    .frame(width: circleSize, height: circleSize)
                    .background(Theme.warning, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Spacing.textLine) {
                    Text(hold.title(provider: providerName))
                        .font(Theme.Font.subhead.weight(.semibold))
                    Text(hold.detail)
                        .font(Theme.Font.footnote)
                        .foregroundStyle(Theme.labelSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            if hold.needsUnlock {
                Button("Lock", action: onLock)
                    .font(Theme.Font.subhead.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .accessibilityLabel("Lock Database")
                    .accessibilityIdentifier("cloud-update-notice.lock")
            }
        }
        .padding(Theme.Spacing.tile)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, Theme.Spacing.side)
        .padding(.vertical, Theme.Spacing.textLine)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-update-notice")
    }
}

struct CloudUpdateNoticeSlot: View {
    let viewModel: DatabaseViewModel

    var body: some View {
        if let hold = viewModel.cloudUpdateHold {
            CloudUpdateNotice(hold: hold, providerName: viewModel.cloudProviderName) {
                viewModel.lockRequest(manuallyTriggered: true, cause: .manual)
            }
        }
    }
}

/// The short message after a newer cloud copy replaced the open database.
struct CloudUpdateMessage: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(Theme.success)
        }
        .font(Theme.Font.subhead.weight(.semibold))
        .padding(.horizontal, Theme.Spacing.side)
        .padding(.vertical, Theme.Spacing.iconText)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.separator), lineWidth: 0.5))
        .padding(.horizontal, Theme.Spacing.side)
        .padding(.bottom, Theme.Spacing.iconText)
        .allowsHitTesting(false)
        .accessibilityIdentifier("cloud-update-message")
    }
}

extension View {
    /// The waiting notice above one screen of the open database. Every pushed
    /// screen carries its own, because an inset on the stack's root stays there.
    func cloudUpdateNotice(_ viewModel: DatabaseViewModel) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            CloudUpdateNoticeSlot(viewModel: viewModel)
        }
    }

    /// The "Updated from" message at the bottom of one screen, above its search bar.
    func cloudUpdateMessage(_ viewModel: DatabaseViewModel) -> some View {
        modifier(CloudUpdateMessageOverlay(viewModel: viewModel))
    }

    /// Announces each update once and takes the message down. Belongs on the whole workspace.
    func cloudUpdateLifetime(_ viewModel: DatabaseViewModel) -> some View {
        modifier(CloudUpdateLifetime(viewModel: viewModel))
    }
}

private struct CloudUpdateMessageOverlay: ViewModifier {
    let viewModel: DatabaseViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let update = viewModel.appliedCloudUpdate {
                    CloudUpdateMessage(text: update.message(provider: viewModel.cloudProviderName))
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: viewModel.appliedCloudUpdate)
    }
}

private struct CloudUpdateLifetime: ViewModifier {
    static let duration: Duration = .seconds(4)
    let viewModel: DatabaseViewModel

    func body(content: Content) -> some View {
        content.task(id: viewModel.appliedCloudUpdate?.id) {
            guard let update = viewModel.appliedCloudUpdate else { return }
            AccessibilityNotification.Announcement(update.message(provider: viewModel.cloudProviderName)).post()
            try? await Task.sleep(for: Self.duration)
            guard Task.isCancelled == false else { return }
            viewModel.dismissAppliedCloudUpdate(update)
        }
    }
}
#endif
