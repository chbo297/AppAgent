import XCTest
#if canImport(UIKit)
import UIKit
import WebKit
#endif
@testable import AppAgent

/// 面板档位和工作区数据属于会话：随会话落盘、进出废纸篓，超限整笔拒绝。
final class SessionWorkspaceTests: XCTestCase {
    private func agent(_ storage: any SessionStorage) -> AIAgent {
        AIAgent(id: "workspace", profile: .init(autoPersist: false, registerBuiltInTools: false),
                toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage)
    }

    func testHiddenSlotWritesCommitWithoutPublishingAnEmptyPage() throws {
        let session = AISession(id: "hidden")
        for outcome in [AIAgentTurnRecord.Outcome.answered, .cancelled] {
            let run = UUID()
            let turn = session.addUserMessage("prepare")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
            try AIAgentTurnRecord.$executingRunID.withValue(run) {
                try session.updateSlotState(["owner": String(turn)], slot: "canvas")
                try session.updateSlotContent(["result": String(turn)], slot: "canvas")
            }
            session.closeTurnRecord(turnID: turn, outcome: outcome, runID: run)
            let saved = session.toSnapshot()
            XCTAssertNil(session.turnRecord(turnID: turn)?.workspaceReference)
            XCTAssertTrue(saved.workspaceStore.items.isEmpty)
            XCTAssertFalse(session.workspace.hasContent)
            XCTAssertEqual(saved.workspace?.slots["canvas"]?.state["owner"], "1")
            XCTAssertEqual(saved.workspace?.slots["canvas"]?.content["result"], "1")
        }
    }

