import SwiftUI

/// Splits items into masonry columns, each item going to the column that is shortest so far.
enum MasonryColumns {
    /// Assigns items to columns in order, by their predicted heights.
    ///
    /// - Parameters:
    ///   - heights: Each item's height, including the gap below it, in the order the items are shown.
    ///   - columns: How many columns to fill. At least 1.
    /// - Returns: For each column, the indices of its items, top to bottom.
    static func distribute(heights: [CGFloat], columns: Int) -> [[Int]] {
        let count = max(columns, 1)
        var result = Array(repeating: [Int](), count: count)
        var filled = Array(repeating: CGFloat.zero, count: count)
        for (index, height) in heights.enumerated() {
            let shortest = filled.indices.min { filled[$0] < filled[$1] } ?? 0
            result[shortest].append(index)
            filled[shortest] += height
        }
        return result
    }

    /// Assigns items to a grid's columns from their photos' aspect ratios.
    ///
    /// - Parameters:
    ///   - aspectRatios: Each item's photo width over height, in the order the items are shown.
    ///   - width: The grid's width. Nothing is assigned until it is known.
    ///   - layout: The grid's layout, for its columns, gaps and details height.
    /// - Returns: For each column, the indices of its items, top to bottom; no columns while `width` is 0 or less.
    static func distribute(aspectRatios: [CGFloat], width: CGFloat, layout: GridLayout) -> [[Int]] {
        guard width > 0 else { return [] }
        let count = layout.columns
        let columnWidth = max((width - PhotoGrid.gap * CGFloat(count - 1)) / CGFloat(count), 1)
        let fixedHeight = layout.estimatedDetailsHeight + layout.rowSpacing
        let heights = aspectRatios.map { columnWidth / max($0, 0.01) + fixedHeight }
        return distribute(heights: heights, columns: count)
    }
}

/// A masonry grid: items flow into the shortest of 3, 2 or 1 columns, each a lazy stack so long lists stay smooth.
///
/// Columns are balanced from each item's photo aspect ratio before anything loads, so cards never jump between columns.
/// A hidden item keeps its place in that balance, so its gap closes within its own column and it comes back where it was.
struct MasonryGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let layout: GridLayout
    let aspectRatio: (Item) -> CGFloat
    /// Items to leave out of the grid for now.
    var hidden: Set<Item.ID> = []
    @ViewBuilder let card: (Item) -> Card

    @State private var width: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: PhotoGrid.gap) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                LazyVStack(spacing: layout.rowSpacing) {
                    ForEach(column) { card($0) }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private var columns: [[Item]] {
        MasonryColumns.distribute(aspectRatios: items.map(aspectRatio), width: width, layout: layout)
            .map { $0.map { items[$0] }.filter { !hidden.contains($0.id) } }
    }
}
