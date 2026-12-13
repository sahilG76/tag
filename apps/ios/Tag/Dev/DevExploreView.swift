#if DEBUG
import APIClient
import DesignTokens
import NukeUI
import SwiftUI

/// The developer-only Explore screen: seed products from the current API environment, without signing in.
struct DevExploreView: View {
    @Environment(APIStore.self) private var api
    @State private var model = DevExploreModel()
    @State private var showsEnvironment = false

    private let columns = [
        GridItem(.flexible(), spacing: Theme.Spacing.space3, alignment: .top),
        GridItem(.flexible(), spacing: Theme.Spacing.space3, alignment: .top),
    ]

    var body: some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("API environment", systemImage: "server.rack") { showsEnvironment = true }
                }
            }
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
                LazyVGrid(columns: columns, spacing: Theme.Spacing.space4) {
                    ForEach(products) { DevProductCardView(product: $0) }
                }
                .padding(.horizontal, Theme.Spacing.space4)
                .padding(.bottom, Theme.Spacing.space8)
            }
        }
    }

    private func load() async {
        let client = api.client
        await model.load(from: api.environment) {
            try await client.listDevProducts().ok.body.json.products.map(ProductCard.init)
        }
    }
}

private struct DevProductCardView: View {
    let product: ProductCard

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            photo
                .overlay(alignment: .topLeading) {
                    if let price = product.price {
                        Text(price)
                            .font(Theme.Typography.overline.font)
                            .foregroundStyle(Theme.colors.text)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(Theme.colors.photoChip, in: .capsule)
                            .padding(10)
                    }
                }
                .clipShape(.rect(cornerRadius: Theme.Radius.lg))
            VStack(alignment: .leading, spacing: 0) {
                Text(product.store)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
                Text(product.title)
                    .font(Theme.Typography.label.font)
                    .foregroundStyle(Theme.colors.text)
                if !product.available {
                    Text("No longer available")
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.redText)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Theme.Spacing.space1)
        }
    }

    private var photo: some View {
        Theme.colors.surfaceRaised
            .aspectRatio(product.image?.aspectRatio ?? 4.0 / 5.0, contentMode: .fit)
            .overlay {
                if let url = product.image?.url() {
                    LazyImage(url: url) { state in
                        if let image = state.image {
                            image.resizable().scaledToFill()
                        }
                    }
                }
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
