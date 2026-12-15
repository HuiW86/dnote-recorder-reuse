#if canImport(SwiftUI)
import SwiftUI

/// A width-adaptive map shared by the recording detail screens. Disclosure changes the
/// overview only; selecting a heading opens the actual section without losing your place.
public struct MeetingTreeView: View {
    private let tree: MeetingTree
    private let title: String?
    @State private var expanded: Set<String> = []
    @State private var selected: MeetingTree.Node?

    public init(tree: MeetingTree, title: String? = nil) {
        self.tree = tree
        self.title = title
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Label(title, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline).accessibilityAddTraits(.isHeader)
            }
            HStack {
                Button("全部展开") { expanded = Set(tree.rows.map(\.id)) }
                    .disabled(expanded.count == tree.rows.count)
                Button("全部收起") { expanded.removeAll() }.disabled(expanded.isEmpty)
            }
            .buttonStyle(.borderless)
            .font(.callout)
            ForEach(tree.roots) { node in
                Branch(node: node, expanded: $expanded, selected: $selected)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: tree, initial: true) { _, current in
            selected = nil
            expanded = Set(current.roots.filter { !$0.children.isEmpty }.map(\.id))
        }
        .sheet(item: $selected) { node in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(node.label).font(.headline)
                    Spacer()
                    Button("完成") { selected = nil }.keyboardShortcut(.cancelAction)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(node.descendants) { section in
                            if section.id != node.id {
                                Text(section.label).font(.headline).accessibilityAddTraits(.isHeader)
                            }
                            ForEach(Array(section.items.enumerated()), id: \.offset) { _, point in
                                Text(SummaryMarkup.plain(point)).lineSpacing(4)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
            }
            .padding()
            #if os(macOS)
            .frame(minWidth: 420, idealWidth: 550, minHeight: 320, idealHeight: 460)
            #else
            .presentationDetents([.medium, .large])
            #endif
        }
    }

    private struct Branch: View {
        let node: MeetingTree.Node
        @Binding var expanded: Set<String>
        @Binding var selected: MeetingTree.Node?

        var body: some View {
            let open = expanded.contains(node.id)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Button {
                        if open { expanded.remove(node.id) } else { expanded.insert(node.id) }
                    } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.tint)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(open ? Text("收起") : Text("展开"))
                    .accessibilityValue(node.label)
                    Button { selected = node } label: {
                        HStack {
                            Text(node.label)
                                .font(node.depth == 1 ? .headline : .body.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 2)
                            Image(systemName: "doc.text").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityHint(Text("查看本节纪要"))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 10)
                .background(.tint.opacity(node.depth == 1 ? 0.10 : 0.045), in: RoundedRectangle(cornerRadius: 9))
                if open {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(node.items.enumerated()), id: \.offset) { _, point in
                            Text(verbatim: "• " + SummaryMarkup.label(point))
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(node.children) { child in
                            Branch(node: child, expanded: $expanded, selected: $selected)
                        }
                    }
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) { Rectangle().fill(.tint.opacity(0.3)).frame(width: 2) }
                    .padding(.leading, 14)
                }
            }
        }
    }
}
#endif
