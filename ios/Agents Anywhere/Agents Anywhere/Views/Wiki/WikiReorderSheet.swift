import SwiftUI

/// Drag-to-reorder the home's top-level domain cards.
///
/// A plain `List` is the reliable platform drag surface (live handles, no
/// gesture conflict with the cards' long-press menu). Done saves one manual
/// order per vault and switches the visible sort to 自定义顺序.
struct WikiReorderSheet: View {
    let model: WikiModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var order: [WikiTreeNode] = []

    var body: some View {
        NavigationStack {
            List {
                ForEach(order) { node in
                    HStack(spacing: 12) {
                        Text(node.name)
                            .font(WikiStyle.font(16))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(node.noteCount) 篇")
                            .font(WikiStyle.font(11.5))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                    }
                    .frame(minHeight: 46)
                    .listRowBackground(WikiStyle.card(scheme))
                }
                .onMove { source, destination in
                    order.move(fromOffsets: source, toOffset: destination)
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle("拖动排序")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if order.isEmpty {
                    order = model.domainNodes
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        model.setManualOrder(order.map(\.path))
                        dismiss()
                    }
                    .fontWeight(.medium)
                }
            }
        }
    }
}
