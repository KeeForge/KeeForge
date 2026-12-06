import SwiftUI

struct FaviconView: View {
    let url: String?
    let iconID: Int
    let size: CGFloat
    /// Image data of the entry's custom icon from `Meta/CustomIcons`. Takes
    /// precedence over favicons and the standard-icon fallback.
    var customIconData: Data? = nil

    @State private var loader = FaviconLoadModel()
    @Environment(\.displayScale) private var displayScale

    private var customIcon: PlatformImage? {
        customIconData.flatMap { PlatformImage(data: $0) }
    }

    private var domain: String? {
        guard let url else { return nil }
        return FaviconService.extractDomain(from: url)
    }

    private var showFavicons: Bool {
        SettingsService.showWebsiteIcons
    }

    private var requestedDomain: String? {
        customIconData == nil && showFavicons ? domain : nil
    }

    var body: some View {
        Group {
            if let customIcon {
                bitmap(customIcon)
            } else if showFavicons, loader.domain == requestedDomain, let image = loader.image {
                bitmap(image)
                    .transition(.opacity)
            } else {
                fallbackIcon
            }
        }
        .frame(width: size, height: size)
        .task(id: requestedDomain) {
            await loader.load(domain: requestedDomain)
        }
    }

    /// Fills the frame, or sits on a neutral tile when it is too small to fill it sharply.
    @ViewBuilder
    private func bitmap(_ image: PlatformImage) -> some View {
        let side = IconBitmapLayout.side(pixelEdge: image.pixelEdge, fullSide: size, scale: displayScale)
        let picture = Image(platformImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .frame(width: side, height: side)
        if side < size {
            picture
                .frame(width: size, height: size)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: size * Theme.EntryIcon.cornerRatio, style: .continuous))
        } else {
            picture
        }
    }

    private var fallbackIcon: some View {
        StandardIconView(iconID: iconID)
            .font(.system(size: size * 0.6))
    }
}

extension DatabaseViewModel {
    /// The entry's custom icon, decoded once per icon until the session locks.
    func customIcon(for entry: KPEntry) -> PlatformImage? {
        guard let uuid = entry.customIconUUID, let data = customIconData(for: entry) else { return nil }
        return customIconImages.image(for: uuid, data: data) { PlatformImage(data: $0) }
    }
}

/// `EntryIconView` with the entry's favicon downloaded when website icons are
/// on and the entry has no custom icon.
struct FaviconEntryIconView: View {
    let entry: KPEntry
    var customIcon: PlatformImage? = nil
    var size: CGFloat = Theme.Size.entryIcon

    @State private var loader = FaviconLoadModel()

    private var requestedDomain: String? {
        guard customIcon == nil, SettingsService.showWebsiteIcons, entry.isProtected(.url) == false else { return nil }
        return FaviconService.extractDomain(from: entry.url)
    }

    var body: some View {
        EntryIconView(
            entry: entry,
            customIcon: customIcon,
            favicon: loader.domain == requestedDomain ? loader.image : nil,
            size: size
        )
        .task(id: requestedDomain) {
            await loader.load(domain: requestedDomain)
        }
    }
}

@MainActor @Observable
final class FaviconLoadModel {
    private(set) var image: PlatformImage?
    private(set) var domain: String?
    private var loadID = UUID()
    private let loadImage: @MainActor (String) async -> PlatformImage?

    init(loadImage: @escaping @MainActor (String) async -> PlatformImage? = {
        await FaviconService.favicon(for: $0)
    }) {
        self.loadImage = loadImage
    }

    func load(domain: String?) async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        loadID = requestID
        self.domain = domain
        image = nil
        guard let domain else { return }
        let fetched = await loadImage(domain)
        guard loadID == requestID, !Task.isCancelled else { return }
        withAnimation(.easeIn(duration: 0.2)) {
            image = fetched
        }
    }
}
