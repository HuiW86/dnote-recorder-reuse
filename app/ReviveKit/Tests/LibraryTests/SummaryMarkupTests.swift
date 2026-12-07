import Testing
import MeetingDocuments

/// `**核心概念**：阐述` points and `事项 — 责任方：说明` to-dos, as screens, exports and the mind
/// map read them.
struct SummaryMarkupTests {
    @Test func runsSplitBoldAndPlain() {
        let runs = SummaryMarkup.runs("**渠道节奏**：先跑通华东")
        #expect(runs.map(\.text) == ["渠道节奏", "：先跑通华东"])
        #expect(runs.map(\.bold) == [true, false])
        #expect(SummaryMarkup.runs("** 留白 **后面").map(\.text) == ["留白", "后面"])
    }

    @Test func anUnclosedMarkerIsDropped() {
        #expect(SummaryMarkup.runs("**半截").map(\.text) == ["半截"])
        #expect(SummaryMarkup.runs("**半截").map(\.bold) == [false])
        #expect(SummaryMarkup.plain("a**b**c**d") == "abcd")
        #expect(SummaryMarkup.runs("").isEmpty)
    }

    @Test func plainTextIsUnchanged() {
        #expect(SummaryMarkup.plain("下周三上线") == "下周三上线")
        #expect(SummaryMarkup.label("  下周三上线 ") == "下周三上线")
    }

    @Test func labelIsTheLeadingBoldOnly() {
        #expect(SummaryMarkup.label("**渠道节奏**：先跑通华东") == "渠道节奏")
        #expect(SummaryMarkup.label("**价格：** 90 天") == "价格")
        // Bold in the middle is not a lead.
        #expect(SummaryMarkup.label("账期是**90 天**") == "账期是90 天")
    }

    @Test func structuredTodoGetsABoldTask() {
        let todo = "整理试点城市名单 — 市场部：下周一前提交，用于评估渠道投入"
        #expect(SummaryMarkup.todoParts(todo)?.task == "整理试点城市名单")
        #expect(SummaryMarkup.todoParts(todo)?.rest == "市场部：下周一前提交，用于评估渠道投入")
        #expect(SummaryMarkup.todoMarkdown(todo) == "**整理试点城市名单** — 市场部：下周一前提交，用于评估渠道投入")
        #expect(SummaryMarkup.todoMarkdown("提交报价——销售：周五前") == "**提交报价** — 销售：周五前")
        #expect(SummaryMarkup.todoMarkdown("**提交报价** — 销售") == "**提交报价** — 销售")
    }

    @Test func olderTodosStayAsTheyWere() {
        #expect(SummaryMarkup.todoParts("老王周二前测完") == nil)
        #expect(SummaryMarkup.todoMarkdown("老王周二前测完") == "老王周二前测完")
        #expect(SummaryMarkup.todoMarkdown("— 只有破折号") == "— 只有破折号")
        #expect(SummaryMarkup.todoMarkdown("没有后半 —") == "没有后半 —")
    }

    @Test func topicDropsEmptyLeavesAndHeadinglessChapters() {
        #expect(OutlineItem.topic(heading: "  ", items: ["a"], subheadings: []) == nil)
        #expect(OutlineItem.topic(heading: "**章**", items: ["", "**  **"], subheadings: ["子"])
            == OutlineItem(title: "章", points: ["子"]))
    }
}
