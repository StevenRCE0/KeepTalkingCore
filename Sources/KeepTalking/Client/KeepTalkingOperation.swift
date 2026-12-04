enum KeepTalkingOperationAccess {
    case `internal`, `public`
}

@attached(peer, names: overloaded)
macro KeepTalkingOperation(_ access: KeepTalkingOperationAccess = .internal) =
    #externalMacro(module: "KeepTalkingMacros", type: "KeepTalkingOperationMacro")
