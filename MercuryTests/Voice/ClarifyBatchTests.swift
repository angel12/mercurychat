import Foundation
import MercuryKit
import Testing


/// `ClarifyBatch` paging state (issue #125). `ClarifySheet` has no view test
/// seam, so the decisions it makes — how a batch absorbs locks that arrive
/// while it is on screen (PR #126 review) — live here as pure value logic.
@Suite("ClarifyBatch")
struct ClarifyBatchTests {
    private func request(
        qids: [String] = ["q1", "q2", "q3"], locked: [String: String] = [:]
    ) -> ClarifyRequest {
        var request = ClarifyRequest(
            payload: .object(["request_id": .string("srq-b1")]), sessionID: "rt1")!
        request.serverRequestID = "srq-b1"
        request.questions = qids.map {
            ClarifyRequest.Question(qid: $0, question: "\($0)?", choices: [], multiSelect: false)
        }
        request.lockedAnswers = locked
        return request
    }

    @Test("Remote locks discard text and selections only when the displayed qid changes")
    func rebaseDraft() {
        for useText in [true, false] {
            var batch = ClarifyBatch(request())
            _ = batch.recordAndAdvance("first")
            var draft = ClarifyDraft()
            if useText { draft.text = "typed" } else { draft.toggle("pick", multiSelect: true) }
            let original = draft
            _ = batch.rebase(lockedAnswers: ["q1": "remote"], draft: &draft)
            #expect(draft == original)
            _ = batch.rebase(lockedAnswers: ["q2": "remote"], draft: &draft)
            #expect(batch.current?.qid == "q3")
            #expect(draft == ClarifyDraft())
        }
    }

    @Test("When a remote lock finishes the batch a retry needs no current question")
    func retryAfterFinalLock() {
        var batch = ClarifyBatch(request(qids: ["q1", "q2"]))
        _ = batch.recordAndAdvance("local")
        var draft = ClarifyDraft()
        draft.text = "discard"
        let sent = batch.rebase(lockedAnswers: ["q2": "remote"], draft: &draft)
        #expect(batch.current == nil)
        #expect(draft == ClarifyDraft())
        #expect(batch.answers == ["q1": "local", "q2": "remote"])
        #expect(batch.answers == sent)
    }

    @Test("Typed and selected answers replace one another")
    func exclusiveDraft() {
        var draft = ClarifyDraft()
        draft.text = "typed"
        draft.toggle("B", multiSelect: true)
        draft.toggle("A", multiSelect: true)
        #expect(draft.text.isEmpty)
        #expect(draft.answer == "A, B")
        draft.text = "edited"
        #expect(draft.selected.isEmpty)
        #expect(draft.answer == "edited")
        draft.toggle("A", multiSelect: false)
        draft.toggle("B", multiSelect: false)
        #expect(draft.answer == "B")
        draft.toggle("B", multiSelect: false)
        #expect(draft.answer.isEmpty)
    }

