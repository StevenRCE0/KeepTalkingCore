import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct KeepTalkingOperationMacro: PeerMacro {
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
                "the first parameter must be the unlabelled context, such as `_ kt: any KeepTalkingOperationContext` or `_ database: any Database`",
                at: function.signature)
        }
        let contextType = scope.type.trimmedDescription
        let isDatabase = contextType == "any Database"
        guard isDatabase || contextType == "KeepTalkingClient" || isContextProtocol(scope.type) else {
            throw Failure(
                "the context must be `any Database`, `KeepTalkingClient`, or `any` of the `KeepTalking…Context` protocols, combined with `&` if it needs several",
                at: scope.type)
        }
        if isContextProtocol(scope.type), let name = scope.secondName?.text, let body = function.body {
            let finder = IdentityFinder(contextName: name)
            finder.walk(body)
            if let use = finder.found {
                throw Failure("use the context's getters; `\(name).identity` goes around the type check", at: use)
            }
        }
        let argument = isDatabase ? "database" : "kt"
        parameters.removeFirst()

        let effects = function.signature.effectSpecifiers
        let isAsync = effects?.asyncSpecifier != nil
        let isThrowing = effects?.throwsClause != nil

        let output = function.signature.returnClause?.type.trimmedDescription ?? "Void"
        let discardable = function.attributes.contains {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "discardableResult"
        }
        let wrapper: String? =
            switch (discardable, isAsync, isThrowing) {
                case (true, true, true): "KeepTalkingDiscardableActuator"
                case (true, false, false): "KeepTalkingDiscardableSynchronousActuator"
                default: nil
            }
        let actuator =
            if let wrapper { "\(wrapper)<\(contextType), \(output)>" } else {
                switch (isAsync, isThrowing) {
                    case (true, true): "KeepTalkingActuator<\(contextType), \(output)>"
                    case (true, false): "nonisolated(nonsending) (\(contextType)) async -> \(output)"
                    case (false, true): "KeepTalkingSynchronousActuator<\(contextType), \(output)>"
                    case (false, false): "(\(contextType)) -> \(output)"
                }
            }

        let peerParameters = parameters.map { parameter in
            var parameter = parameter
            parameter.type = escaping(parameter.type)
            parameter.trailingComma = nil
            return parameter.trimmedDescription
        }
        let arguments =
            [argument]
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
                \(raw: wrapper.map { "\($0)(body: " } ?? ""){ \(raw: argument) in \(raw: scoped) }\(raw: wrapper == nil ? "" : ")")
            }
            """
        ]
    }

    private static func isContextProtocol(_ type: TypeSyntax) -> Bool {
        guard let some = type.as(SomeOrAnyTypeSyntax.self), some.someOrAnySpecifier.tokenKind == .keyword(.any) else {
            return false
        }
        let parts =
            some.constraint.as(CompositionTypeSyntax.self)?.elements.map(\.type.trimmedDescription)
            ?? [some.constraint.trimmedDescription]
        return parts.allSatisfy { $0.hasPrefix("KeepTalking") && $0.hasSuffix("Context") }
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

private final class IdentityFinder: SyntaxVisitor {
    let contextName: String
    var found: MemberAccessExprSyntax?

    init(contextName: String) {
        self.contextName = contextName
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if node.declName.baseName.text == "identity", node.base?.trimmedDescription == contextName { found = node }
        return found == nil ? .visitChildren : .skipChildren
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
