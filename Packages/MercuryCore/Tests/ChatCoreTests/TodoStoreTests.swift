import Foundation
import MercuryKit
import Testing

@testable import ChatCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func rows(_ text: String) -> [TranscriptMessage] {
    json(text).arrayValue!.compactMap(TranscriptMessage.init(json:))
}

private func event(_ type: String, _ payload: String = "{}") -> GatewayEvent {
    GatewayEvent(type: type, sessionID: "ab12cd34", payload: json(payload))
}

@MainActor
@Suite("Todo list")
struct TodoStoreTests {
    private func toolNames(_ store: TranscriptStore) -> [String] {
        store.items.compactMap { item in
            if case .tool(let tool) = item { return tool.name }
            return nil
        }
    }

    @Test func aTodoToolFeedsTheListAndDrawsNoRow() {
        let store = TranscriptStore()
        store.appendUserMessage("plan it")
        store.apply(event("message.start"))
        store.apply(event("tool.generating", #"{"name":"todo_list"}"#))
        #expect(store.generatingToolName == nil)
        store.apply(event("tool.start", #"{"tool_id":"t1","name":"todo_list","args":{"todos":[]}}"#))
        store.apply(event(
            "tool.complete",
            #"{"tool_id":"t1","name":"todo_list","todos":[{"id":"1","content":"Read","status":"in_progress"}],"revision":1}"#))
        #expect(store.todos?.revision == 1)
        #expect(store.todos?.items.map(\.content) == ["Read"])
        #expect(toolNames(store).isEmpty)
    }

    @Test func onlyNewerRevisionsApply() {
        let store = TranscriptStore()
        store.apply(event("todo.updated", #"{"todos":[{"id":"1","content":"A","status":"in_progress"}],"revision":2}"#))
        store.apply(event(
            "tool.complete",
            #"{"tool_id":"t1","name":"todo","todos":[{"id":"1","content":"B","status":"pending"}],"revision":2}"#))
        store.apply(event("todo.updated", #"{"todos":[{"id":"1","content":"C","status":"pending"}],"revision":1}"#))
        #expect(store.todos?.items.map(\.content) == ["A"])
        store.apply(event("todo.updated", #"{"todos":[],"revision":3}"#))
        #expect(store.todos?.revision == 3)
        #expect(store.todos?.items.isEmpty == true)
    }

    @Test func aResumeSeedsTheListAndNullClearsIt() {
        let store = TranscriptStore()
        store.seedTodos(TodoState(items: [TodoItem(id: "1", content: "A", status: .pending)], revision: 4))
        #expect(store.todos?.revision == 4)
        store.seedTodos(nil)
        #expect(store.todos == nil)
    }

    @Test func hydratedTodoRowsAreHidden() {
        let store = TranscriptStore()
        store.hydrate(rows(#"""
            [{"id":1,"role":"user","content":"go"},
             {"id":2,"role":"tool","tool_name":"todo_list","tool_call_id":"c1"},
             {"id":3,"role":"tool","tool_name":"terminal","tool_call_id":"c2","content":"ok"}]
            """#))
        #expect(toolNames(store) == ["terminal"])
    }

    @Test func summaryAndOutline() {
        let state = TodoState(items: [
            TodoItem(id: "1", content: "Plan", status: .completed),
            TodoItem(id: "2", content: "Build", status: .inProgress),
            TodoItem(id: "3", content: "Sub", status: .pending, parent: "2"),
            TodoItem(id: "4", content: "Orphan", status: .cancelled, parent: "zz"),
        ], revision: 2)
        let summary = TodoSummary(state)
        #expect(summary.done == 1)
        #expect(summary.total == 4)
        #expect(summary.current?.id == "2")
        #expect(!summary.allSettled)
        #expect(TodoOutline.rows(state.items).map { "\($0.item.id):\($0.depth)" } == ["1:0", "2:0", "3:1", "4:0"])
        let done = TodoState(items: [
            TodoItem(id: "1", content: "Plan", status: .completed),
            TodoItem(id: "2", content: "Skip", status: .cancelled),
        ], revision: 3)
        #expect(TodoSummary(done).allSettled)
        #expect(TodoSummary(done).current == nil)
    }

    @Test func aParentCycleStillListsEveryItem() {
        let items = [
            TodoItem(id: "a", content: "A", status: .pending, parent: "b"),
            TodoItem(id: "b", content: "B", status: .pending, parent: "a"),
        ]
        #expect(TodoOutline.rows(items).map { "\($0.item.id):\($0.depth)" } == ["a:0", "b:0"])
    }
}
