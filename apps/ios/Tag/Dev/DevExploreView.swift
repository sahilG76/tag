#if DEBUG
import APIClient
import DesignTokens
import SwiftUI

/// The developer-only Explore screen: seed products from the current API environment, without signing in.
struct DevExploreView: View {
    @Environment(APIStore.self) private var api
    @State private var model = DevExploreModel()
    @State private var showsEnvironment = false
    @AppStorage("layout.explore") private var layout: GridLayout = .default

    var body: some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("API environment", systemImage: "server.rack") { showsEnvironment = true }
                }
            }
            .navigationDestination(for: ProductCard.self) { TagDetailView(product: $0) }
            .sheet(isPresented: $showsEnvironment) {
                DevEnvironmentView()
            }
            .task(id: api.environment) { await load() }
            .refreshable { await load() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .tint(Theme.colors.muted)
        case .failed(let message):
            DevMessageView(title: "Couldn't load products", message: message, host: api.environment.baseURL.host()) {
                Task { await load() }
            }
        case .loaded(let products) where products.isEmpty:
            DevMessageView(title: "No products", message: "This environment has no listed products.", host: api.environment.baseURL.host()) {
                Task { await load() }
            }
        case .loaded(let products):
            ScrollView {
                HStack {
                    Spacer()
                    LayoutPicker(selection: $layout)
                }
                .padding(.bottom, Theme.Spacing.space3)
                MasonryGrid(items: products, layout: layout, aspectRatio: Self.aspectRatio) { product in
                    NavigationLink(value: product) {
                        ProductCardView(product: product, layout: layout, source: .explore)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, Theme.Spacing.space8)
            }
            .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        }
    }

    private static func aspectRatio(_ product: ProductCard) -> CGFloat {
        product.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio
    }

    private func load() async {
        let client = api.client
        await model.load(from: api.environment) {
            try await client.listDevProducts().ok.body.json.products.map(ProductCard.init)
        }
    }
}

private struct DevMessageView: View {
    let title: String
    let message: String
    let host: String?
    let retry: () -> Void

    var body: some View {
        ScrollView {
            messageStack
                .containerRelativeFrame(.vertical)
        }
    }

    private var messageStack: some View {
        VStack(spacing: Theme.Spacing.space2) {
            Text(title)
                .font(Theme.Typography.heading.font)
                .foregroundStyle(Theme.colors.text)
            Text(message)
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
            if let host {
                Text(host)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            Button("Retry", action: retry)
                .buttonStyle(.bordered)
                .tint(Theme.colors.lavender)
                .padding(.top, Theme.Spacing.space2)
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Spacing.space6)
    }
}
#endif
