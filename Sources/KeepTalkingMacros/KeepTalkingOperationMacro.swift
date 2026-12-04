import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct KeepTalkingOperationMacro: PeerMacro {
    enum Tier {
        case client, database

        var argument: String {
            switch self {
                case .client: "kt"
                case .database: "database"
            }
        }
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let function = declaration.as(FunctionDeclSyntax.self) else {
            throw Failure("@KeepTalkingOperation applies to functions", at: declaration)
        }
        var parameters = Array(function.signature.parameterClause.parameters)
        guard let scope = parameters.first, scope.firstName.tokenKind == .wildcard else {
            throw Failure(
                "the first parameter must be the unlabelled scope: `_ kt: KeepTalkingClientContext` or `_ database: any Database`",
                at: function.signature)
        }
        let tier: Tier
        switch scope.type.trimmedDescription {
            case "KeepTalkingClientContext": tier = .client
            case "any Database": tier = .database
            default: throw Failure("the scope must be `KeepTalkingClientContext` or `any Database`", at: scope.type)
        }
        parameters.removeFirst()

        let effects = function.signature.effectSpecifiers
        let isAsync = effects?.asyncSpecifier != nil
        let isThrowing = effects?.throwsClause != nil

        let output = function.signature.returnClause?.type.trimmedDescription ?? "Void"
        let discardable = function.attributes.contains {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "discardableResult"
        }
        let wrapper: String? =
            switch (discardable, tier, isAsync, isThrowing) {
                case (true, .client, true, true): "KeepTalkingDiscardableClientActuator"
                case (true, .client, false, false): "KeepTalkingDiscardableClientSyncActuator"
                case (true, .database, true, true): "KeepTalkingDiscardableDatabaseActuator"
                default: nil
            }
        let actuator =
            if let wrapper { "\(wrapper)<\(output)>" } else {
                switch (tier, isAsync, isThrowing) {
                    case (.client, true, true): "KeepTalkingClientActuator<\(output)>"
                    case (.client, true, false): "nonisolated(nonsending) (KeepTalkingClientContext) async -> \(output)"
                    case (.client, false, true): "KeepTalkingClientSyncActuator<\(output)>"
                    case (.client, false, false): "(KeepTalkingClientContext) -> \(output)"
                    case (.database, true, true): "KeepTalkingDatabaseActuator<\(output)>"
                    case (.database, true, false): "nonisolated(nonsending) (any Database) async -> \(output)"
                    case (.database, false, true): "(any Database) throws -> \(output)"
                    case (.database, false, false): "(any Database) -> \(output)"
                }
            }

        let peerParameters = parameters.map { parameter in
            var parameter = parameter
            parameter.type = escaping(parameter.type)
            parameter.trailingComma = nil
            return parameter.trimmedDescription
        }
        let arguments =
            [tier.argument]
            + parameters.map { parameter in
                let name = (parameter.secondName ?? parameter.firstName).text
                return parameter.firstName.tokenKind == .wildcard ? name : "\(parameter.firstName.text): \(name)"
            }
        let call =
            "\(isThrowing ? "try " : "")\(isAsync ? "await " : "")\(function.name.text)(\(arguments.joined(separator: ", ")))"
        let scoped = call

        guard function.modifiers.contains(where: { $0.name.text == "private" }) else {
            throw Failure(
                "write the operation `private`; the generated closure form is the only way to call it",
                at: function.name)
        }
        let access =
            node.arguments?.as(LabeledExprListSyntax.self)?.first?.expression.trimmedDescription == ".public"
            ? "public " : ""
        let modifiers = function.modifiers
            .filter { !["public", "internal", "private", "fileprivate", "package"].contains($0.name.text) }
            .map(\.trimmedDescription)
        let generics = function.genericParameterClause?.trimmedDescription ?? ""
        let constraints = function.genericWhereClause.map { " \($0.trimmedDescription)" } ?? ""

        return [
            """
            @inline(__always) \(raw: access)\(raw: modifiers.joined(separator: " ")) func \(function.name.trimmed)\(raw: generics)(\(raw: peerParameters.joined(separator: ", "))) -> \(raw: actuator)\(raw: constraints) {
                \(raw: wrapper.map { "\($0)(body: " } ?? ""){ \(raw: tier.argument) in \(raw: scoped) }\(raw: wrapper == nil ? "" : ")")
            }
            """
        ]
    }

    private static func escaping(_ type: TypeSyntax) -> TypeSyntax {
        if type.is(FunctionTypeSyntax.self) {
            return "@escaping \(type.trimmed)"
        }
        if let attributed = type.as(AttributedTypeSyntax.self), attributed.baseType.is(FunctionTypeSyntax.self),
            !attributed.attributes.contains(where: {
                $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "escaping"
            })
        {
            return "@escaping \(type.trimmed)"
        }
        return type
    }
}

struct Failure: Error, DiagnosticMessage {
    let message: String
    let node: Syntax
    var diagnosticID: MessageID { MessageID(domain: "KeepTalkingMacros", id: "operation") }
    var severity: DiagnosticSeverity { .error }

    init(_ message: String, at node: some SyntaxProtocol) {
        self.message = message
        self.node = Syntax(node)
    }
}

@main
struct KeepTalkingMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [KeepTalkingOperationMacro.self]
}
