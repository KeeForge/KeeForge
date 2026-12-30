#if os(iOS)
import SwiftUI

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
