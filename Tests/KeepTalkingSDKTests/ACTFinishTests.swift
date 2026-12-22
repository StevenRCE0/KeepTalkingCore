import Testing

@testable import KeepTalkingSDK

struct ACTFinishTests {
    @Test("the finish call names the calls to pass on word for word")
    func parsesDecision() throws {
        let picked = try #require(ACTFinish.parse(#"{"summary":" Found 3 files. ","raw":[2,"3"]}"#))
        #expect(picked.summary == "Found 3 files.")
        #expect(picked.raw == [2, 3])

        let none = try #require(ACTFinish.parse(#"{"summary":"Done."}"#))
        #expect(none.raw.isEmpty)

        #expect(ACTFinish.parse("not json") == nil)
    }

    @Test("the finish tool requires a summary and offers the raw calls")
    func finishToolSchema() {
        let tool = KeepTalkingOrchestrationActuator.makeFinishTool()
        #expect(tool.functionName == "kt_act_finish")
        #expect(String(describing: tool.parameters["required"]).contains("summary"))
        #expect(String(describing: tool.parameters["properties"]).contains("raw"))
    }

    @Test("a refusal decides the report, otherwise the last action call does")
    func reportOutcome() {
        typealias Actuator = KeepTalkingOrchestrationActuator
        let failed = KeepTalkingActionCallOutcome.failed(reason: "offline")
        #expect(Actuator.reportOutcome([.done, .refused(.denied), nil]) == .refused(.denied))
        #expect(Actuator.reportOutcome([failed, .done]) == .done)
        #expect(Actuator.reportOutcome([.done, failed, nil]) == failed)
        #expect(Actuator.reportOutcome([nil]) == .done)
        #expect(Actuator.reportOutcome([]) != .done)
    }
}