    @Test("An overlapping prompt waits its turn and appears when the visible one clears")
    func overlappingPrompts() throws {
        let clarify = ChatSheet.clarify(request())
        let sudo = ChatSheet.sudo(try #require(SudoRequest(event: GatewayEvent(
            type: GatewayEvent.Kind.sudoRequest, sessionID: "rt1",
            payload: .object(["request_id": .string("sudo1")])))))
        let secret = ChatSheet.secret(try #require(SecretRequest(event: GatewayEvent(
            type: GatewayEvent.Kind.secretRequest, sessionID: "rt1",
            payload: .object(["request_id": .string("secret1"), "prompt": .string("Key")])))))
        #expect(ChatSheet.next(current: nil, pending: [clarify]) == clarify)
        #expect(ChatSheet.next(current: sudo, pending: [clarify, sudo, secret]) == sudo)
        #expect(ChatSheet.next(current: sudo, pending: [clarify, secret]) == clarify)
        #expect(ChatSheet.next(current: clarify, pending: [secret]) == secret)
        #expect(ChatSheet.next(current: secret, pending: []) == nil)
    }

    @Test("rebase drops a newly locked question and keeps the user's other answers")
    func rebaseDropsLockedQuestionKeepsAnswers() {
        var batch = ClarifyBatch(request())
        #expect(batch.recordAndAdvance("a1") == nil)  // q1 answered, now on q2
        #expect(batch.current?.qid == "q2")

        let completed = batch.rebase(lockedAnswers: ["q2": "locked2"])

        #expect(completed == nil)
        #expect(batch.pending.map(\.qid) == ["q1", "q3"])
        #expect(batch.current?.qid == "q3")
        #expect(batch.questionNumber == 2)
        #expect(batch.totalQuestions == 2)
        #expect(batch.answers == ["q1": "a1", "q2": "locked2"])
    }

    @Test("rebase keeps the page on screen when a question behind it locks")
    func rebaseKeepsCurrentPage() {
        var batch = ClarifyBatch(request())
        _ = batch.recordAndAdvance("a1")
        _ = batch.recordAndAdvance("a2")  // on q3
        _ = batch.rebase(lockedAnswers: ["q1": "locked1"])

        #expect(batch.current?.qid == "q3")
        #expect(batch.answers == ["q1": "locked1", "q2": "a2"])
    }

    @Test("a locked value overrides an answer the user already gave")
    func lockedValueIsAuthoritative() {
        var batch = ClarifyBatch(request())
        _ = batch.recordAndAdvance("mine")
        _ = batch.rebase(lockedAnswers: ["q1": "theirs"])

        #expect(batch.answers["q1"] == "theirs")
        #expect(batch.current?.qid == "q2")
    }

    @Test("rebase returns the completed answers when the lock took the last open page")
    func rebaseCompletesWhenNothingIsLeft() {
        var batch = ClarifyBatch(request())
        _ = batch.recordAndAdvance("a1")
        _ = batch.recordAndAdvance("a2")  // on q3, the final page

        let completed = batch.rebase(lockedAnswers: ["q3": "locked3"])

        #expect(completed == ["q1": "a1", "q2": "a2", "q3": "locked3"])
        #expect(batch.current == nil)
    }

    // MARK: Submit step (PR #126 review)

    /// The input is only cleared for a *local* step. A send can fail, and
    /// the sheet then stays up with the error — the answer the user typed
    /// or picked must still be there so Send retries it.
    @Test("a single-question answer is sent and the input kept until confirmation")
    func singleQuestionKeepsInput() {
        let step = ClarifySubmitStep(answer: "main", batch: nil)
        #expect(step == .sendSingle("main"))
        #expect(!step.clearsInput)
    }

    @Test("advancing to the next batch page clears the input for it")
    func nextPageClearsInput() {
        let step = ClarifySubmitStep(answer: "a1", batch: ClarifyBatch(request()))
        guard case .nextPage(let next) = step else {
            Issue.record("expected .nextPage, got \(step)")
            return
        }
        #expect(next.current?.qid == "q2")
        #expect(step.clearsInput)
    }

    @Test("the final batch page sends everything and keeps the input")
    func finalPageKeepsInput() {
        var batch = ClarifyBatch(request(qids: ["q1", "q2"]))
        _ = batch.recordAndAdvance("a1")
        let step = ClarifySubmitStep(answer: "a2", batch: batch)
        #expect(step == .sendBatch(["q1": "a1", "q2": "a2"]))
        #expect(!step.clearsInput)
    }

    /// The sheet keeps its stored batch on the final page (the completed
    /// copy is never written back), so a retry after a failed send records
    /// that same page again: the same completed answers, nothing doubled,
    /// nothing skipped.
    @Test("a retry on the final page resubmits the same completed answers")
    func finalPageRetryResubmits() {
        var batch = ClarifyBatch(request())
        _ = batch.recordAndAdvance("a1")
        _ = batch.recordAndAdvance("a2")
        let first = ClarifySubmitStep(answer: "a3", batch: batch)
        let retry = ClarifySubmitStep(answer: "a3", batch: batch)
        #expect(first == .sendBatch(["q1": "a1", "q2": "a2", "q3": "a3"]))
        #expect(retry == first)
        #expect(batch.current?.qid == "q3")
    }

    /// A multi-select answer is read only as a JSON array; anything else is
    /// one typed ("Other") answer, so "A, B" would reach the agent as a
    /// single made-up choice.
    @Test("a batch multi-select answer is sent as a JSON array")
    func batchMultiSelectIsAJSONArray() throws {
        let step = ClarifySubmitStep(
            picks: ["Fast / cheap", #"Say "hi""#], batch: ClarifyBatch(request(qids: ["q0"])))
        guard case .sendBatch(let answers) = step else {
            Issue.record("expected sendBatch, got \(step)")
            return
        }
        let encoded = try #require(answers["q0"])
        let decoded = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String]
        #expect(decoded == ["Fast / cheap", #"Say "hi""#])
    }

    /// The legacy single-question path predates the JSON-array contract.
    @Test("a single-question multi-select keeps the joined answer")
    func singleMultiSelectStaysJoined() {
        #expect(ClarifySubmitStep(picks: ["A", "B"], batch: nil) == .sendSingle("A, B"))
    }

    @Test("a one-question request is not presented as a batch")
    func oneQuestionIsSingle() {
        #expect(ClarifyBatch(request(qids: ["q0"])).isSingleQuestion)
        #expect(!ClarifyBatch(request()).isSingleQuestion)
        // Still a batch while other questions are locked: Skip all keeps
        // its cancel-all meaning there.
        #expect(!ClarifyBatch(request(locked: ["q1": "a", "q2": "b"])).isSingleQuestion)
    }
}
