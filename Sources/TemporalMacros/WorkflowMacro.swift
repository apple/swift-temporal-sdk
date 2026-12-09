//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Temporal SDK open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift Temporal SDK project authors
// Licensed under MIT License
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Temporal SDK project authors
//
// SPDX-License-Identifier: MIT
//
//===----------------------------------------------------------------------===//

import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// Macro implementation for the `@Workflow` attribute.
public struct WorkflowMacro: ExtensionMacro, MemberMacro, MemberAttributeMacro {
    struct UnexpectedInitWarning: DiagnosticMessage {
        var message: String {
            "Unexpected workflow initializer not accepting an 'input:' parameter as mandated by the 'WorkflowDefinition' protocol."
        }
        var diagnosticID: MessageID { MessageID(domain: "WorkflowMacro", id: "unexpected_init") }
        var severity: DiagnosticSeverity { .warning }
    }

    struct ValidatorError: DiagnosticMessage {
        var message: String
        var diagnosticID: MessageID { MessageID(domain: "WorkflowMacro", id: "validator_error") }
        var severity: DiagnosticSeverity { .error }
    }

    struct FailureErrorTypesTypeError: DiagnosticMessage {
        var message: String {
            "'failureErrorTypes' must be declared as '[any Error.Type]', otherwise it doesn't satisfy the 'WorkflowDefinition' requirement and is ignored"
        }
        var diagnosticID: MessageID { MessageID(domain: "WorkflowMacro", id: "failure_error_types_type") }
        var severity: DiagnosticSeverity { .error }
    }

    struct FailureErrorTypesTypeFixIt: FixItMessage {
        var message: String { "Declare 'failureErrorTypes' as '[any Error.Type]'" }
        var fixItID: MessageID { MessageID(domain: "WorkflowMacro", id: "failure_error_types_type") }
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // The protocol conformance to `WorkflowDefinition`
        guard let workflowName = node.stringLiteralValueForArgument(named: "name") else {
            return [try .init("extension \(type): WorkflowDefinition {}")]
        }
        let accessModifier = declaration.modifiers.accessModifierPrefix(supportedModifiers: .workflowDefinitionAccessModifiers)

        // The first argument to our @Workflow macro is the custom name
        return [
            try .init(
                """
                extension \(type): WorkflowDefinition {
                    \(accessModifier)static var name: String { \(workflowName) }
                }
                """
            )
        ]
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        // Only struct declarations are supported
        let typeName: String
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            throw MacroError(message: "@Workflow can only be applied to structs")
        }
        typeName = structDecl.name.text

        var signalNames = [String]()
        var queryNames = [String]()
        var updateNames = [String]()
        for member in declaration.memberBlock.members {
            // Check function declarations for signal/query/update handlers
            if let functionDecl = member.decl.as(FunctionDeclSyntax.self) {
                if functionDecl.attributes.contains(where: { element in
                    element.as(AttributeSyntax.self)?.attributeName.as(IdentifierTypeSyntax.self)?.description == "WorkflowSignal"
                }) {
                    signalNames.append(functionDecl.name.text)
                }

                if functionDecl.attributes.contains(where: { element in
                    element.as(AttributeSyntax.self)?.attributeName.as(IdentifierTypeSyntax.self)?.description == "WorkflowQuery"
                }) {
                    queryNames.append(functionDecl.name.text)
                }

                if let updateAttribute = functionDecl.attributes.first(where: { element in
                    element.as(AttributeSyntax.self)?.attributeName.as(IdentifierTypeSyntax.self)?.description == "WorkflowUpdate"
                })?.as(AttributeSyntax.self) {
                    updateNames.append(functionDecl.name.text)

                    // Validate the referenced validator method if specified
                    if let validatorName = updateAttribute.stringValueForArgument(named: "validator") {
                        let allFunctions = declaration.memberBlock.members.compactMap {
                            $0.decl.as(FunctionDeclSyntax.self)
                        }
                        if let validatorFunc = allFunctions.first(where: { $0.name.text == validatorName }) {
                            // Validator must not be async
                            if validatorFunc.signature.effectSpecifiers?.asyncSpecifier?.presence == .present {
                                context.diagnose(
                                    Diagnostic(
                                        node: Syntax(validatorFunc),
                                        message: ValidatorError(message: "Validator method '\(validatorName)' must not be async")
                                    )
                                )
                            }

                            // Validator must return Void
                            if let returnClause = validatorFunc.signature.returnClause,
                                returnClause.type.as(IdentifierTypeSyntax.self)?.name.text != "Void"
                            {
                                context.diagnose(
                                    Diagnostic(
                                        node: Syntax(returnClause),
                                        message: ValidatorError(message: "Validator method '\(validatorName)' must return Void")
                                    )
                                )
                            }

                            // Validator must have exactly one parameter called 'input'
                            let validatorParams = validatorFunc.signature.parameterClause.parameters
                            if validatorParams.count != 1 {
                                context.diagnose(
                                    Diagnostic(
                                        node: Syntax(validatorFunc.signature.parameterClause),
                                        message: ValidatorError(
                                            message: "Validator method '\(validatorName)' must have exactly one parameter matching the update input"
                                        )
                                    )
                                )
                            } else if let validatorParam = validatorParams.first {
                                if validatorParam.firstName.text != "input" {
                                    context.diagnose(
                                        Diagnostic(
                                            node: Syntax(validatorParam),
                                            message: ValidatorError(
                                                message: "Validator method '\(validatorName)' parameter must be called 'input'"
                                            )
                                        )
                                    )
                                }

                                // Check input type matches
                                let updateParams = functionDecl.signature.parameterClause.parameters
                                if let updateParam = updateParams.first(where: { $0.firstName.text == "input" }) {
                                    let updateType = updateParam.type.trimmedDescription
                                    let validatorType = validatorParam.type.trimmedDescription
                                    if updateType != validatorType {
                                        context.diagnose(
                                            Diagnostic(
                                                node: Syntax(validatorParam.type),
                                                message: ValidatorError(
                                                    message:
                                                        "Validator method '\(validatorName)' input type '\(validatorType)' does not match update input type '\(updateType)'"
                                                )
                                            )
                                        )
                                    }
                                }
                            }
                        } else {
                            context.diagnose(
                                Diagnostic(
                                    node: Syntax(updateAttribute),
                                    message: ValidatorError(message: "Validator method '\(validatorName)' not found in workflow")
                                )
                            )
                        }
                    }
                }
            } else if let variableDecl = member.decl.as(VariableDeclSyntax.self),
                variableDecl.attributes.contains(where: { element in
                    element.as(AttributeSyntax.self)?.attributeName.as(IdentifierTypeSyntax.self)?.description == "WorkflowQuery"
                }),
                let identifier = variableDecl.identifier
            {
                queryNames.append(identifier.text)
            }
        }

