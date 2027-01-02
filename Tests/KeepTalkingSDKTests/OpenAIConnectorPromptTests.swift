import Foundation
import Testing

@testable import KeepTalkingSDK

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite(.serialized)
struct OpenAIConnectorPromptTests {
    @Test("system prompt routes actions through ACT")
    func actionsUseACTTool() {
        let prompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: KeepTalkingOrchestrationActuator.promptToolNames,
                contextTranscript: "",
                currentDate: "2024-01-15T10:00:00Z",
                platform: "macOS"
            )
        )

        // Asserted as invariant fragments rather than whole sentences: the
        // contract is "route actions through kt_run_action, and ACT owns tool
        // discovery", not the exact copy, which gets edited often.
        #expect(
            prompt.contains(
                "\(KeepTalkingOrchestrationActuator.runActionToolFunctionName)(action_id, task)"
            )
        )
        #expect(prompt.contains("end-to-end"))
        #expect(prompt.contains("ACT agent"))
        #expect(prompt.contains("tool discovery"))
        #expect(!prompt.contains("listing tool"))
    }

    @Test("system prompt prefers already provided attachments over attachment tools")
    func currentTurnAttachmentsArePreferred() {
        let prompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: KeepTalkingOrchestrationActuator.promptToolNames,
                currentPromptIncludesAttachments: true,
                currentPromptShouldAvoidAutomaticToolUse: true,
                contextTranscript: "",
                currentDate: "2024-01-15T10:00:00Z",
                platform: "macOS"
            )
        )

        #expect(
            prompt.contains(
                "Use those provided files or images directly before considering any tool call."
            )
        )
        #expect(prompt.contains("Do not call attachment tools"))
    }

    @Test("ask-for-file lead text tells the model the attachment is already present")
    func attachmentInjectionLeadTextIsSelfDescribing() {
        // This guidance used to live in the system prompt. It now rides with the
        // injected file itself, so it is asserted where it actually is.
        let text = AIPromptPresets.attachmentInjectionLeadText(
            filename: "report.pdf",
            isImage: false
        )

        #expect(text.contains("report.pdf"))
        #expect(text.contains("the user-provided attachment you just requested"))
        #expect(text.contains("already included in this turn"))
        #expect(text.contains("Do not call context attachment tools"))
    }

    @Test("system prompt includes response language preference")
    func responseLanguagePreferenceIsInjected() {
        let prompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: KeepTalkingOrchestrationActuator.promptToolNames,
                contextTranscript: "",
                currentDate: "2024-01-15T10:00:00Z",
                platform: "macOS",
                responseLanguages: ["Chinese (Simplified)", "Japanese"]
            )
        )

        #expect(
            prompt.contains(
                "Respond only in these languages unless the user explicitly requests another language: Chinese (Simplified), Japanese."
            )
        )
    }

    @Test("system prompt documents self-contained block/inline HTML and app CSS classes/variables")
    func inlineHTMLPresentationIsIncluded() {
        let normalPrompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: KeepTalkingOrchestrationActuator.promptToolNames,
                contextTranscript: "",
                currentDate: "2027-01-02T00:00:00Z",
                platform: "macOS"
            )
        )
        let conversationOnlyPrompt = OpenAIConnector.keepTalkingSystemPrompt(
            OrchestrationPromptFactor.groupChat(
                tools: KeepTalkingOrchestrationActuator.promptToolNames,
                contextTranscript: "",
                currentDate: "2027-01-02T00:00:00Z",
                platform: "macOS",
                modelProfile: AIModelProfile(supportsToolCalling: false)
            )
        )

        for prompt in [normalPrompt, conversationOnlyPrompt] {
            #expect(prompt.contains("§ Formatting & Inline HTML"))
            #expect(prompt.contains("no external resources"))
            #expect(prompt.contains("<link"))
            #expect(prompt.contains("<iframe>"))
            #expect(prompt.contains("<script>"))
            #expect(prompt.contains("kt-block"))
            #expect(prompt.contains("<div class=\"kt-block\">"))
            #expect(prompt.contains("kt-pill"))
            #expect(prompt.contains("kt-positive"))
            #expect(prompt.contains("kt-muted"))
            #expect(prompt.contains("--code-block-bg"))
            #expect(prompt.contains("--fg"))
            #expect(prompt.contains("--chip-bg"))
            #expect(prompt.contains("--link"))
        }
    }

    @Test("a context style decides which sections exist and in what order")
    func factorsAreTheStyle() {
        let tools = KeepTalkingOrchestrationActuator.promptToolNames
        let noAnnotation: [OrchestrationPromptFactor] = [
            .identity(opening: "You are a KeepTalking participant working on a canvas."),
            .environment(platform: "macOS", currentDate: "2026-10-29 10:00", datePlacement: .systemPrompt),
            .privacy,
            .actionRouting(runAction: tools[.runAction], skillMetainfo: tools[.skillMetainfo]),
            .conversationContext(transcript: "Available actions:\n- action: X", scope: .whole),
        ]
        let prompt = OpenAIConnector.keepTalkingSystemPrompt(noAnnotation)

        #expect(prompt.hasPrefix("You are a KeepTalking participant working on a canvas."))
        #expect(prompt.contains(tools[.runAction]))
        #expect(!prompt.contains("THREAD ANNOTATION"))
        #expect(!prompt.contains(tools[.markTurningPoint]))
        #expect(!prompt.contains(tools[.searchThreads]))
        #expect(prompt.hasSuffix("- action: X"))
    }

    @Test("the orchestrated group chat leaves per-turn detail to the turn context")
    func orchestratedGroupChatDefersPerTurnDetail() {
        let note = KeepTalkingSideNoteDTO(
            key: "plan", value: "ship it", isArchived: false, versionCounter: 1, versionWriter: UUID()
        )
        let factors = OrchestrationPromptFactor.groupChat(
            tools: KeepTalkingOrchestrationActuator.promptToolNames,
            currentPromptIncludesAttachments: true,
            sideNotes: [note],
            contextTranscript: "",
            currentDate: "2026-10-29 10:00",
            platform: "macOS",
            layout: .orchestrated
        )
        let prompt = AIPromptPresets.render(factors)

        #expect(!factors.contains(.sideNotes([note])))
        #expect(
            factors.contains(
                .threadConsults(searchThreads: KeepTalkingOrchestrationActuator.searchThreadsToolFunctionName)))
        #expect(!prompt.contains("2026-10-29 10:00"))
        #expect(!prompt.contains("ship it"))
        #expect(!prompt.contains("already includes its newly attached files"))
        #expect(prompt.contains("in the turn context at the end of the conversation"))
    }

    @Test("OpenAIConnector and AnthropicConnector honor explicit .custom(baseURL:) over env vars")
    func connectorsPreferExplicitCustomBaseURL() async throws {
        let prevOpenAIBase = ProcessInfo.processInfo.environment["OPENAI_BASE_URL"]
        let prevAnthropicBase = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"]
        setenv("OPENAI_BASE_URL", "https://env-override.example.com", 1)
        setenv("ANTHROPIC_BASE_URL", "https://env-override.example.com", 1)
        defer {
            if let prevOpenAIBase {
                setenv("OPENAI_BASE_URL", prevOpenAIBase, 1)
            } else {
                unsetenv("OPENAI_BASE_URL")
            }
            if let prevAnthropicBase {
                setenv("ANTHROPIC_BASE_URL", prevAnthropicBase, 1)
            } else {
                unsetenv("ANTHROPIC_BASE_URL")
            }
        }

        let openAI = try OpenAIConnector(
            apiKey: "test-key",
            endpoint: nil,
            backend: .custom(baseURL: "https://custom-openai.example.com/v1")
        )
        let openAIModelsURL = await openAI.modelsURL
        #expect(openAIModelsURL.absoluteString == "https://custom-openai.example.com/v1/models")

        let anthropic = try AnthropicConnector(
            apiKey: "test-key",
            endpoint: nil,
            backend: .custom(baseURL: "https://custom-anthropic.example.com")
        )
        let anthropicModelsURL = await anthropic.modelsURL
        #expect(anthropicModelsURL.absoluteString == "https://custom-anthropic.example.com/v1/models")
    }

    @Test("ChatCompletionsWebToolSupport.isAllowedHost blocks lookalike domains")
    func webToolHostValidation() throws {
        #expect(
            ChatCompletionsWebToolSupport.isAllowedHost(
                try #require(URL(string: "https://openrouter.ai/api")),
                domain: "openrouter.ai"
            )
        )
        #expect(
            ChatCompletionsWebToolSupport.isAllowedHost(
                try #require(URL(string: "https://api.openrouter.ai/api/v1")),
                domain: "openrouter.ai"
            )
        )
        #expect(
            !ChatCompletionsWebToolSupport.isAllowedHost(
                try #require(URL(string: "https://openrouter.ai.attacker.com/api")),
                domain: "openrouter.ai"
            )
        )
        #expect(
            !ChatCompletionsWebToolSupport.isAllowedHost(
                try #require(URL(string: "https://evil-openrouter.ai/api")),
                domain: "openrouter.ai"
            )
        )
    }
}
