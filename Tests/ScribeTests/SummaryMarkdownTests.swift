import XCTest
@testable import Scribe

final class SummaryMarkdownTests: XCTestCase {
    func testParsesTheBlocksSummariesUse() {
        let markdown = """
        ## Summary
        The team planned the survey tool migration
        and a **staging** test.

        ## Action items
        - [ ] Nikhil: test the MCP server by Friday
        - [x] Sam: share the prototype
        - Key point
          - Nested detail
        1. First step
        ### Decisions ###
        """
        XCTAssertEqual(SummaryMarkdown.blocks(markdown), [
            .heading(level: 2, text: "Summary"),
            .paragraph("The team planned the survey tool migration and a **staging** test."),
            .heading(level: 2, text: "Action items"),
            .task(indent: 0, done: false, text: "Nikhil: test the MCP server by Friday"),
            .task(indent: 0, done: true, text: "Sam: share the prototype"),
            .bullet(indent: 0, text: "Key point"),
            .bullet(indent: 1, text: "Nested detail"),
            .numbered(indent: 0, marker: "1.", text: "First step"),
            .heading(level: 3, text: "Decisions"),
        ])
    }

    func testPlainTextStaysAParagraph() {
        XCTAssertEqual(SummaryMarkdown.blocks("#hashtag and 100% done"), [.paragraph("#hashtag and 100% done")])
        XCTAssertEqual(SummaryMarkdown.blocks("  \n\n"), [])
    }

    func testParsesHorizontalRulesAndBlockquotes() {
        let markdown = """
        > First quoted line
        > second quoted line

        ---
        ***
        ___
        - - -
        - Regular bullet
        """
        XCTAssertEqual(SummaryMarkdown.blocks(markdown), [
            .blockquote("First quoted line second quoted line"),
            .horizontalRule,
            .horizontalRule,
            .horizontalRule,
            .horizontalRule,
            .bullet(indent: 0, text: "Regular bullet"),
        ])
        XCTAssertEqual(SummaryMarkdown.cachedBlocks(markdown), SummaryMarkdown.blocks(markdown))
    }

    func testSummaryMarkdownViewEqualityFollowsInputs() {
        XCTAssertEqual(
            SummaryMarkdownView(markdown: "## Summary\nDone.", fontSize: 13),
            SummaryMarkdownView(markdown: "## Summary\nDone.", fontSize: 13)
        )
        XCTAssertNotEqual(
            SummaryMarkdownView(markdown: "## Summary\nDone.", fontSize: 13),
            SummaryMarkdownView(markdown: "## Summary\nChanged.", fontSize: 13)
        )
        XCTAssertNotEqual(
            SummaryMarkdownView(markdown: "## Summary\nDone.", fontSize: 13),
            SummaryMarkdownView(markdown: "## Summary\nDone.", fontSize: 15)
        )
    }
}

extension SummaryMarkdownTests {
    func testVerifiedCitationsResolveToTheActualTurnInsteadOfRoundedTime() {
        let times = ["1:02": 62.4]
        let citation = SummaryMarkdown.citation("[1:02] Review Friday", times: times)
        XCTAssertEqual(citation?.time, 62.4)
        XCTAssertEqual(citation?.body, "Review Friday")
        XCTAssertNil(SummaryMarkdown.citation("[1:03] Not in this recording", times: times))
        XCTAssertNil(SummaryMarkdown.citation("Meet at 1:02", times: times))
    }

    func testTogglingTaskChangesOnlyTheSelectedBoxAndPreservesMarkdown() {
        let summary = "## Next steps\n- [ ] Review\n  * [X] Review\n\nKeep [x] here."
        let changed = "## Next steps\n- [ ] Review\n  * [ ] Review\n\nKeep [x] here."
        XCTAssertEqual(SummaryMarkdown.togglingTask(in: summary, block: 2), changed)
        XCTAssertEqual(SummaryMarkdown.togglingTask(in: changed, block: 1), changed.replacingOccurrences(of: "- [ ]", with: "- [x]"))
        XCTAssertNil(SummaryMarkdown.togglingTask(in: summary, block: 3))
    }
}
