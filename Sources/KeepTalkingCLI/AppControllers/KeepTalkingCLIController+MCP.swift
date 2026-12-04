import Foundation
import KeepTalkingSDK

extension KeepTalkingCLIController {
    func runMCPManagementCommand(_ command: MCPManagementCommand) async throws {
        try await withKeepTalkingClient(client.context) { kt in
            switch command {
                case .list:
                    await listMCPActions()
                case .remove(let actionID):
                    try await KeepTalkingActionsActuator.removeMCPAction(actionID: actionID)(kt)
                    print("[mcp] removed action=\(actionID.uuidString.lowercased())")
                case .addHTTP(let name, let url, let description, let headers):
                    try await registerHTTPMCPAction(
                        name: name,
                        url: url,
                        description: description ?? "",
                        headers: headers
                    )
                case .addSTDIO(let name, let command, let environment):
                    try await registerStdioMCPActionInternal(
                        name: name,
                        command: command,
                        environment: environment
                    )
            }
        }
    }

    func listMCPActions() async {
        await withKeepTalkingClient(client.context) { kt in
            do {
                let actions = try await KeepTalkingActionsActuator.listAvailableActions()(kt)
                    .filter { $0.isMCP }
                if actions.isEmpty {
                    print("[mcp] none")
                    return
                }
                print("[mcp] total=\(actions.count)")
                for action in actions {
                    print("- id=\(action.actionID.uuidString.lowercased()) name=\(action.name)")
                    if !action.description.isEmpty {
                        print("  desc=\(action.description)")
                    }
                }
            } catch {
                Self.writeStderr("List MCP actions failed: \(error.localizedDescription)\n")
            }
        }
    }

    func removeMCPAction(actionIDRaw: String) async {
        let trimmedActionID = actionIDRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let actionID = UUID(uuidString: trimmedActionID) else {
            print("Invalid action UUID: \(trimmedActionID)")
            return
        }
        await withKeepTalkingClient(client.context) { kt in
            do {
                try await KeepTalkingActionsActuator.removeMCPAction(actionID: actionID)(kt)
                print("[mcp] removed action=\(actionID.uuidString.lowercased())")
            } catch {
                Self.writeStderr("MCP remove failed: \(error.localizedDescription)\n")
            }
        }
    }