    func testSchemaFallbackIsTemporaryAndStateIsSharedAcrossRevisions() throws {
        let session = AISession(id: "schema")
        var runs = [UUID]()
        func commit(_ change: (inout SessionWorkspace) -> Void) throws {
            let id = UUID()
            runs.append(id)
            let turn = session.addUserMessage("change")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: id)
            _ = try AIAgentTurnRecord.$executingRunID.withValue(id) {
                try session.updateWorkspace(change)
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: id)
        }
        try commit {
            $0.h5.files["index.html"] = "page"
            $0.stateSchema = ["mode": .init(options: ["a","b"]), "input": .init(), "extra": .init()]
            $0.shared = ["mode": "b", "input": "1", "extra": "keep"]
            $0.data["result"] = "first"
        }
        try commit {
            $0.stateSchema = ["mode": .init(fallback: "a", options: ["a"]), "input": .init()]
        }
        XCTAssertEqual(session.workspace.shared, ["mode": "a", "input": "1"])
        try commit {
            $0.shared["input"] = "2"
            $0.data["result"] = "second"
        }
        let store = try JSONDecoder().decode(WorkspaceStore.self, from: JSONEncoder().encode(session.toSnapshot().workspaceStore))
        let item = try XCTUnwrap(store.items.values.first)
        XCTAssertEqual(item.versions.count, 2)
        XCTAssertEqual(item.data.entries.count, 2)
        XCTAssertEqual(store.selection?.revision, 1)
        XCTAssertEqual(item.state.shared["mode"], "b")
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: runs[0]))
        XCTAssertEqual(session.workspace.shared, ["mode":"b", "extra":"keep", "input":"2"])
        XCTAssertEqual(session.workspace.data["result"], "second")
    }

    func testPreviewCacheRetainsEachChoiceOnlyOnCommit() throws {
        let session = AISession(id: "preview")
        let run = UUID()
        let turn = session.addUserMessage("preview")
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            try session.updateWorkspace {
                $0.h5.files["index.html"] = "page"
                $0.cacheKeys = ["result": ["id"]]
                $0.shared["id"] = "a"
                $0.data["result"] = "first"
            }
            try session.updateWorkspace { $0.shared["id"] = "b" }
            XCTAssertNil(session.workspace.data["result"])
            try session.updateWorkspace { $0.data["result"] = "second" }
            try session.updateWorkspace { $0.shared["id"] = "a" }
            XCTAssertEqual(session.workspace.data["result"], "first")
            XCTAssertTrue(session.toSnapshot().workspaceStore.items.isEmpty)
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        try session.updateWorkspace { $0.shared["id"] = "b" }
        XCTAssertEqual(session.workspace.data["result"], "second")
        XCTAssertEqual(session.toSnapshot().workspaceStore.items.count, 1)
    }

    func testTemplateCacheUsesEffectiveInputsAcrossVersionsAndRollback() throws {
        let session = AISession(id: "cache")
        func publish(_ change: (inout SessionWorkspace) -> Void, cancel: Bool = false) throws -> UUID {
            let id = UUID()
            let turn = session.addUserMessage("change")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: id)
            try AIAgentTurnRecord.$executingRunID.withValue(id) {
                _ = try session.updateWorkspace(change)
            }
            session.closeTurnRecord(turnID: turn, outcome: cancel ? .cancelled : .answered, runID: id)
            return id
        }
        let first = try publish {
            $0.h5.files["index.html"] = "page"
            $0.cacheKeys = ["result": ["choice", "filter"]]
            $0.stateSchema = ["choice": .init(options: ["a", "b"]), "filter": .init(), "panel": .init()]
            $0.shared = ["filter": "1", "choice": "a"]
            $0.data = ["result": "one", "title": "page"]
        }
        try session.updateWorkspace { $0.shared["choice"] = "b" }
        XCTAssertNil(session.workspace.data["result"])
        try session.updateWorkspace { $0.data["result"] = "two" }
        try session.updateWorkspace { $0.shared["panel"] = "open" }
        XCTAssertEqual(session.workspace.data["result"], "two")
        let second = try publish { $0.stateSchema["choice"] = .init(options: ["a"]) }
        XCTAssertEqual(session.workspace.data["result"], "one")
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: first))
        XCTAssertEqual(session.workspace.data["result"], "two")
        _ = try publish({ $0.data["result"] = "aborted" }, cancel: true)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 2, runID: second))
        XCTAssertEqual(session.workspace.data["result"], "one")
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: first))
        XCTAssertEqual(session.workspace.data["result"], "two")
        let snapshot = session.toSnapshot().workspaceStore
        let store = try JSONDecoder().decode(WorkspaceStore.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(store.items.values.first?.versions.count, 2)
        XCTAssertEqual(store.content(try XCTUnwrap(store.selection))?.data["result"], "two")
        try session.updateWorkspace { $0.data["result"] = nil }
        try session.updateWorkspace { $0.shared["choice"] = "a" }
        XCTAssertEqual(session.workspace.data["result"], "one")
        try session.updateWorkspace { $0.shared["choice"] = "b" }
        XCTAssertEqual(session.workspace.data, ["title": "page"])
        try session.updateWorkspace { $0.shared["filter"] = nil }
        XCTAssertThrowsError(try session.updateWorkspace { $0.data["result"] = "missing input" })
        _ = try publish { $0.shared["choice"] = "a" }
        XCTAssertNil(session.workspace.data["result"])
    }

    func testRequiredResultCanFailAfterPreviewAndKeepIndependentInput() throws {
        let session = AISession(id: "required")
        for number in 1...2 {
            let id = UUID()
            session.openTurnRecord(turnID: session.addUserMessage("step"), modelRef: nil, runID: id)
            try AIAgentTurnRecord.$executingRunID.withValue(id) {
                session.setWorkspaceRequirement("operation", fulfilled: false)
                try session.updateWorkspace {
                    $0.h5.files["index.html"] = "page"
                    $0.data["result"] = String(number)
                }
                if number == 1 { session.setWorkspaceRequirement("operation", fulfilled: true) }
            }
            if number == 2 { try session.updateWorkspace { $0.shared["choice"] = "mine" } }
            session.closeTurnRecord(turnID: number, outcome: .answered, runID: id)
        }
        XCTAssertNil(session.turnRecord(turnID: 2)?.workspaceReference)
        XCTAssertEqual(session.workspace.data["result"], "1")
        XCTAssertEqual(session.workspace.shared["choice"], "mine")
        XCTAssertEqual(session.toSnapshot().workspaceStore.items.values.first?.data.entries.count, 1)
    }

    func testLRUEvictsUnusedDataOnly() {
        var store = WorkspaceDataStore()
        let old = store.store("old", now: Date(timeIntervalSince1970: 1))
        let active = store.store("active", now: Date(timeIntervalSince1970: 2))
        let recent = store.store("recent", now: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(old, store.store("old", now: Date(timeIntervalSince1970: 4)))
        store.trim(protected: [active], limit: 140)
        XCTAssertNil(store.entries[recent])
        XCTAssertNotNil(store.entries[active])
        XCTAssertNotNil(store.entries[old])
    }

    func testWorkspaceVersionsUseSelectedBaseAndShareStoredResources() throws {
        let session = AISession(id: "history")
        let html = String(repeating: "shared-page", count: 500)
        @discardableResult
        func publish(_ text: String, target: String? = nil, turn: Int? = nil) throws -> WorkspaceReference {
            let run = UUID()
            let number = session.addUserMessage(text)
            session.openTurnRecord(turnID: number, modelRef: nil, runID: run)
            try AIAgentTurnRecord.$executingRunID.withValue(run) {
                if let target { try session.prepareWorkspace(target, turn: turn) }
                try session.updateWorkspace { value in
                    value.h5.files["index.html"] = html
                    value.data[text] = "\0literal"
                    value.slots["map"] = .init(isShown: true, content: ["line": html])
                }
                XCTAssertThrowsError(try session.prepareWorkspace("create"))
            }
            session.closeTurnRecord(turnID: number, outcome: .answered, runID: run)
            return try XCTUnwrap(session.turnRecord(turnID: number)?.workspaceReference)
        }
        let first = try publish("a")
        try session.updateH5State(["tab": "user"])
        let second = try publish("b")
        XCTAssertEqual(first.workspaceID, second.workspaceID)
        XCTAssertEqual(second.revision, 0)
        let other = try publish("c", target: "create")
        XCTAssertNotEqual(other.workspaceID, first.workspaceID)
        XCTAssertEqual(session.workspace.data.count, 1)
        let third = try publish("d", target: "open", turn: 1)
        XCTAssertEqual(third.workspaceID, first.workspaceID)
        XCTAssertEqual(third.revision, 0)
        XCTAssertEqual(session.workspace.h5.state["tab"], "user")
        XCTAssertEqual(session.workspace.data["b"], "\0literal")
        XCTAssertEqual(session.workspaceVersion(first)?.h5.state["tab"], "user")
        let copy = try publish("e", target: "duplicate")
        XCTAssertNotEqual(copy.workspaceID, first.workspaceID)
        XCTAssertEqual(copy.revision, 0)
        XCTAssertEqual(session.workspace.data["d"], "\0literal")
        let encoded = try JSONEncoder().encode(session.toSnapshot())
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self).components(separatedBy: html).count, 2)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: encoded)
        XCTAssertEqual(saved.recoveryState, .complete)
        XCTAssertEqual(saved.workspaceStore.references.count, 3)
        XCTAssertEqual(saved.workspaceStore.selection, copy)
        XCTAssertEqual(saved.workspace, session.workspace)
        let merged = try SessionHistoryMerge.merge([saved, saved], into: "merged")
        XCTAssertEqual(merged.store.references.count, 6)
        XCTAssertNotEqual(merged.records.first?.workspaceReference, merged.records[5].workspaceReference)
    }

    @MainActor func testHistorySwitchBeforeWriteKeepsTargetAndRejectsOldCallbacks() async throws {
        let session = AISession(id: "switch")
        let first = UUID(), second = UUID(), edit = UUID()
        for id in [first, second] {
            let turn = session.addUserMessage("page")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: id)
            try AIAgentTurnRecord.$executingRunID.withValue(id) {
                try session.prepareWorkspace("create")
                try session.updateWorkspace { $0.h5.files["index.html"] = id.uuidString }
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: id)
        }
        let turn = session.addUserMessage("update")
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: edit)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: first))
        try AIAgentTurnRecord.$executingRunID.withValue(edit) {
            XCTAssertFalse(session.isEditingDisplayedWorkspace)
            XCTAssertEqual(session.workspace.h5.files["index.html"], second.uuidString)
            try session.updateSlotContent(["marker": "new"], slot: "map")
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: edit)
        XCTAssertEqual(session.selectedWorkspaceRunID, first)
        XCTAssertEqual(session.workspace.h5.files["index.html"], first.uuidString)
        let ref = try XCTUnwrap(session.turnRecord(turnID: turn)?.workspaceReference)
        XCTAssertEqual(ref.workspaceID, session.turnRecord(turnID: 2)?.workspaceReference?.workspaceID)
        XCTAssertEqual(session.workspaceVersion(ref)?.slots["map"]?.content["marker"], "new")
        let document = NSObject()
        XCTAssertNil(session.workspaceActionDocument)
        _ = await session.withWorkspacePageAction(first, document: { document }) {
            XCTAssertTrue(session.workspaceActionDocument === document)
            XCTAssertNil(AISession(id: session.id).workspaceActionDocument)
            XCTAssertTrue(session.selectWorkspaceVersion(turnID: 2, runID: second))
            XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: first))
            do {
                XCTAssertNil(session.workspaceActionDocument)
                try session.updateH5State(["stale": "yes"])
                XCTFail("A stale callback survived a round trip")
            } catch { XCTAssertTrue(error is SessionWorkspaceError) }
            return .text("ok")
        }
    }

    func testBrowsingAnotherVersionKeepsSelectionAndCommittedDataInSync() throws {
        let session = AISession(id: "versions")
        let first = UUID()
        for (index, run) in [first, UUID()].enumerated() {
            session.openTurnRecord(turnID: session.addUserMessage("page"), modelRef: nil, runID: run)
            try AIAgentTurnRecord.$executingRunID.withValue(run) {
                _ = try session.updateWorkspace {
                    $0.h5.files["index.html"] = "page \(index)"
                    $0.data["result"] = "before"
                }
            }
            session.closeTurnRecord(turnID: index + 1, outcome: .answered, runID: run)
        }
        let run = UUID()
        session.openTurnRecord(turnID: session.addUserMessage("update"), modelRef: nil, runID: run)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: first))
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            _ = try session.updateWorkspace { $0.data["result"] = "after" }
        }
        session.closeTurnRecord(turnID: 3, outcome: .answered, runID: run)
        XCTAssertEqual(session.selectedWorkspaceRunID, first)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "page 0")
        XCTAssertEqual(session.workspace.data["result"], "after")
        let snapshot = session.toSnapshot()
        XCTAssertEqual(snapshot.workspaceStore.selection?.revision, 0)
        let updated = try XCTUnwrap(session.turnRecord(turnID: 3)?.workspaceReference)
        XCTAssertEqual(updated.revision, 1)
        XCTAssertEqual(snapshot.workspaceStore.content(updated)?.data["result"], "after")
    }

    func testNativeResultInvalidatesStaleRunWithoutNewRevision() throws {
        let session = AISession(id: "native-revision")
        let run = UUID()
        session.openTurnRecord(turnID: session.addUserMessage("show"), modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            try session.updateWorkspace { $0.h5.files["index.html"] = "document" }
        }
        session.closeTurnRecord(turnID: 1, outcome: .answered, runID: run)
        let pending = UUID()
        session.openTurnRecord(turnID: session.addUserMessage("pending"), modelRef: nil, runID: pending)
        try session.updateWorkspace(replacesResult: true) { $0.data["mode"] = "walking" }
        XCTAssertThrowsError(try AIAgentTurnRecord.$executingRunID.withValue(pending) {
            try session.updateWorkspace { $0.data["mode"] = "stale" }
        })
        session.closeTurnRecord(turnID: 2, outcome: .answered, runID: pending)
        let ref = try XCTUnwrap(session.toSnapshot().workspaceStore.selection)
        XCTAssertEqual(ref.revision, 0)
        XCTAssertNil(session.turnRecord(turnID: 2)?.workspaceReference)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: run))
        XCTAssertEqual(session.workspace.data["mode"], "walking")
        let next = UUID()
        session.openTurnRecord(turnID: session.addUserMessage("open"), modelRef: nil, runID: next)
        try AIAgentTurnRecord.$executingRunID.withValue(next) {
            try session.prepareWorkspace("open", version: ref.key)
        }
        session.closeTurnRecord(turnID: 3, outcome: .answered, runID: next)
        XCTAssertEqual(session.workspace.data["mode"], "walking")
        XCTAssertEqual(session.turnRecord(turnID: 3)?.workspaceReference, ref)
    }

    func testWorkspaceGuideReadsAreScopedAndReadOnly() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Guides")
        let slot = AppAgentWorkspaceSlot(name: "feed", summary: "Feed", commands: ["pick": "id"])
        let tool = AppAgentWorkspaceTool(slots: [slot])
        let read: [String: JSONValue] = ["op": .string("read"), "guide": .string("feed")]
        let output = try await tool.execute(arguments: read, session: session)
        XCTAssertTrue(output.stringValue.contains("Command pick"))
        for extra: [String: JSONValue] in [["op": .string("write")], ["path": .string("index.html")], ["guide": .string("missing")]] {
            let request = read.merging(extra) { _, new in
                new
            }
            guard case .error = try await tool.execute(arguments: request, session: session) else {
                return XCTFail("Invalid guide requests must fail")
            }
        }
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
    }

    func testBatchedGuidesPreserveScopeAndOrder() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Guides")
        let tool = AppAgentWorkspaceTool(hostTopics: ["pick": "Host details"])
        let names: JSONValue = .array([.string("h5.host.pick"), .string("h5.button"), .string("h5.host.pick")])
        let args: [String: JSONValue] = ["op": .string("read"), "guides": names]
        let text = try await tool.execute(arguments: args, session: session).stringValue
        XCTAssertEqual(text, "[h5.host.pick]\nHost details\n\n[h5.button]\n" + (tool.guides["h5.button"] ?? ""))
        XCTAssertEqual(tool.safetyLevel(for: args), .safe)
        for bad: [String: JSONValue] in [
            ["guide": .string("h5")], ["path": .string("index.html")], ["op": .string("write")],
            ["guides": .array([])], ["guides": .array([.string("h5"),.string("unknown")])],
            ["guides": .array([.number(2)])], ["guides": .array(Array(repeating:.string("h5"), count:9))]
        ] {
            guard case .error = try await tool.execute(arguments: args.merging(bad) { _, v in v }, session: session) else {
                return XCTFail("Invalid guide batch")
            }
        }
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
    }

    func testWorkspaceGuideIndexMatchesReadableDetails() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Guides")
        let tool = AppAgentWorkspaceTool()
        let overview = try XCTUnwrap(tool.guides["h5"])
        let entries = overview.components(separatedBy: "[h5.").dropFirst().map {
            "h5." + $0.components(separatedBy: "]")[0]
        }
        XCTAssertEqual(Set(entries), Set(tool.guides.keys).subtracting(["h5"]))
        XCTAssertEqual(entries.count, Set(entries).count)
        for key in entries {
            let read: [String: JSONValue] = ["op": .string("read"), "guide": .string(key)]
            let detail = try await tool.execute(arguments: read, session: session)
            XCTAssertEqual(detail.stringValue, tool.guides[key])
            XCTAssertFalse(detail.stringValue.isEmpty)
            XCTAssertFalse(detail.stringValue.contains(overview))
            XCTAssertEqual(tool.safetyLevel(for: read), .safe)
        }
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
    }

    func testWorkspaceGuideKeepsPageRulesAndDefaultsBeforeCustomization() throws {
        let tool = AppAgentWorkspaceTool()
        let overview = try XCTUnwrap(tool.guides["h5"])

        // 首读优先说明页面约束，定制选项留给详情。长度仅用于评审参考。
        let sections = overview.components(separatedBy: "\nCOMPONENTS\n")
        XCTAssertEqual(sections.count, 2)
        let page = try XCTUnwrap(sections.first)
        for rule in ["No network", "live.touch.passesToSlot", "per-item receipts", "appagent:state", "appagent:layout", "Coalesce updates", "steps"] {
            XCTAssertTrue(page.contains(rule), rule)
        }
        XCTAssertFalse(page.contains("data-appagent-sheet"))
        XCTAssertTrue(overview.contains("Bottom Sheet [h5.sheet]"))
        XCTAssertTrue(overview.contains("data-aa-above"))
        XCTAssertTrue(overview.contains("No divider by default"))
        XCTAssertTrue(overview.contains("data-aa-actions") && overview.contains("data-aa-grid"))
        let buttons = try XCTUnwrap(tool.guides["h5.button"])
        XCTAssertTrue(buttons.contains("data-aa-density") && buttons.contains("--aa-columns"))
        XCTAssertTrue(overview.contains("<details data-appagent-sheet><summary>…</summary><div>…</div></details>"))
        XCTAssertTrue(overview.contains("hostApp.requestChanges"))
        XCTAssertTrue(overview.contains("explicit submit"))
        XCTAssertTrue(overview.contains("示例"))
        let examples = [
            ("sheet", "continuous scrolling", "data-appagent-snaps"),
            ("sheet", "data-appagent-sheet", "--aa-fade"),
            ("button", "<button data-aa-button icon=", "--aa-shadow"),
            ("field", "<div data-aa-field>", "--aa-height"),
            ("floating", "<button data-aa-floating>", "--aa-button-size"),
            ("floating", "<div data-aa-floating>", "--aa-gap"),
            ("floating", "Liquid Glass", "--aa-tint"),
            ("glass", "data-appagent-glass=\"interactive\"", "border-radius"),
            ("icon", "<aa-icon ", "data-aa-missing"),
            ("label", "<aa-label ", "vertical"),
            ("workspace", "index.html", "switchView"),
            ("verify", "steps", "dragDown"),
            ("layout", "data-appagent-avoid-toggle", "setTouchRegions"),
            ("state", "appAgent.workspace.state", "setState("),
            ("actions", "hostApp.invoke", "hostApp.send"),
            ("actions", "appagent:layout", "layout?.active"),
            ("demo", "Demos", "演示中暂未接入")
        ]
        for (topic, usage, option) in examples {
            let detail = try XCTUnwrap(tool.guides["h5." + topic])
            XCTAssertTrue(overview.contains(usage), topic)
            XCTAssertFalse(overview.contains(option), topic)
            XCTAssertTrue(detail.contains(option), topic)
        }
    }

    func testMoreComponentsListNamesOnlyAndProvideUsageOnDemand() throws {
        let guides = AppAgentWorkspaceTool().guides
        let overview = try XCTUnwrap(guides["h5"])
        let sections = overview.components(separatedBy: "\nMORE COMPONENTS\n")
        XCTAssertEqual(sections.count, 2)
        let common = try XCTUnwrap(sections.first)
        let more = try XCTUnwrap(sections.last).components(separatedBy: "\n")
        for name in ["sheet", "button", "floating", "field", "glass", "icon", "label"] {
            XCTAssertTrue(common.contains("[h5.\(name)]"))
        }
        let entries = [
            ("tabbar", "Tab Bar", ["<aa-tabbar><aa-tab ", "event.detail.tab"]),
            ("selection", "Selection Highlight", ["<aa-selection>", "--aa-selection"]),
            ("feedback", "Toast, Loading, Empty State, Skeleton, Async Button",
             ["appAgent.ui.toast(", "<aa-loading>", "<aa-empty>", "<aa-skeleton>", "appAgent.workspace.runAction("])
        ]
        for (name, title, interfaces) in entries {
            let key = "h5." + name
            XCTAssertTrue(more.contains("- " + title + " [" + key + "]"))
            let detail = try XCTUnwrap(guides[key])
            for api in interfaces {
                XCTAssertFalse(overview.contains(api), api)
                XCTAssertTrue(detail.contains(api), api)
            }
        }
    }

    func testGuideDetailsAreIsolatedFromHostSlotsAndLayerTargets() throws {
        let slot = AppAgentWorkspaceSlot(name: "sheet", summary: "Host slot")
        let collision = AppAgentWorkspaceSlot(name: "h5.sheet", summary: "Invalid slot")
        let tool = AppAgentWorkspaceTool(slots: [slot, collision], hostGuide: "Host actions")
        guard case .string(_, let names, _) = tool.parameters.properties["guide"],
              case .string(_, let targets, _) = tool.parameters.properties["target"] else {
            return XCTFail("Missing guide or layer selector")
        }
        XCTAssertEqual(Set(names ?? []), Set(tool.guides.keys))
        XCTAssertNil(targets, "Template instances are dynamic. Validate their registered type at execution.")
        XCTAssertEqual(tool.slots.map(\.name), ["sheet"])
        XCTAssertEqual(tool.guides["sheet"], slot.summary)
        XCTAssertTrue(tool.description.contains("sheet: " + slot.summary))
        XCTAssertFalse(tool.description.contains(collision.summary))
        let plain = AppAgentWorkspaceTool()
        XCTAssertFalse(plain.description.contains("guide=<slot>"))
        let overview = try XCTUnwrap(plain.guides["h5"])
        XCTAssertEqual(tool.guides["h5"], overview + "\n\nHost actions")
        XCTAssertFalse(overview.contains("Host actions"))
        for (name, text) in plain.guides where name != "h5" {
            XCTAssertEqual(tool.guides[name], text)
        }
    }

    func testHostTopicsAreOptionalAndCannotShadowSlotsOrH5Guides() throws {
        let tool = AppAgentWorkspaceTool(slots: [.init(name: "host", summary: "Native")],
                                         hostTopics: ["search": "Search details", "h5.sheet": "Invalid"])
        let index = try XCTUnwrap(tool.guides["h5"])
        XCTAssertTrue(index.contains("guide=h5.host.search"))
        XCTAssertFalse(index.contains("Search details"))
        XCTAssertEqual(tool.guides["h5.host.search"], "Search details")
        XCTAssertNil(tool.guides["h5.host.h5.sheet"])
        XCTAssertEqual(tool.guides["host"], "Native")
        XCTAssertEqual(tool.slots.map(\.name), ["host"])
    }

    func testDOMAnchorIsOptInAndScopedToTheSlotGuide() throws {
        let tool = AppAgentWorkspaceTool(slots: [
            .init(name: "canvas", summary: "Canvas", supportsDOMAnchor: true),
            .init(name: "video", summary: "Player")
        ])
        XCTAssertTrue(try XCTUnwrap(tool.guides["canvas"]).contains("data-appagent-slot=\"canvas\""))
        XCTAssertTrue(try XCTUnwrap(tool.guides["canvas"]).contains("write(target=canvas, files="))
        XCTAssertEqual(tool.guides["video"], "Player")
        XCTAssertFalse(try XCTUnwrap(tool.guides["h5"]).contains("data-appagent-slot"))
        XCTAssertTrue(tool.description.contains("write(target=<slot>)"))
        XCTAssertFalse(tool.description.contains("data-appagent-slot"))
    }

    func testBulkArgumentBudgetAppliesOnlyToDeclaredCommands() throws {
        let slot = AppAgentWorkspaceSlot(name: "canvas", summary: "Canvas", commands: ["pick": "id"], topics: [
            "layers": .init("Layers", detail: "Layer details", commands: ["draw": "items"])
        ], bulkCommands: ["draw", "unknown"])
        XCTAssertEqual(slot.argumentByteLimit(for: "draw"), 2 * 1024 * 1024)
        XCTAssertEqual(slot.argumentByteLimit(for: "pick"), 16 * 1024)
        XCTAssertNil(slot.commands["unknown"])
        XCTAssertEqual(slot.argumentByteLimit(for: "unknown"), 16 * 1024)
        let other = AppAgentWorkspaceSlot(name: "other", summary: "Other", commands: ["draw": "items"])
        XCTAssertEqual(other.argumentByteLimit(for: "draw"), 16 * 1024)
        let tool = AppAgentWorkspaceTool(slots: [slot])
        XCTAssertTrue(try XCTUnwrap(tool.guides["canvas.layers"]).contains("Command draw (up to 2048 KiB)"))
        XCTAssertTrue(try XCTUnwrap(tool.guides["canvas"]).contains("16 KiB"))
    }

    func testSlotTopicsKeepBindingsAndLoadDetailsOnlyOnDemand() throws {
        let slot = AppAgentWorkspaceSlot(name: "canvas", summary: "Canvas", commands: ["pick": "id"], topics: [
            "layers": .init("Layers", detail: "Layer details", commands: ["hide": "ids"], events: ["hidden": "id"]),
            "invalid.key": .init("Ignore", detail: "Invalid", commands: ["invalid": ""])
        ])
        let tool = AppAgentWorkspaceTool(slots: [slot])
        XCTAssertEqual(slot.commands, ["pick": "id", "hide": "ids"])
        XCTAssertEqual(slot.events, ["hidden": "id"])
        let overview = try XCTUnwrap(tool.guides["canvas"])
        XCTAssertTrue(overview.contains("Layers [guide=canvas.layers]"))
        XCTAssertTrue(overview.contains("Command pick"))
        XCTAssertFalse(overview.contains("Command hide"))
        let detail = try XCTUnwrap(tool.guides["canvas.layers"])
        XCTAssertTrue(detail.contains("Layer details"))
        XCTAssertTrue(detail.contains("Command hide"))
        XCTAssertTrue(detail.contains("Event hidden"))
        XCTAssertEqual(tool.guides["h5"], AppAgentWorkspaceTool().guides["h5"])
        XCTAssertEqual(tool.slots.map(\.name), ["canvas"])
    }

    func testSlotWithEmptyContentSurvivesFileRestoreAndSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let id = "workspace-id"
        let date = Date()
        let file = root.appendingPathComponent("\(id).json")
        let expected = SessionWorkspace(isShown: true, title: "Saved page",
            h5: .init(files: ["index.html": "<p>Saved page</p>"], state: ["tab": "details"]),
            slots: ["canvas": .init(isShown: true, state: ["zoom": "2"]),
                    "details": .init(content: ["label": "Keep"])])

        let storage = FileSessionStorage(directory: root)
        let owner = agent(storage)
        try await storage.save(session: SessionSnapshot(
            id: id, title: "Saved", createdAt: date, updatedAt: date,
            messages: [.user("Keep the chat")], ownerAgentID: owner.id, workspace: expected
        ))
        try await owner.restoreAll()
        let session = try XCTUnwrap(owner.session(id: id))
        XCTAssertEqual(session.messages.map(\.text), ["Keep the chat"])
        XCTAssertEqual(session.workspace, expected)

        try await owner.sessionManager.saveSession(session)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["formatVersion"] as? Int, SessionSnapshot.currentFormatVersion)
        let workspace = try XCTUnwrap(json["workspace"] as? [String: Any])
        let slots = try XCTUnwrap(workspace["slots"] as? [String: [String: Any]])
        XCTAssertEqual(slots["canvas"]?["content"] as? [String: String], [:])
        let saved = try await FileSessionStorage(directory: root).load(id: id)
        XCTAssertEqual(saved?.workspace, expected)
    }

    func testSlotContentRejectsNullAndWrongTypes() throws {
        for content in ["null", "[]", #"{"label":42}"#] {
            let json = #"{"isShown":true,"state":{},"content":\#(content)}"#
            XCTAssertThrowsError(try JSONDecoder().decode(SessionWorkspace.Slot.self, from: Data(json.utf8)))
        }
    }

    func testAnswerSnapshotsRestoreFilesAndNativeSlotsAcrossTurnsAndRestart() async throws {
        let storage = InMemorySessionStorage()
        let owner = agent(storage)
        let session = await owner.createSession()
        let first = session.addUserMessage("A")
        let a = UUID()
        session.openTurnRecord(turnID: first, modelRef: nil, runID: a)
        try AIAgentTurnRecord.$executingRunID.withValue(a) {
            try session.updateWorkspace { data in
                data.h5.files["index.html"] = "<main>A</main>"
                data.h5.state["tab"] = "details"
            }
        }
        session.closeTurnRecord(turnID: first, outcome: .answered, runID: a)
        XCTAssertTrue(session.workspace.isShown)
        let text = session.addUserMessage("B")
        let b = UUID()
        session.openTurnRecord(turnID: text, modelRef: nil, runID: b)
        session.closeTurnRecord(turnID: text, outcome: .answered, runID: b)
        XCTAssertNil(session.turnRecord(turnID: text)?.workspaceReference.flatMap(session.workspaceVersion))
        XCTAssertEqual(session.selectedWorkspaceRunID, a)

        let third = session.addUserMessage("C")
        let c = UUID()
        session.openTurnRecord(turnID: third, modelRef: nil, runID: c)
        try AIAgentTurnRecord.$executingRunID.withValue(c) {
            XCTAssertTrue(session.isEditingDisplayedWorkspace)
            try session.updateWorkspace { data in
                data.h5 = .init()
                data.slots["canvas"] = .init(isShown: true, content: ["shape": "circle"], state: ["zoom": "2"])
            }
        }
        // Revisit A while C still has another host tool to run.
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: first, runID: a))
        try AIAgentTurnRecord.$executingRunID.withValue(c) {
            XCTAssertFalse(session.isEditingDisplayedWorkspace)
            XCTAssertEqual(session.workspace.shownSlot, "canvas")
            try session.updateSlotState(["zoom": "3"], slot: "canvas")
        }
        XCTAssertEqual(session.workspace.h5.state["tab"], "details")
        XCTAssertNil(session.workspace.shownSlot)
        session.closeTurnRecord(turnID: third, outcome: .answered, runID: c)
        XCTAssertEqual(session.selectedWorkspaceRunID, a)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: third, runID: c))
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
        XCTAssertEqual(session.workspace.slots["canvas"]?.state["zoom"], "3")
        let dock = SessionWorkspace.TogglePosition(edge: .right, fraction: 0.25)
        try session.updateWorkspace { workspace in
            workspace.isShown = false
            workspace.togglePosition = dock
        }
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: first, runID: a))
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: first, runID: a))
        XCTAssertFalse(session.workspace.isShown)
        try await owner.sessionManager.saveSession(session)
        let restarted = agent(storage)
        try await restarted.restoreAll()
        let restored = try XCTUnwrap(restarted.session(id: session.id))
        XCTAssertEqual(restored.selectedWorkspaceRunID, a)
        XCTAssertFalse(restored.workspace.isShown)
        XCTAssertTrue(restored.selectWorkspaceVersion(turnID: first, runID: a))
        XCTAssertEqual(restored.workspace.h5.files["index.html"], "<main>A</main>")
        XCTAssertTrue(restored.selectWorkspaceVersion(turnID: third, runID: c))
        XCTAssertFalse(restored.workspace.isShown)
        XCTAssertEqual(restored.workspace.togglePosition, dock)
        XCTAssertEqual(restored.workspace.slots["canvas"]?.content["shape"], "circle")
        XCTAssertThrowsError(try restored.withWorkspaceBinding(a) {
            try restored.updateSlotState(["zoom": "stale"], slot: "canvas")
        })
        XCTAssertEqual(restored.workspace.slots["canvas"]?.state["zoom"], "3")
    }

    func testProgressTracksOpeningPageUntilHistoryIsSelected() throws {
        let session = AISession(id: "progress")
        let history = UUID()
        let opening = UUID()
        for id in [history, opening] {
            let turn = session.addUserMessage("Page")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: id)
            try AIAgentTurnRecord.$executingRunID.withValue(id) {
                _ = try session.updateWorkspace {
                    $0.h5.files["index.html"] = id.uuidString
                }
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: id)
        }
        let owner = ObjectIdentifier(session)
        session.setUIBinding(.init(isUIVisible: true, isChatPanelExpanded: true, isWorkspaceExpanded: true,
                                   isApplicationActive: true), owner: owner, takesOver: true)
        let run = UUID()
        let turn = session.addUserMessage("Update")
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 2, runID: opening))
        XCTAssertEqual(session.workspaceProgressRecord(runID: run, pageID: opening)?.runID, run)
        XCTAssertNil(session.workspaceProgressRecord(runID: run, pageID: history))
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            try session.prepareWorkspace("create")
            do {
                try session.updateSlotContent(["lines": "pending"], slot: "canvas")
            }
        }
        XCTAssertEqual(session.selectedWorkspaceRunID, opening)
        XCTAssertNotNil(session.workspaceProgressRecord(runID: run, pageID: opening))
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: history))
        XCTAssertNil(session.workspaceProgressRecord(runID: run, pageID: history))
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: 2, runID: opening))
        XCTAssertNil(session.workspaceProgressRecord(runID: run, pageID: opening))
        session.closeTurnRecord(turnID: turn, outcome: .cancelled, runID: run)
        session.clearUIBinding(owner: owner)
        let next = UUID()
        session.openTurnRecord(turnID: session.addUserMessage("Hidden"), modelRef: nil, runID: next)
        XCTAssertNil(session.workspaceProgressRecord(runID: next, pageID: opening))
    }

    func testIndependentResultStartsEmptyAndCommitsPageAndSlotsTogether() async throws {
        let owner = agent(InMemorySessionStorage())
        let session = await owner.createSession()
        let first = session.addUserMessage("First")
        let a = UUID()
        session.openTurnRecord(turnID: first, modelRef: nil, runID: a)
        try AIAgentTurnRecord.$executingRunID.withValue(a) {
            try session.updateWorkspace { data in
                data.title = "First"
                data.h5.files["index.html"] = "Previous"
                data.h5.state["choice"] = "old"
                data.slots["canvas"] = .init(isShown: true, content: ["line": "old"], state: ["zoom": "3"])
                data.togglePosition = .init(edge: .right, fraction: 0.3)
            }
        }
        session.closeTurnRecord(turnID: first, outcome: .answered, runID: a)
        let saved = session.workspace
        let second = session.addUserMessage("Second")
        let b = UUID()
        session.openTurnRecord(turnID: second, modelRef: nil, runID: b)
        try AIAgentTurnRecord.$executingRunID.withValue(b) {
            XCTAssertEqual(session.workspace, saved)
            try session.prepareWorkspace("create")
            do {
                XCTAssertTrue(session.slotContent(slot: "canvas").isEmpty)
                XCTAssertTrue(session.slotState(slot: "canvas").isEmpty)
                XCTAssertTrue(session.workspace.h5.files.isEmpty)
                XCTAssertTrue(session.workspace.h5.state.isEmpty)
                XCTAssertTrue(session.workspace.title.isEmpty)
                XCTAssertThrowsError(try session.updateWorkspace { _ in
                    throw SessionWorkspaceError("invalid input")
                })
            }
            XCTAssertFalse(session.workspace.hasContent)
            do {
                try session.updateSlotContent(["lines": "five"], slot: "canvas")
            }
            XCTAssertEqual(session.workspaceWindowContents().0, saved)
            do {
                try session.updateWorkspace { data in
                    data.slots["canvas"]?.isShown = true
                    data.h5.files["index.html"] = "List"
                }
            }
            XCTAssertEqual(session.workspace.h5.files["index.html"], "List")
            XCTAssertEqual(session.slotContent(slot: "canvas"), ["lines": "five"])
            XCTAssertEqual(session.workspace.togglePosition, saved.togglePosition)
            XCTAssertEqual(session.toSnapshot().workspace, saved)
        }
        session.closeTurnRecord(turnID: second, outcome: .answered, runID: b)
        let list = session.workspace
        XCTAssertEqual(session.turnRecord(turnID: first)?.workspaceReference.flatMap(session.workspaceVersion), saved)
        XCTAssertEqual(session.turnRecord(turnID: second)?.workspaceReference.flatMap(session.workspaceVersion), list)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: first, runID: a))
        XCTAssertEqual(session.workspace, saved)
        XCTAssertTrue(session.selectWorkspaceVersion(turnID: second, runID: b))
        XCTAssertEqual(session.workspace, list)
    }

    func testContinuationIsCopyOnWriteAndCancellationRestoresLiveSelection() async throws {
        let owner = agent(InMemorySessionStorage())
        let session = await owner.createSession()
        let first = session.addUserMessage("First")
        let a = UUID()
        session.openTurnRecord(turnID: first, modelRef: nil, runID: a)
        try AIAgentTurnRecord.$executingRunID.withValue(a) {
            try session.updateWorkspace { data in
                data.h5.files["index.html"] = "original"
            }
        }
        session.closeTurnRecord(turnID: first, outcome: .answered, runID: a)
        try session.updateH5State(["choice": "live"])
        let selected = session.workspace
        let second = session.addUserMessage("Edit")
        let b = UUID()
        session.openTurnRecord(turnID: second, modelRef: nil, runID: b)
        try AIAgentTurnRecord.$executingRunID.withValue(b) {
            do {
                XCTAssertEqual(session.workspace, selected)
                try session.updateH5State(["choice": "edited"])
            }
            do {
                try session.updateSlotContent(["extra": "another step"], slot: "canvas")
            }
            XCTAssertEqual(session.workspace.h5.state["choice"], "edited")
            XCTAssertEqual(session.workspace.h5.files["index.html"], "original")
        }
        XCTAssertEqual(session.toSnapshot().selectedWorkspaceRunID, a)
        session.closeTurnRecord(turnID: second, outcome: .cancelled, runID: b)
        XCTAssertEqual(session.workspace, selected)
        XCTAssertEqual(session.selectedWorkspaceRunID, a)
        XCTAssertNil(session.turnRecord(turnID: second)?.workspaceReference.flatMap(session.workspaceVersion))
        XCTAssertEqual(session.turnRecord(turnID: first)?.workspaceReference.flatMap(session.workspaceVersion)?.h5.state["choice"], "live")
        XCTAssertThrowsError(try AIAgentTurnRecord.$executingRunID.withValue(b) {
            try session.updateH5State(["choice": "late"])
        })
    }

    @MainActor
    func testPageActionCannotWriteIntoAnotherSelectedResult() async throws {
        let owner = agent(InMemorySessionStorage())
        let session = await owner.createSession()
        let a = UUID()
        let b = UUID()
        for runID in [a, b] {
            let turn = session.addUserMessage("Show")
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: runID)
            try AIAgentTurnRecord.$executingRunID.withValue(runID) {
                try session.updateWorkspace { data in
                    data.h5.files["index.html"] = runID.uuidString
                }
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: runID)
        }
        _ = await session.withWorkspacePageAction(b) {
            XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: a))
            await Task.yield()
            do {
                try session.updateH5State(["late": "wrong result"])
                XCTFail("A late page action replaced the selected answer")
            } catch {
                XCTAssertTrue(error is SessionWorkspaceError)
            }
            return .text("done")
        }
        XCTAssertEqual(session.workspace.h5.files["index.html"], a.uuidString)
        XCTAssertNil(session.workspace.h5.state["late"])
    }

    func testUnfinishedDraftIsDiscardedOnRestoreAndFailure() async throws {
        let storage = InMemorySessionStorage()
        let owner = agent(storage)
        let session = await owner.createSession()
        let turn = session.addUserMessage("organize")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            try session.updateWorkspace { workspace in
                workspace.h5.files["index.html"] = "partial results"
                workspace.isShown = true
            }
        }
        try await owner.sessionManager.saveSession(session)
        let restarted = agent(storage)
        try await restarted.restoreAll()
        let restored = try XCTUnwrap(restarted.session(id: session.id))
        XCTAssertEqual(restored.turnRecord(turnID: turn)?.outcome, .interrupted)
        XCTAssertFalse(restored.workspace.isShown)
        XCTAssertFalse(restored.workspace.hasContent)

        session.closeTurnRecord(turnID: turn, outcome: .failed(stage: .streaming, message: "offline"), runID: run)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertFalse(session.workspace.hasContent)
    }

    func testInterruptedTurnKeepsSelectedEarlierAnswerVisible() async throws {
        let storage = InMemorySessionStorage()
        let owner = agent(storage)
        let session = await owner.createSession()
        let first = session.addUserMessage("first")
        let a = UUID()
        session.openTurnRecord(turnID: first, modelRef: nil, runID: a)
        try AIAgentTurnRecord.$executingRunID.withValue(a) {
            try session.updateWorkspace { workspace in
                workspace.h5.files["index.html"] = "finished"
            }
        }
        session.closeTurnRecord(turnID: first, outcome: .answered, runID: a)
        let second = session.addUserMessage("second")
        let b = UUID()
        session.openTurnRecord(turnID: second, modelRef: nil, runID: b)
        try await owner.sessionManager.saveSession(session)
        let restarted = agent(storage)
        try await restarted.restoreAll()
        let restored = try XCTUnwrap(restarted.session(id: session.id))
        XCTAssertEqual(restored.turnRecord(turnID: second)?.outcome, .interrupted)
        XCTAssertTrue(restored.workspace.isShown)
        XCTAssertEqual(restored.selectedWorkspaceRunID, a)
        session.closeTurnRecord(turnID: second, outcome: .cancelled, runID: b)
        XCTAssertTrue(session.workspace.isShown)
    }

    func testFileRemovalAndH5ResetPreserveNativeContent() async throws {
        let session = AISession(id: "reset")
        let tool = AppAgentWorkspaceTool(slots: [.init(name: "canvas", summary: "Drawing")])
        try session.updateWorkspace { data in
            data.slots["canvas"] = .init(content: ["id": "kept"])
            data.h5.files = ["index.html": "panel", "old.js": "old"]
            data.h5.state = ["value": "1"]
            data.title = "prior"
        }
        let paths = JSONValue.array([.string("old.js")])
        let invalid = try await tool.execute(arguments: ["op": .string("clear_h5"), "paths": paths], session: session)
        guard case .error = invalid else {
            return XCTFail("A selective delete must never reset the page")
        }
        XCTAssertEqual(session.workspace.h5.files.count, 2)
        _ = try await tool.execute(arguments: ["op": .string("delete_files"), "paths": paths], session: session)
        XCTAssertEqual(session.workspace.h5.files, ["index.html": "panel"])
        _ = try await tool.execute(arguments: ["op": .string("clear_h5")], session: session)
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
        XCTAssertTrue(session.workspace.h5.state.isEmpty)
        XCTAssertTrue(session.workspace.title.isEmpty)
        XCTAssertEqual(session.workspace.slots["canvas"]?.content["id"], "kept")
    }

    func testClearDocumentRemovesItsLayoutAndKeepsNativeInstanceUsable() async throws {
        let session = AISession(id: "layout")
        let tool = AppAgentWorkspaceTool(slots: [.init(name: "canvas", summary: "Drawing")])
        _ = try await tool.execute(arguments: [
            "op": .string("write"), "slots": .object(["plot": .string("canvas")]),
            "files": .object(["index.html": .string("page")]),
            "bindings": .object(["aa_h5": .array([.string("chart")])]),
            "layout": .array([.object(["type": .string("fill"), "slot": .string("plot")]),
                              .object(["type": .string("sheet"), "slot": .string("aa_h5"), "id": .string("panel")]),
                              .object(["type": .string("floating"), "id": .string("btn"), "anchor": .string("panel"),
                                       "buttons": .array([.object(["text": .string("+"), "action": .string("plot.zoom")])])])])
        ], session: session)
        XCTAssertEqual(session.workspace.layout.count, 3)
        _ = try await tool.execute(arguments: ["op": .string("clear_h5")], session: session)
        XCTAssertEqual(session.workspace.layout.map(\.identity), ["plot"])
        XCTAssertNil(session.workspace.bindingKeys["aa_h5"])
        XCTAssertEqual(session.workspace.shownSlot, "plot")
        _ = try await tool.execute(arguments: ["op": .string("hide_layer"), "target": .string("plot")], session: session)
        XCTAssertNil(session.workspace.shownSlot)
    }

    func testWriteCommitsInitialStateWithPageOrRejectsBoth() async throws {
        let session = AISession(id: "initial-state")
        let tool = AppAgentWorkspaceTool()
        try session.updateH5State(["filter": "all"])
        let write: [String: JSONValue] = [
            "op": .string("write"), "files": .object(["index.html": .string("first")]),
            "state": .object(["rows": .string("[]")])
        ]
        _ = try await tool.execute(arguments: write, session: session)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "first")
        XCTAssertEqual(session.workspace.h5.state, ["rows": "[]", "filter": "all"])

        var invalid = write
        invalid["files"] = .object(["index.html": .string("second")])
        invalid["state"] = .object(["rows": .array([])])
        let result = try await tool.execute(arguments: invalid, session: session)
        guard case .error = result else {
            return XCTFail("expected invalid initial state to reject the write")
        }
        XCTAssertEqual(session.workspace.h5.files["index.html"], "first")
        XCTAssertEqual(session.workspace.h5.state, ["rows": "[]", "filter": "all"])
    }

    @MainActor
    func testLiveMeasureCannotMutateOrMixWithReplay() async throws {
        let tool = AppAgentWorkspaceTool()
        let session = AISession(id: "measure")
        let read: JSONValue = .object(["action": .string("measure"), "target": .string(".row")])
        let write = try await tool.execute(arguments: [
            "op": .string("write"), "files": .object(["index.html": .string("bad")]), "steps": .array([read])
        ], session: session)
        guard case .error = write else {
            return XCTFail("must reject before writing")
        }
        XCTAssertNil(session.workspace.h5.files["index.html"])
        let mixed = try await tool.execute(arguments: [
            "op": .string("verify"), "steps": .array([read, .object(["action": .string("tap")])])
        ], session: session)
        XCTAssertTrue(mixed.stringValue.contains("separate verify"))
        let extraField = try await tool.execute(arguments: [
            "op": .string("verify"), "steps": .array([.object([
                "action": .string("measure"), "target": .string(".row"), "property": .string("height")
            ])])
        ], session: session)
        XCTAssertTrue(extraField.stringValue.contains("only action and target"))
        XCTAssertNotEqual(mixed.stringValue, extraField.stringValue)
    }

    @MainActor
    func testAtomicWorkspaceEditsAndVerificationReceipt() async throws {
        let session = AISession(id: "batch-edits")
        let tool = AppAgentWorkspaceTool()
        let previous = AppAgentWorkspaceTool.verifyInteractions
        defer {
            AppAgentWorkspaceTool.verifyInteractions = previous
        }
        let original = "start middle end"
        _ = try await tool.execute(arguments: [
            "op": .string("write"), "files": .object(["index.html": .string(original)])
        ], session: session)
        let first: JSONValue = .object(["old": .string("start"), "new": .string("middle")])
        let ambiguous: JSONValue = .object(["old": .string("middle"), "new": .string("x")])
        var args: [String: JSONValue] = ["op": .string("edit"), "edits": .array([first, ambiguous])]
        guard case .error = try await tool.execute(arguments: args, session: session) else {
            return XCTFail("Ambiguous batch accepted")
        }
        XCTAssertEqual(session.workspace.h5.files["index.html"], original)
        let second: JSONValue = .object(["old": .string("middle end"), "new": .string("finish")])
        args["edits"] = .array([first, second])
        args["steps"] = .array([.object(["action": .string("assert")])])
        AppAgentWorkspaceTool.verifyInteractions = { current, _ in
            XCTAssertEqual(current.workspace.h5.files["index.html"], "middle finish")
            return .object(["passed": .bool(false)])
        }
        guard case .json(let result) = try await tool.execute(arguments: args, session: session) else {
            return XCTFail("Expected verification receipt")
        }
        XCTAssertEqual(result.objectValue?["saved"], .bool(true))
        XCTAssertEqual(result.objectValue?["verification"]?.objectValue?["passed"], .bool(false))
        XCTAssertEqual(session.workspace.h5.files["index.html"], "middle finish")
    }

    func testWriteSelectsRegisteredSlotAtomicallyWithoutForcingDisplay() async throws {
        let session = AISession(id: "select-slot")
        let tool = AppAgentWorkspaceTool(slots: [.init(name: "canvas", summary: "Drawing")])
        try session.updateWorkspace { data in
            data.h5.isShown = false
            data.slots["chart"] = .init(isShown: true)
            data.slots["canvas"] = .init(content: ["id": "saved"])
        }
        let prior = session.workspace
        var args: [String: JSONValue] = [
            "op": .string("write"), "files": .object(["index.html": .string("panel")]),
            "target": .string("unknown")
        ]
        guard case .error = try await tool.execute(arguments: args, session: session) else {
            return XCTFail("Unregistered slot accepted")
        }
        XCTAssertEqual(prior, session.workspace)
        args["target"] = .string("canvas")
        guard case .json(let receipt) = try await tool.execute(arguments: args, session: session) else {
            return XCTFail("Missing slot receipt")
        }
        XCTAssertEqual(receipt.objectValue?["selectedSlot"], .string("canvas"))
        XCTAssertNotNil(receipt.objectValue?["display"])
        XCTAssertTrue(session.workspace.h5.isShown)
        XCTAssertEqual(session.workspace.shownSlot, "canvas")
        XCTAssertEqual(session.workspace.slots["canvas"]?.content["id"], "saved")
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "panel")
    }

    func testOnlySelectedWorkspaceResultCanYieldToHost() throws {
        let session = AISession(id: "selected-workspace")
        let turn = session.addUserMessage("New result")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            XCTAssertFalse(session.isCurrentWorkspaceResultSelected)
            try session.updateWorkspace {
                $0.h5.files["index.html"] = "result"
                $0.isShown = true
            }
            XCTAssertTrue(session.isCurrentWorkspaceResultSelected)
            session.setWorkspaceVisibilityPreference(false)
            XCTAssertFalse(session.isCurrentWorkspaceResultSelected)
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        XCTAssertFalse(session.isCurrentWorkspaceResultSelected)
    }

    func testWorkspaceLayerTargetKeepsSelectionAndRespectsSlotNames() async throws {
        let session = AISession(id: "layer-target")
        let tool = AppAgentWorkspaceTool()
        try session.updateWorkspace {
            $0.h5.files["index.html"] = "panel"
            $0.isShown = true
        }
        let hide: [String: JSONValue] = ["op": .string("hide_layer"), "target": .string("workspace")]
        _ = try await tool.execute(arguments: hide, session: session)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(session.workspace.h5.isShown)
        _ = try await tool.execute(arguments: ["op": .string("show_layer"), "target": .string("workspace")], session: session)
        XCTAssertTrue(session.workspace.isShown)
        let host = AppAgentWorkspaceTool(slots: [AppAgentWorkspaceSlot(name: "workspace", summary: "Host slot")])
        _ = try await host.execute(arguments: hide, session: session)
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.workspace.slots["workspace"]?.isShown, false)
    }

    func testSwitchViewWithoutTriggerOffersExistingWorkspaceWithoutTakingFocus() async throws {
        let tool = AppAgentWorkspaceTool()
        let session = AISession(id: "workspace-button-fallback")
        let request: [String: JSONValue] = ["op": .string("switch_view"), "target": .string("workspace")]
        XCTAssertFalse(tool.usesSessionUI(arguments: request))
        guard case .error = try await tool.execute(arguments: request, session: session) else {
            return XCTFail("Empty workspace must not be offered")
        }
        try session.updateWorkspace {
            $0.h5.files["index.html"] = "saved"
            $0.isShown = false
        }
        session.setChatPanel(.full)
        let turn = session.addUserMessage("Continue")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        guard case .error = try await tool.execute(arguments: request, session: session) else {
            return XCTFail("Cannot attach to an unrelated reply")
        }
        try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            for extra: [String: JSONValue] in [
                ["trigger": .null], ["trigger": .string("later")], ["trigger": .string("")],
                ["target": .string("chatPanel")], ["fullscreen": .bool(true)]
            ] {
                let invalid = request.merging(extra) { _, value in
                    value
                }
                guard case .error = try await tool.execute(arguments: invalid, session: session) else {
                    return XCTFail("Invalid switch accepted: \(invalid)")
                }
            }
            let output = try await tool.execute(arguments: request, session: session)
            guard case .text(let reply) = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertTrue(reply.contains("button"))
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertEqual(session.chatPanel, .full)
        XCTAssertEqual(session.turnRecord(turnID: turn)?.workspaceReference.flatMap(session.workspaceVersion)?.h5.files["index.html"], "saved")

        try session.updateWorkspace {
            $0.isShown = true
        }
        let next = session.addUserMessage("Keep browsing")
        let nextRun = UUID()
        session.openTurnRecord(turnID: next, modelRef: nil, runID: nextRun)
        try await AIAgentTurnRecord.$executingRunID.withValue(nextRun) {
            guard case .text = try await tool.execute(arguments: request, session: session) else {
                return XCTFail("Expected a button for the visible workspace")
            }
        }
        session.closeTurnRecord(turnID: next, outcome: .answered, runID: nextRun)
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.turnRecord(turnID: next)?.workspaceReference, session.turnRecord(turnID: turn)?.workspaceReference)
    }

    func testNativeSlotWriteHandsOffOnlyTheSelectedDraft() async throws {
        let session = AISession(id: "native-slot")
        let tool = AppAgentWorkspaceTool(slots: [.init(name: "canvas", summary: "Drawing")])
        try session.updateWorkspace {
            $0.h5.files["index.html"] = "old"
        }
        let turn = session.addUserMessage("new")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            XCTAssertFalse(session.isCurrentWorkspaceResultSelected)
            try session.prepareWorkspace("create")
            let output = try await tool.execute(arguments: ["op": .string("write"), "target": .string("canvas")], session: session)
            guard case .json = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertTrue(session.isCurrentWorkspaceResultSelected)
            XCTAssertTrue(session.workspace.h5.files.isEmpty)
            XCTAssertFalse(session.workspace.h5.isShown)
            XCTAssertEqual(session.workspace.shownSlot, "canvas")
            session.setWorkspaceVisibilityPreference(false)
            XCTAssertFalse(session.isCurrentWorkspaceResultSelected)
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertEqual(session.turnRecord(turnID: turn)?.workspaceReference.flatMap(session.workspaceVersion)?.shownSlot, "canvas")
    }

    func testReadWorkspaceFilePagesLosslessly() async throws {
        let session = AISession(id: "paged-workspace")
        let tool = AppAgentWorkspaceTool()
        let text = String(repeating: "字⚙️/\n", count: 6000)
        _ = try await tool.execute(arguments: [
            "op": .string("write"), "files": .object(["index.html": .string(text)])
        ], session: session)
        var args: [String: JSONValue] = ["op": .string("read"), "path": .string("index.html")]
        var combined = ""
        for _ in 0..<6 {
            guard case .json(let page) = try await tool.execute(arguments: args, session: session) else {
                return XCTFail("Cannot read page")
            }
            XCTAssertLessThan(try JSONEncoder().encode(page).count, 32768)
            combined += try XCTUnwrap(page.objectValue?["text"]?.stringValue)
            guard let offset = page.objectValue?["nextOffset"] else {
                break
            }
            args["offset"] = offset
        }
        XCTAssertEqual(combined, text)
    }

    @MainActor
    func testContentReceiptDoesNotReadLiveDiagnostics() async throws {
        let session = AISession(id: "content-receipt")
        let tool = AppAgentWorkspaceTool()
        let previous = AppAgentWorkspaceTool.liveReporter
        defer {
            AppAgentWorkspaceTool.liveReporter = previous
        }
        var liveReads = 0
        AppAgentWorkspaceTool.liveReporter = { target in
            if target === session {
                liveReads += 1
            }
            return nil
        }
        _ = try await tool.execute(arguments: [
            "op": .string("write"), "files": .object(["index.html": .string("draft")])
        ], session: session)
        _ = try await tool.execute(arguments: [
            "op": .string("edit"), "path": .string("index.html"), "old": .string("draft"), "new": .string("ready")
        ], session: session)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "ready")
        XCTAssertEqual(liveReads, 0)
        _ = try await tool.execute(arguments: ["op": .string("read")], session: session)
        XCTAssertEqual(liveReads, 1)
    }

    func testHeadlessSlotAPIsPersistAndIsolateSessionInstances() async throws {
        let storage = InMemorySessionStorage()
        let owner = agent(storage)
        let session = await owner.createSession()
        let other = AISession(id: session.id)
        XCTAssertEqual(session.slotContent(slot: "missing"), [:])
        XCTAssertEqual(session.slotState(slot: "missing"), [:])
        try await Task.detached {
            try session.updateSlotContent(["items": "one", "remove": "x"], slot: "canvas")
            try session.updateSlotContent(["remove": nil], slot: "canvas")
            try session.updateSlotState(["zoom": "12"], slot: "canvas")
            try session.updateH5State(["tab": "2"])
        }.value
        XCTAssertEqual(session.slotContent(slot: "canvas"), ["items": "one"])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
        XCTAssertEqual(other.slotContent(slot: "canvas"), [:], "Same id must not imply shared data")
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertFalse(session.workspace.slots["canvas"]?.isShown ?? true)
        XCTAssertThrowsError(try session.updateSlotState(["x": "bad"], slot: "../invalid"))
        XCTAssertThrowsError(try session.updateH5State([
            "big": String(repeating: "a", count: SessionWorkspaceLimits.maximumStateBytes + 1)
        ]))
        for _ in 0..<100 {
            if try await storage.load(id: session.id)?.workspace == session.workspace {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let saved = try await storage.load(id: session.id)
        XCTAssertEqual(saved?.workspace, session.workspace, "No UI installation or manual save needed")
        let restarted = agent(storage)
        try await restarted.restoreAll()
        XCTAssertEqual(restarted.session(id: session.id)?.workspace, session.workspace)
    }

    func testInterfaceSaveRetriesLatestSnapshotAndCapturesUpdatesDuringSaving() async throws {
        // 分别锁住“只靠重试恢复”和“saving 期间新写另排保存”，避免两者互相掩盖回归。
        for updateDuringSave in [false, true] {
            let began = expectation(description: "first save began")
            let saved = expectation(description: "latest state saved")
            let storage = WorkspaceRetryStorage(began: began, saved: saved)
            let owner = agent(storage)
            let session = await owner.createSession()
            try session.updateSlotContent(["items": "old"], slot: "canvas")
            await fulfillment(of: [began], timeout: 2)
            XCTAssertFalse(session.interfaceSavePending, "Clear queue flag before saving")
            if updateDuringSave {
                try session.updateSlotContent(["items": "new"], slot: "canvas")
                try session.updateSlotState(["zoom": "13"], slot: "canvas")
                try await Task.sleep(nanoseconds: 400_000_000)
            }
            await storage.releaseFirstSave()
            await fulfillment(of: [saved], timeout: 3)
            try await Task.sleep(nanoseconds: 400_000_000)
            let attempts = await storage.attempts
            XCTAssertEqual(attempts.count, updateDuringSave ? 3 : 2)
            XCTAssertEqual(attempts.first?.workspace?.slots["canvas"]?.content["items"], "old")
            XCTAssertEqual(attempts.last?.workspace, session.workspace, "Retry takes latest snapshot")
        }
    }

    func testRestoreRejectsInvalidWorkspaceButRetainsChat() async throws {
        let storage = InMemorySessionStorage()
        let invalidWorkspaces = [
            SessionWorkspace(h5: .init(files: ["../escape.js": "bad"])),
            SessionWorkspace(slots: ["aa_h5": .init(isShown: true)]),
            SessionWorkspace(slots: ["a": .init(content: [
                "x": String(repeating: "a", count: SessionWorkspaceLimits.maximumSlotContentBytes)
            ])])
        ]
        for (index, workspace) in invalidWorkspaces.enumerated() {
            try await storage.save(session: SessionSnapshot(
                id: "invalid-\(index)", title: "Keep chat", createdAt: Date(), updatedAt: Date(),
                messages: [.init(role: .user, content: [.text("keep chat")])],
                ownerAgentID: "workspace", workspace: workspace
            ))
        }
        let owner = agent(storage)
        try await owner.restoreAll()
        XCTAssertEqual(owner.allSessions.count, invalidWorkspaces.count)
        for session in owner.allSessions {
            XCTAssertEqual(session.title, "Keep chat")
            XCTAssertEqual(session.messages.first?.text, "keep chat")
            XCTAssertEqual(session.workspace, SessionWorkspace())
        }
    }

    func testPanelAndWorkspaceSurviveRestartAndTrash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let first = agent(FileSessionStorage(directory: root))
        let session = await first.createSession(title: "Demo")
        session.setChatPanel(.full)
        try session.updateWorkspace { workspace in
            workspace.isShown = true
            workspace.h5.files["index.html"] = "<p>hi</p>"
            workspace.h5.state["tab"] = "2"
            workspace.slots["map"] = SessionWorkspace.Slot(
                isShown: true, content: ["items": "business data"], state: ["camera": "{\"zoom\":12.5}"]
            )
        }
        try await first.sessionManager.saveSession(session)
        try await first.archiveSession(session.id)
        let restarted = agent(FileSessionStorage(directory: root))
        try await restarted.restoreAll()
        let restored = try await restarted.sessionManager.restoreArchivedSession(session.id)
        XCTAssertEqual(restored.chatPanel, .full)
        XCTAssertEqual(restored.workspace, session.workspace)
        XCTAssertEqual(restored.workspace.slots["map"]?.state["camera"], "{\"zoom\":12.5}")
        XCTAssertEqual(restored.workspace.slots["map"]?.content, ["items": "business data"])
    }

    func testOversizedOrInvalidChangeIsRejectedWhole() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Limits")
        try session.updateWorkspace { workspace in
            workspace.h5.files["index.html"] = "ok"
        }
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.title = "changed"
            workspace.h5.files["../escape.js"] = "x"
        })
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.h5.state["big"] = String(repeating: "a", count: SessionWorkspaceLimits.maximumStateBytes + 1)
        })
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.slots["map"] = SessionWorkspace.Slot(isShown: true)
            workspace.slots["aa_h5"] = SessionWorkspace.Slot(isShown: true)
        })
        XCTAssertEqual(session.workspace.title, "")
        XCTAssertTrue(session.workspace.slots.isEmpty)
        XCTAssertEqual(session.workspace.h5.files, ["index.html": "ok"])
        XCTAssertTrue(session.workspace.h5.state.isEmpty)
    }

    func testSelectionGuideRequiresBidirectionalSlotAndAppearsOnce() throws {
        let readOnly = AppAgentWorkspaceSlot(name: "feed", summary: "Feed", events: ["change": "id"])
        let first = AppAgentWorkspaceSlot(name: "one", summary: "One", commands: ["pick": "id"], events: ["tap": "id"])
        let second = AppAgentWorkspaceSlot(name: "two", summary: "Two", commands: ["pick": "id"], events: ["tap": "id"])
        let hint = "link selection both ways"
        let passive = try XCTUnwrap(AppAgentWorkspaceTool(slots: [readOnly]).guides["feed"])
        XCTAssertFalse(passive.contains(hint))
        let active = AppAgentWorkspaceTool(slots: [first, second])
        XCTAssertFalse(active.description.contains(hint))
        XCTAssertFalse(try XCTUnwrap(active.usageGuide).contains(hint))
        XCTAssertFalse(try XCTUnwrap(active.guides["h5"]).contains("Command pick"))
        let guide = try XCTUnwrap(active.guides["one"])
        XCTAssertFalse(guide.contains("SLOT two"))
        XCTAssertEqual(guide.components(separatedBy: hint).count, 2)
    }

    func testHiddenH5WithoutShownSlotHasNoContent() {
        var workspace = SessionWorkspace(isShown: true, h5: SessionWorkspace.H5(files: ["index.html": "<p>hi</p>"]))
        XCTAssertTrue(workspace.hasContent)
        workspace.h5.isShown = false
        XCTAssertFalse(workspace.hasContent)
        workspace.slots["map"] = SessionWorkspace.Slot(isShown: true)
        XCTAssertTrue(workspace.hasContent)
    }

    func testSlotContentAndStateHaveIndependentTwoMiBBudgets() throws {
        let session = AISession(id: "slot-budgets")
        XCTAssertEqual(SessionWorkspace.Slot().content, [:])
        XCTAssertEqual(SessionWorkspace.Slot().state, [:])
        let limit = 2_097_152
        try session.updateWorkspace { workspace in
            workspace.slots["canvas"] = .init(
                content: ["x": String(repeating: "a", count: limit - 1)],
                state: ["x": String(repeating: "b", count: limit - 1)]
            )
        }
        let accepted = session.workspace
        for content in [true, false] {
            XCTAssertThrowsError(try session.updateWorkspace { workspace in
                workspace.title = "rejected"
                if content {
                    workspace.slots["canvas"]?.content["x"] = String(repeating: "a", count: limit)
                } else {
                    workspace.slots["canvas"]?.state["x"] = String(repeating: "b", count: limit)
                }
            })
            XCTAssertEqual(session.workspace, accepted)
        }
        let data = try JSONEncoder().encode(accepted)
        XCTAssertEqual(try JSONDecoder().decode(SessionWorkspace.self, from: data), accepted)
    }

    func testChatPanelOperationOnlyChangesSessionData() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Panel")
        XCTAssertEqual(session.chatPanel, .half)
        let output = try await SessionTool().execute(
            arguments: ["op": .string("chat_panel"), "state": .string("collapsed")], session: session
        )
        XCTAssertEqual(session.chatPanel, .collapsed)
        if case .error(let message) = output {
            XCTFail(message)
        }
        let rejected = try await SessionTool().execute(
            arguments: ["op": .string("chat_panel"), "state": .string("expanded")], session: session
        )
        guard case .error = rejected else {
            return XCTFail("bad state should be rejected")
        }
        XCTAssertEqual(session.chatPanel, .collapsed)
    }

    /// 四个绑定状态各自独立：对话面板收成小球、只剩工作区展开也算前台；App 不 active 或界面隐藏都不算。
    /// 别的界面绑定着时，只有前台界面能接管；解除只清自己写的那份。
    func testUIBindingStatesStayIndependentAndOwnedByWriter() {
        let session = AISession(id: "binding")
        XCTAssertNil(session.uiBinding)

        let ballWithWorkspace = SessionUIBinding(isUIVisible: true, isChatPanelExpanded: false,
                                                 isWorkspaceExpanded: true, isApplicationActive: true)
        XCTAssertFalse(ballWithWorkspace.isChatPanelVisible)
        XCTAssertTrue(ballWithWorkspace.isWorkspaceVisible)
        XCTAssertTrue(ballWithWorkspace.isForeground)

        var inactive = ballWithWorkspace
        inactive.isApplicationActive = false
        XCTAssertFalse(inactive.isForeground)
        var hidden = ballWithWorkspace
        hidden.isUIVisible = false
        XCTAssertFalse(hidden.isForeground, "Hidden UI keeps the binding but nothing is on screen")
        var ballOnly = ballWithWorkspace
        ballOnly.isWorkspaceExpanded = false
        XCTAssertFalse(ballOnly.isForeground)

        let first = ObjectIdentifier(SessionWorkspaceTests.self)
        let second = ObjectIdentifier(AISession.self)
        session.setUIBinding(ballWithWorkspace, owner: first, takesOver: false)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace)
        session.setUIBinding(hidden, owner: second, takesOver: false)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace, "A background UI cannot overwrite another UI's binding")
        session.clearUIBinding(owner: second)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace)
        session.setUIBinding(hidden, owner: second, takesOver: true)
        XCTAssertEqual(session.uiBinding, hidden)
        session.clearUIBinding(owner: second)
        XCTAssertNil(session.uiBinding)
    }
}

