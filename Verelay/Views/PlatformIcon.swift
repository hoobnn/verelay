import SwiftUI

/// The logo of a service, so the lists are scanned by shape and colour before
/// they are read. Always next to the name, and so hidden from VoiceOver.
struct PlatformIcon: View {
    /// An image in the catalog's Platforms folder, or nil for a service we
    /// have no logo of.
    let asset: String?
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let asset {
                Image("Platforms/" + asset).resizable().scaledToFit()
            } else {
                Image(systemName: "server.rack").resizable().scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension TranslationProvider {
    var iconAsset: String {
        switch self {
        // The platform's logo rather than the model's, as the name beside it.
        case .qwen: "bailian"
        case .doubao, .gemini, .openai: rawValue
        }
    }
}

extension ChatPlatform {
    var iconAsset: String? { self == .custom ? nil : rawValue }
}
