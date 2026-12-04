import Testing

@testable import KeepTalkingSDK

struct ACTFinishTests {
    @Test("the finish call keeps call history only when asked")
    func parsesDecision() throws {
        let kept = try #require(ACTFinish.parse(#"{"summary":" Found 3 files. ","keep_call_history":true}"#))
        #expect(kept.summary == "Found 3 files.")
        #expect(kept.keepCallHistory)

        let dropped = try #require(ACTFinish.parse(#"{"summary":"Done."}"#))
        #expect(!dropped.keepCallHistory)

        #expect(ACTFinish.parse("not json") == nil)
    }

    @Test("the finish tool requires a summary and offers the history flag")
    func finishToolSchema() {
        let tool = KeepTalkingOrchestrationActuator.makeFinishTool()
        #expect(tool.functionName == "kt_act_finish")
        #expect(String(describing: tool.parameters["required"]).contains("summary"))
        #expect(String(describing: tool.parameters["properties"]).contains("keep_call_history"))
    }
}