private actor WorkspaceRetryStorage: SessionStorage {
    let began: XCTestExpectation
    let saved: XCTestExpectation
    private var firstSave: CheckedContinuation<Void, Never>?
    private(set) var attempts: [SessionSnapshot] = []

    init(began: XCTestExpectation, saved: XCTestExpectation) {
        self.began = began
        self.saved = saved
    }

    func save(session: SessionSnapshot) async throws {
        attempts.append(session)
        if attempts.count == 1 {
            await withCheckedContinuation { continuation in
                firstSave = continuation
                began.fulfill()
            }
            throw CocoaError(.fileWriteUnknown)
        }
        if attempts.count == 2 {
            saved.fulfill()
        }
    }

    func releaseFirstSave() {
        firstSave?.resume()
        firstSave = nil
    }

    func load(id: String) async throws -> SessionSnapshot? {
        attempts.last
    }

    func loadAll() async throws -> [SessionSnapshot] {
        []
    }

    func delete(id: String) async throws {
    }
}

#if canImport(UIKit)
extension SessionWorkspaceTests {
    @MainActor
    func testSlotAPIsAndPageBindBothDictionariesWithoutH5Reload() async throws {
        let agent = agent(InMemorySessionStorage())
        let session = await agent.createSession()
        let background = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let host = WorkspaceSlotSpy()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        workspace.configure(host: host)
        defer {
            workspace.tearDown()
        }
        try session.updateSlotContent(["items": "one"], slot: "canvas")
        try session.updateSlotState(["zoom": "12"], slot: "canvas")
        try background.updateSlotContent(["items": "background"], slot: "canvas")
        XCTAssertEqual(session.slotContent(slot: "canvas"), ["items": "one"])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
        XCTAssertEqual(background.slotContent(slot: "canvas"), ["items": "background"])
        XCTAssertEqual(session.slotContent(slot: "missing"), [:])
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<p>content</p>"
            data.slots["canvas"]?.isShown = true
        }
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        XCTAssertEqual(host.binds, 1)
        XCTAssertTrue(host.session === session)
        XCTAssertEqual(host.content, ["items": "one"])
        XCTAssertEqual(host.state, ["zoom": "12"])
        let webView = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).first { view in
            view is WKWebView
        })
        try session.updateSlotContent(["items": "two"], slot: "canvas")
        try page.render(session: session)
        XCTAssertEqual(host.binds, 2)
        XCTAssertEqual(host.content, ["items": "two"])
        XCTAssertTrue(webView.superview != nil, "Slot content must not replace the WebView")
        try session.updateH5State(["tab": "changed"])
        try page.render(session: session)
        XCTAssertEqual(host.binds, 2, "H5 state must not rebind the slot")
        try session.updateSlotContent(["items": nil], slot: "canvas")
        XCTAssertEqual(session.slotContent(slot: "canvas"), [:])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
    }
}

@MainActor
private final class WorkspaceSlotSpy: AppAgentWorkspaceHost, AppAgentWorkspaceSlotView {
    let view = UIView()
    var binds = 0
    weak var session: AISession?
    var content: [String: String] = [:]
    var state: [String: String] = [:]

    func workspaceIsEnabled() -> Bool {
        true
    }

    var workspaceSlots: [AppAgentWorkspaceSlot] {
        [AppAgentWorkspaceSlot(name: "canvas", summary: "Native test canvas")]
    }

    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        self
    }

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        binds += 1
        self.session = session
        self.content = content
        self.state = state
    }

    func unbind() {
        session = nil
    }

    func dispose() {
    }
}
#endif
