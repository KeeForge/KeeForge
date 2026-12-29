#if os(iOS)
import AuthenticationServices
import UIKit

/// Signs in to an open database's cloud account again.
@MainActor
enum CloudReconnect {
    static func run(for viewModel: DatabaseViewModel) async throws {
        guard let metadata = viewModel.databaseReference.cloudSyncMetadata,
              let provider = CloudProviderRegistry.provider(for: metadata.provider) else {
            throw CloudProviderError.invalidConfiguration
        }
        if let drive = provider as? GoogleDriveCloudProvider {
            try await viewModel.reconnectGoogleDrive { reference in
                try await drive.reconnect(from: presentationAnchor, reference: reference)
            }
        } else {
            _ = try await provider.authenticate(from: presentationAnchor)
            viewModel.clearSaveError()
        }
    }

    private static var presentationAnchor: ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}
#endif