        let accessModifier = declaration.modifiers.accessModifierPrefix(supportedModifiers: .workflowDefinitionAccessModifiers)

        var messageHandlerDecls = [DeclSyntax]()
        if !signalNames.isEmpty {
            messageHandlerDecls.append(
                """
                \(accessModifier)static var signals: [any WorkflowSignalDefinition<\(raw: typeName)>] {
                    [\(raw: signalNames.lazy.map { "Self.\($0)" }.joined(separator: ", "))]
                }
                """
            )
        }
        if !queryNames.isEmpty {
            messageHandlerDecls.append(
                """
                \(accessModifier)static var queries: [any WorkflowQueryDefinition<\(raw: typeName)>] {
                    [\(raw: queryNames.lazy.map { "Self.\($0)" }.joined(separator: ", "))]
                }
                """
            )
        }
        if !updateNames.isEmpty {
            messageHandlerDecls.append(
                """
                \(accessModifier)static var updates: [any WorkflowUpdateDefinition<\(raw: typeName)>] {
                    [\(raw: updateNames.lazy.map { "Self.\($0)" }.joined(separator: ", "))]
                }
                """
            )
        }

        // Declared as a member rather than in the extension, so the error types are looked up in the
        // workflow's own scope, where types nested in an enclosing type are visible.
        var failureErrorTypesDecls = [DeclSyntax]()
        if let failureErrorTypes = node.expressionForArgument(named: "failureErrorTypes") {
            failureErrorTypesDecls.append(
                """
                \(accessModifier)static var failureErrorTypes: [any Error.Type] {
                    \(failureErrorTypes)
                }
                """
            )
        } else {
            // With the macro argument, the compiler already reports a member declaration as a redeclaration.
            Self.diagnoseFailureErrorTypesDeclarations(in: declaration, context: context)
        }

        var emptyInitDecl: InitializerDeclSyntax?

        // Check if an initializer with a single "input:" parameter (from `WorkflowDefinition` protocol) is already provided
        let hasMatchingInitializer = declaration.memberBlock.members.contains {
            guard let initDecl = $0.decl.as(InitializerDeclSyntax.self) else { return false }

            let matchingInit =
                initDecl.signature.parameterClause.parameters.contains {
                    $0.firstName.text == "input"
                } && initDecl.signature.parameterClause.parameters.count == 1

            if !matchingInit {
                context.diagnose(Diagnostic(node: Syntax(node), message: UnexpectedInitWarning()))
            }

            return matchingInit
        }

        if !hasMatchingInitializer {
            emptyInitDecl = InitializerDeclSyntax(
                modifiers: accessModifier,
                signature: .init(
                    parameterClause: .init(parameters: [
                        FunctionParameterSyntax(firstName: .identifier("input"), type: IdentifierTypeSyntax(name: .identifier("Input")))
                    ])
                ),
                bodyBuilder: {}
            )
        }

