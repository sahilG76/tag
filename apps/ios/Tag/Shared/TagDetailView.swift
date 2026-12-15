import APIClient
import DesignTokens
import SwiftUI

/// Tag detail, read-only: the product's photos, price, department, fit note and View at [store].
///
/// It opens with the card's photo, title and price, and fills in the rest once the product loads.
struct TagDetailView: View {
    let product: ProductCard

    @Environment(APIStore.self) private var api
    @State private var model = TagDetailModel()
    @State private var storePage: StorePage?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                photos
                info
                    .padding(.horizontal, Theme.Spacing.space6)
                    .padding(.top, Theme.Spacing.space6)
                    .padding(.bottom, Theme.Spacing.space8)
            }
        }
        .ignoresSafeArea(edges: .top)
        .background(Theme.colors.ground)
        .safeAreaInset(edge: .bottom) { viewAtStore }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .fullScreenCover(item: $storePage) { SafariView(url: $0.url).ignoresSafeArea() }
    }

    private var detail: ProductDetail? {
        if case .loaded(let detail) = model.phase { detail } else { nil }
    }

    private var card: ProductCard { detail?.card ?? product }

    @ViewBuilder private var photos: some View {
        let images = detail?.photos ?? product.image.map { [$0] } ?? []
        if images.count > 1 {
            TabView {
                ForEach(images, id: \.key) { image in
                    ProductPhoto(image: image, cdnWidth: .detail)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .aspectRatio(images[0].aspectRatio, contentMode: .fit)
            .background(Theme.colors.surfaceRaised)
        } else {
            ProductPhoto(image: images.first, cdnWidth: .detail)
        }
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.store.uppercased())
                .font(Theme.Typography.overline.font)
                .tracking(0.72)
                .foregroundStyle(Theme.colors.muted)
            Text(card.title)
                .font(Theme.Typography.title.font)
                .foregroundStyle(Theme.colors.text)
            if let price = card.price {
                Text(price)
                    .font(.custom(Theme.Typography.family, size: Theme.Typography.heading.size).weight(.medium))
                    .foregroundStyle(Theme.colors.text)
            }
            facts
                .padding(.top, Theme.Spacing.space2)
        }
    }

    @ViewBuilder private var facts: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .tint(Theme.colors.muted)
        case .failed:
            HStack(spacing: Theme.Spacing.space2) {
                Text("Couldn't load the details.")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
                Button("Retry") { Task { await load() } }
                    .font(Theme.Typography.label.font)
                    .tint(Theme.colors.lavender)
            }
        case .loaded(let detail):
            FlowLayout(spacing: Theme.Spacing.space2) {
                if !detail.card.available {
                    DetailChip(text: "No longer available", style: .unavailable)
                }
                if let styleLabel = detail.styleLabel {
                    DetailChip(text: styleLabel, style: .styleLabel)
                }
                ForEach(detail.departments, id: \.self) { DetailChip(text: $0, style: .department) }
                if let fitNote = detail.fitNote {
                    DetailChip(text: "Fit: \(fitNote)", style: .note)
                }
            }
        }
    }

    private var viewAtStore: some View {
        Button {
            if let url = detail?.outURL(apiBase: api.environment.baseURL) { storePage = StorePage(url: url) }
        } label: {
            HStack(spacing: Theme.Spacing.space2) {
                Text("View at \(card.store)")
                Image(systemName: "arrow.up.right")
            }
            .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Theme.colors.ground, in: .capsule)
            .overlay { Capsule().strokeBorder(Theme.colors.text, lineWidth: 1.5) }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(detail == nil)
        .opacity(detail == nil ? 0.5 : 1)
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space2)
    }

    private func load() async {
        let client = api.client
        let id = product.id
        await model.load {
            try await ProductDetail(client.getProduct(path: .init(id: id)).ok.body.json)
        }
    }
}

private struct StorePage: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct DetailChip: View {
    enum Style {
        case styleLabel
        case department
        case note
        case unavailable
    }

    let text: String
    let style: Style

    var body: some View {
        Text(text)
            .font(style == .note ? Theme.Typography.caption.font : Theme.Typography.overline.font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(background, in: .capsule)
            .overlay {
                if style == .department || style == .note {
                    Capsule().strokeBorder(Theme.colors.line, lineWidth: 1)
                }
            }
    }

    private var foreground: Color {
        switch style {
        case .styleLabel: Theme.colors.onOlive
        case .department: Theme.colors.text
        case .note: Theme.colors.muted
        case .unavailable: Theme.colors.onRed
        }
    }

    private var background: Color {
        switch style {
        case .styleLabel: Theme.colors.olive
        case .department, .note: Theme.colors.surface
        case .unavailable: Theme.colors.red
        }
    }
}

/// Lays chips out in rows, wrapping to the next row when one is full.
private struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
