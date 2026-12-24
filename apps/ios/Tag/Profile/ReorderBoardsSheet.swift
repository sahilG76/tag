import DesignTokens
import SwiftUI

/// Reorders boards in the Custom order: drag a board's handle to move it, then Done.
struct ReorderBoardsSheet: View {
    let model: BoardsModel

    @Environment(TagStore.self) private var tags

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.boards) { board in
                    HStack(spacing: Theme.Spacing.space3) {
                        BoardCover(cover: board.cover, layout: .compact)
                            .frame(width: 44, height: 44)
                            .clipShape(.rect(cornerRadius: Theme.Radius.sm))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(board.name)
                                .font(Theme.Typography.label.font)
                                .foregroundStyle(Theme.colors.text)
                            Text(board.cardCaption)
                                .font(Theme.Typography.caption.font)
                                .foregroundStyle(Theme.colors.muted)
                        }
                    }
                    .listRowBackground(Theme.colors.surface)
                }
                .onMove { source, destination in
                    Task { await model.move(fromOffsets: source, toOffset: destination) }
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(Theme.colors.ground)
            .navigationTitle("Reorder boards")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .tagToasts(tags)
        }
    }
}
