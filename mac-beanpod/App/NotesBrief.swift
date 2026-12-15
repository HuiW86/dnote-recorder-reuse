import MeetingDocuments
import SwiftUI

/// A read-only index into the same edition shown by MeetingTreeView.
struct NotesBrief {
    enum Mode { case business, technical }

    struct Point: Identifiable {
        let id: String
        let path: String
        let text: String
        let day: Date?
    }

    struct Group: Identifiable {
        enum Kind { case focus, proposals, commitments, other }
        let id: Kind
        let title: LocalizedStringKey
        let points: [Point]
    }

    let groups: [Group]
    let timeline: [Point]

    init(tree: MeetingTree, mode: Mode) {
        var focus = [Point](), proposals = [Point](), commitments = [Point](), other = [Point]()
        var dated = [Point]()
        let keywords = mode == .business
            ? ["商务", "客户", "合同", "报价", "价格", "预算", "成本", "合作", "付款", "交付", "风险", "销售", "订单"]
            : ["技术", "对比", "比较", "指标", "延迟", "时延", "吞吐", "性能", "架构", "接口", "测试", "版本", "方案", "兼容", "内存", "带宽"]

        func visit(_ node: MeetingTree.Node, parents: [String]) {
            let headings = parents + [SummaryMarkup.plain(node.heading)]
            let path = headings.joined(separator: " › ")
            for (index, item) in node.items.enumerated() {
                let text = SummaryMarkup.plain(item).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let point = Point(id: "\(node.id).\(index)", path: node.id + "  " + path,
                                  text: text, day: Self.explicitDay(text))
                if point.day != nil { dated.append(point) }
                let context = path + " " + text
                // Preserve uncertainty even inside a section headed "commitments".
                if ["建议", "提议", "考虑", "拟议"].contains(where: context.contains) {
                    proposals.append(point)
                } else if (text.hasPrefix("承诺：") || text.hasPrefix("承诺:")),
                          !["未", "不", "待", "可能", "希望", "计划", "如果", "是否", "?", "？"].contains(where: context.contains) {
                    commitments.append(point)
                } else if keywords.contains(where: context.contains) {
                    focus.append(point)
                } else {
                    other.append(point)
                }
            }
            for child in node.children { visit(child, parents: headings) }
        }
        for root in tree.roots { visit(root, parents: []) }
        groups = [
            Group(id: .focus, title: mode == .business ? "商务重点" : "技术与对比", points: focus),
            Group(id: .proposals, title: "建议与讨论", points: proposals),
            Group(id: .commitments, title: "原文标注的承诺", points: commitments),
            Group(id: .other, title: "其他要点", points: other),
        ].filter { !$0.points.isEmpty }
        timeline = dated.sorted { ($0.day ?? .distantFuture) < ($1.day ?? .distantFuture) }
    }

    // Calendar handoff also infers relative dates. This view must never infer a year.
    private static func explicitDay(_ text: String) -> Date? {
        let pattern = #"(?<![0-9])(?:[0-9]{4}年[0-9]{1,2}月[0-9]{1,2}日|[0-9]{4}-[0-9]{1,2}-[0-9]{1,2})(?![0-9])"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        let parts = text[range].split { !$0.isNumber }.compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }
}

struct NotesBriefView: View {
    let tree: MeetingTree
    @State private var mode = NotesBrief.Mode.business

    var body: some View {
        DisclosureGroup("纪要速览") {
            let brief = NotesBrief(tree: tree, mode: mode)
            VStack(alignment: .leading, spacing: 12) {
                Picker("速览角度", selection: $mode) {
                    Text("商务").tag(NotesBrief.Mode.business)
                    Text("技术").tag(NotesBrief.Mode.technical)
                }.pickerStyle(.segmented)
                Text("按纪要关键词归类，重要信息请核对原文。").font(.caption).foregroundStyle(.secondary)
                ForEach(brief.groups) { group in
                    if group.id == .focus {
                        Text(group.title).font(.headline)
                        points(group.points)
                    } else {
                        DisclosureGroup(group.title) { points(group.points) }
                    }
                }
                if !brief.timeline.isEmpty {
                    DisclosureGroup("时间轴") { points(brief.timeline) }
                }
            }.padding(.vertical, 8)
        }
    }

    private func points(_ rows: [NotesBrief.Point]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows) { point in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: point.path).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: point.text).textSelection(.enabled)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
    }
}