    func registerHTTPMCPAction(
        name: String,
        urlRaw: String,
        description: String,
        headers: [String: String]
    ) async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = urlRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedURL.isEmpty else {
            print("Usage: /mcp add http <name> <url> [--header KEY=VALUE ...] [description]")
            return
        }
        guard let url = URL(string: trimmedURL) else {
            print("Invalid MCP URL: \(trimmedURL)")
            return
        }
        do {
            try await registerHTTPMCPAction(
                name: trimmedName,
                url: url,
                description: description,
                headers: headers
            )
        } catch {
            Self.writeStderr("MCP registration failed: \(error.localizedDescription)\n")
        }
    }

    func registerStdioMCPAction(
        name: String,
        command: [String],
        environment: [String: String]
    ) async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            print("Usage: /mcp add stdio <name> [--env KEY=VALUE ...] -- <command> [args...]")
            return
        }
        guard !command.isEmpty else {
            print("Usage: /mcp add stdio <name> [--env KEY=VALUE ...] -- <command> [args...]")
            return
        }
        do {
            try await registerStdioMCPActionInternal(
                name: trimmedName,
                command: command,
                environment: environment
            )
        } catch {
            Self.writeStderr("MCP stdio registration failed: \(error.localizedDescription)\n")
        }
    }

    private func registerHTTPMCPAction(
        name: String,
        url: URL,
        description: String,
        headers: [String: String]
    ) async throws {
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let indexDescription =
            trimmedDescription.isEmpty
            ? "MCP server: \(name)"
            : trimmedDescription

        try await withKeepTalkingClient(client.context) { kt in
            let action = try await KeepTalkingActionsActuator.registerAction(
                payload: .mcpBundle(
                    KeepTalkingMCPBundle(
                        name: name,
                        indexDescription: indexDescription,
                        service: .http(
                            url: url,
                            payload: Data(),
                            headers: headers,
                            scope: nil
                        )
                    ))
            )(kt)
            let actionID = action.id?.uuidString.lowercased() ?? "unknown"
            let headerLabel =
                headers.isEmpty
                ? "none"
                : headers.sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ",")
            print(
                "[mcp] registered action=\(actionID) type=http name=\(name) url=\(url.absoluteString) headers=\(headerLabel)"
            )
        }
    }

    func installMCPHTTPAuthHandler(on targetClient: KeepTalkingClient) {
        targetClient.setMCPHTTPAuthURLHandler {
            actionID, url, message in
            return await Self.handleMCPHTTPAuthURL(
                actionID: actionID,
                url: url,
                message: message
            )
        }
    }

    private static func handleMCPHTTPAuthURL(
        actionID: UUID,
        url: URL,
        message: String
    ) async -> KeepTalkingMCPHTTPAuthResult {
        let actionLabel = actionID.uuidString.lowercased()
        print("[mcp][http][auth] action=\(actionLabel) \(message)")
        print("[mcp][http][auth] open this URL to authenticate: \(url.absoluteString)")
        openURLInDefaultBrowser(url)

        print(
            "Paste callback URL (or press Enter to cancel): ",
            terminator: ""
        )
        guard let raw = readLine(strippingNewline: true) else {
            return .cancelled
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .cancelled
        }
        guard let callbackURL = URL(string: trimmed), callbackURL.scheme != nil else {
            Self.writeStderr("Invalid callback URL.\n")
            return .declined
        }
        return .completed(callbackURL: callbackURL)
    }

    func installACPAuthHandler(on targetClient: KeepTalkingClient) {
        targetClient.setACPAuthHandler { actionID, methods in
            return await Self.handleACPAuthRequired(actionID: actionID, methods: methods)
        }
    }

    /// Resolves an ACP agent's `auth_required` challenge at the prompt. The ACP
    /// counterpart of `handleMCPHTTPAuthURL`: the agent rejected `session/new`
    /// with -32000, and the answer picks one of the methods it advertised.
    private static func handleACPAuthRequired(
        actionID: UUID,
        methods: [KeepTalkingACPAuthMethod]
    ) async -> KeepTalkingACPAuthResult {
        let actionLabel = actionID.uuidString.lowercased()
        print("[acp][auth] action=\(actionLabel) the agent requires authentication")
        guard !methods.isEmpty else {
            Self.writeStderr("The agent advertised no authentication methods.\n")
            return .declined
        }
        for (index, method) in methods.enumerated() {
            let note = method.isDrivable ? "" : "  (terminal — run it yourself, not selectable)"
            let detail = method.detail.map { " — \($0)" } ?? ""
            print("  [\(index + 1)] \(method.name) (\(method.id))\(detail)\(note)")
        }
        print("Choose a method by number (or press Enter to cancel): ", terminator: "")
        guard let raw = readLine(strippingNewline: true) else {
            return .cancelled
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .cancelled
        }
        guard let choice = Int(trimmed), methods.indices.contains(choice - 1) else {
            Self.writeStderr("Not one of the offered methods.\n")
            return .declined
        }
        return .selected(methodID: methods[choice - 1].id)
    }

    private static func openURLInDefaultBrowser(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        do {
            try process.run()
        } catch {
            // Best-effort only. URL is still printed for manual open.
        }
    }

    private func registerStdioMCPActionInternal(
        name: String,
        command: [String],
        environment: [String: String]
    ) async throws {
        try await withKeepTalkingClient(client.context) { kt in
            let action = try await KeepTalkingActionsActuator.registerAction(
                payload: .mcpBundle(
                    KeepTalkingMCPBundle(
                        name: name,
                        indexDescription: "MCP stdio server: \(name)",
                        service: .stdio(
                            arguments: command,
                            environment: environment
                        )
                    ))
            )(kt)
            let actionID = action.id?.uuidString.lowercased() ?? "unknown"
            let commandLabel = command.joined(separator: " ")
            let envLabel: String
            if environment.isEmpty {
                envLabel = "none"
            } else {
                envLabel =
                    environment
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ",")
            }
            print("[mcp] registered action=\(actionID) type=stdio name=\(name) command=\(commandLabel) env=\(envLabel)")
        }
    }
}