        return messageHandlerDecls + failureErrorTypesDecls + (DeclSyntax(emptyInitDecl).map { [$0] } ?? [])
    }

    /// Diagnoses static `failureErrorTypes` members whose type provably isn't `[any Error.Type]`.
    ///
    /// Such a member doesn't satisfy the `WorkflowDefinition` requirement and is silently ignored.
    private static func diagnoseFailureErrorTypesDeclarations(
        in declaration: some DeclGroupSyntax,
        context: some MacroExpansionContext
    ) {
        let errorTypeArray = TypeSyntax("[any Error.Type]")
        for member in declaration.memberBlock.members {
            guard let variableDecl = member.decl.as(VariableDeclSyntax.self),
                variableDecl.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) })
            else {
                continue
            }
            for binding in variableDecl.bindings
            where binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "failureErrorTypes" {
                if let typeAnnotation = binding.typeAnnotation {
                    guard Self.isArrayOfNonErrorMetatypes(typeAnnotation.type) else { continue }
                    context.diagnose(
                        Diagnostic(
                            node: Syntax(typeAnnotation.type),
                            message: FailureErrorTypesTypeError(),
                            fixIt: .replace(
                                message: FailureErrorTypesTypeFixIt(),
                                oldNode: typeAnnotation.type,
                                newNode: errorTypeArray.with(\.trailingTrivia, typeAnnotation.type.trailingTrivia)
                            )
                        )
                    )
                } else {
                    // Without an annotation, only an array literal of `X.self` elements provably infers
                    // a different type. Coercions with `as` or other expressions may well be correct.
                    guard let array = binding.initializer?.value.as(ArrayExprSyntax.self),
                        !array.elements.isEmpty,
                        array.elements.allSatisfy({
                            $0.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.tokenKind == .keyword(.self)
                        })
                    else {
                        continue
                    }
                    var fixedBinding = binding
                    fixedBinding.pattern = binding.pattern.trimmed
                    fixedBinding.typeAnnotation = TypeAnnotationSyntax(
                        colon: .colonToken(trailingTrivia: .space),
                        type: errorTypeArray.with(\.trailingTrivia, binding.pattern.trailingTrivia)
                    )
                    context.diagnose(
                        Diagnostic(
                            node: Syntax(binding),
                            message: FailureErrorTypesTypeError(),
                            fixIt: .replace(
                                message: FailureErrorTypesTypeFixIt(),
                                oldNode: binding,
                                newNode: fixedBinding
                            )
                        )
                    )
                }
            }
        }
    }

    /// Returns whether the type is an array of metatypes whose instance type provably isn't `any Error`,
    /// such as `[MyError.Type]`, `Array<MyError.Type>` or `[(any Error).Type]`.
    private static func isArrayOfNonErrorMetatypes(_ type: TypeSyntax) -> Bool {
        let elementType: TypeSyntax
        if let arrayType = type.as(ArrayTypeSyntax.self) {
            elementType = arrayType.element
        } else if let genericArguments = Self.arrayGenericArguments(of: type),
            genericArguments.count == 1,
            case .type(let argumentType) = genericArguments.first!.argument
        {
            elementType = argumentType
        } else {
            return false
        }

        // `any X.Type` is `any` applied to the metatype `X.Type`.
        var metatypeType = elementType
        if let someOrAnyType = elementType.as(SomeOrAnyTypeSyntax.self) {
            guard someOrAnyType.someOrAnySpecifier.tokenKind == .keyword(.any) else { return false }
            metatypeType = someOrAnyType.constraint
        }
        guard let metatype = metatypeType.as(MetatypeTypeSyntax.self),
            metatype.metatypeSpecifier.tokenKind == .keyword(.Type)
        else {
            return false
        }

        let baseType = metatype.baseType
        if let identifierType = baseType.as(IdentifierTypeSyntax.self), identifierType.genericArgumentClause == nil {
            return identifierType.name.text != "Error"
        }
        if let memberType = baseType.as(MemberTypeSyntax.self), memberType.genericArgumentClause == nil {
            return memberType.name.text != "Error"
        }
        // `(any X).Type` is the metatype of the existential itself, never `any Error.Type`.
        if let tupleType = baseType.as(TupleTypeSyntax.self), tupleType.elements.count == 1,
            tupleType.elements.first!.type.as(SomeOrAnyTypeSyntax.self)?.someOrAnySpecifier.tokenKind == .keyword(.any)
        {
            return true
        }
        return false
    }

    /// Returns the generic arguments if the type is spelled `Array<...>` or `Swift.Array<...>`.
    private static func arrayGenericArguments(of type: TypeSyntax) -> GenericArgumentListSyntax? {
        if let identifierType = type.as(IdentifierTypeSyntax.self), identifierType.name.text == "Array" {
            return identifierType.genericArgumentClause?.arguments
        }
        if let memberType = type.as(MemberTypeSyntax.self), memberType.name.text == "Array",
            memberType.baseType.as(IdentifierTypeSyntax.self)?.name.text == "Swift"
        {
            return memberType.genericArgumentClause?.arguments
        }
        return nil
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingAttributesFor member: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AttributeSyntax] {
        guard let property = member.as(VariableDeclSyntax.self), property.isValidForWorkflowState,
            property.identifier != nil
        else {
            return []
        }

        // dont apply to properties that already have the macro
        if property.hasMacroApplication(WorkflowStateMacro.stateMacroName) {
            return []
        }

        return [
            AttributeSyntax(
                attributeName: IdentifierTypeSyntax(
                    name: .identifier(WorkflowStateMacro.stateMacroName)
                )
            )
        ]
    }
}
