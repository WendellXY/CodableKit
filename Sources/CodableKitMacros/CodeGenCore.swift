//
//  CodeGenCore.swift
//  CodableKit
//
//  Created by WendellXY on 2024/5/22
//  Copyright © 2024 WendellXY. All rights reserved.
//

import Foundation
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

/// Currently supported structure type of the declaration
internal enum StructureType: Sendable {
  case structType
  case classType(hasSuperclass: Bool)
  case enumType
}

@preconcurrency  // Disable warning when turning on StrictConcurrency Swift feature
internal final class CodeGenCore: @unchecked Sendable {
  internal typealias Property = CodableMacro.Property
  internal typealias MacroContextKey = String

  /// Declarations that have been prepared for code generation
  private var preparedDeclarations: Set<MacroContextKey> = []
  private var properties: [MacroContextKey: [CodableMacro.Property]] = [:]
  private var accessModifiers: [MacroContextKey: DeclModifierSyntax] = [:]
  private var structureTypes: [MacroContextKey: StructureType] = [:]
  private var codableTypes: [MacroContextKey: CodableType] = [:]
  private var codableOptions: [MacroContextKey: CodableOptions] = [:]
  private var derivedFromDefaults: [MacroContextKey: String?] = [:]
  private var hooksPresence: [MacroContextKey: HooksPresence] = [:]

  func key(for declaration: some SyntaxProtocol, in context: some MacroExpansionContext) -> MacroContextKey {
    let location = context.location(of: declaration)
    let syntaxIdentifier = declaration.id.hashValue

    if let location {
      return "\(location.file):\(location.line):\(location.column):\(syntaxIdentifier)"
    } else {
      return "\(syntaxIdentifier)"
    }
  }
}

// MARK: - Type/Conformance Helpers

extension CodeGenCore {
  fileprivate static func lastIdentifierName(of type: some TypeSyntaxProtocol) -> String? {
    if let id = type.as(IdentifierTypeSyntax.self) {
      return id.name.trimmed.text
    }
    if let member = type.as(MemberTypeSyntax.self) {
      return member.name.trimmed.text
    }
    if let attributed = type.as(AttributedTypeSyntax.self) {
      return lastIdentifierName(of: attributed.baseType)
    }
    return nil
  }

  fileprivate static func directInheritedTypeNames(in declaration: some DeclGroupSyntax) -> Set<String> {
    Set(
      declaration.inheritanceClause?.inheritedTypes.compactMap { inherited in
        lastIdentifierName(of: inherited.type)
      } ?? []
    )
  }

  fileprivate static func functionWithInsertedCodableHook(
    _ functionDecl: FunctionDeclSyntax,
    stage: String
  ) -> FunctionDeclSyntax {
    func indentationTrivia(of trivia: Trivia) -> Trivia {
      var pieces: [TriviaPiece] = []
      for piece in trivia.reversed() {
        switch piece {
        case .spaces, .tabs:
          pieces.insert(piece, at: 0)
        default:
          return Trivia(pieces: pieces)
        }
      }
      return Trivia(pieces: pieces)
    }

    let indentation = indentationTrivia(of: functionDecl.leadingTrivia)
    let hookAttribute = AttributeSyntax("@CodableHook(.\(raw: stage))")
      .with(\.leadingTrivia, functionDecl.leadingTrivia)
      .with(\.trailingTrivia, .newline)
    var newAttributes = AttributeListSyntax {
      hookAttribute
    }
    let functionDecl = functionDecl.with(\.leadingTrivia, indentation)
    if !functionDecl.attributes.isEmpty {
      newAttributes.trailingTrivia = newAttributes.trailingTrivia + functionDecl.attributes.trailingTrivia
      newAttributes.insert(contentsOf: functionDecl.attributes.with(\.trailingTrivia, []), at: newAttributes.startIndex)
    }
    return functionDecl.with(\.attributes, newAttributes)
  }

  fileprivate static func codableHookFixIt(
    for functionDecl: FunctionDeclSyntax,
    stage: String
  ) -> FixIt {
    makeFixIt(
      message: "Insert @CodableHook(.\(stage))",
      changes: [
        .replace(
          oldNode: Syntax(functionDecl),
          newNode: Syntax(functionWithInsertedCodableHook(functionDecl, stage: stage))
        )
      ]
    )
  }

  fileprivate static func attributeAddingSkipSuperCoding(to node: AttributeSyntax) -> AttributeSyntax? {
    let attributeName = node.attributeName.trimmedDescription

    guard let arguments = node.arguments?.as(LabeledExprListSyntax.self) else {
      return AttributeSyntax("@\(raw: attributeName)(options: .skipSuperCoding)")
    }

    guard arguments.count == 1,
      let optionsExpr = arguments.first,
      optionsExpr.label?.text == "options"
    else {
      return nil
    }

    if optionsExpr.parseCodableOptions().contains(.skipSuperCoding) {
      return nil
    }

    let updatedOptions: String
    if let member = optionsExpr.expression.as(MemberAccessExprSyntax.self) {
      if member.declName.baseName.text == "default" {
        updatedOptions = ".skipSuperCoding"
      } else {
        updatedOptions = "[\(optionsExpr.expression.trimmedDescription), .skipSuperCoding]"
      }
    } else if let array = optionsExpr.expression.as(ArrayExprSyntax.self) {
      let existing = array.elements.map { $0.expression.trimmedDescription }
      updatedOptions = "[\((existing + [".skipSuperCoding"]).joined(separator: ", "))]"
    } else {
      return nil
    }

    return AttributeSyntax("@\(raw: attributeName)(options: \(raw: updatedOptions))")
  }

  fileprivate static func skipSuperCodingFixIt(for node: AttributeSyntax) -> FixIt? {
    guard let updatedAttribute = attributeAddingSkipSuperCoding(to: node) else {
      return nil
    }

    return makeFixIt(
      message: "Add .skipSuperCoding to macro options",
      changes: [.replace(oldNode: Syntax(node), newNode: Syntax(updatedAttribute))]
    )
  }

  fileprivate static func privateAccessModifier(
    in modifiers: DeclModifierListSyntax
  ) -> DeclModifierSyntax? {
    modifiers.first {
      $0.name.text == TokenSyntax.keyword(.private).text && $0.detail == nil
    }
  }

  fileprivate static func replacePrivateWithFileprivateFixIt(
    for privateModifier: DeclModifierSyntax
  ) -> FixIt {
    makeFixIt(
      message: "Replace 'private' with 'fileprivate'",
      changes: [
        .replace(
          oldNode: Syntax(privateModifier),
          newNode: Syntax(privateModifier.witnessSafe)
        )
      ]
    )
  }

  /// Extension macros always expand at file scope (`extension Outer.Inner`).
  /// A nested `private` type (or a type nested inside another nested `private` type)
  /// cannot be referenced at file scope, which would otherwise surface as an opaque
  /// compiler error inside the macro expansion. Diagnose it up front with a Fix-It.
  fileprivate func validateNestedPrivateVisibility(
    of node: AttributeSyntax,
    for declaration: some DeclGroupSyntax,
    in context: some MacroExpansionContext,
    emitAdvisories: Bool
  ) throws {
    let enclosingDeclGroups = context.lexicalContext.compactMap {
      $0.asProtocol(DeclGroupSyntax.self)
    }
    guard !enclosingDeclGroups.isEmpty else { return }

    let macroName = node.attributeName.trimmedDescription

    if let privateModifier = Self.privateAccessModifier(in: declaration.modifiers) {
      if emitAdvisories {
        context.diagnose(
          makeDiagnostic(
            node: privateModifier,
            message:
              "@\(macroName) cannot be applied to a nested 'private' type because the generated extension at file scope cannot access it; use 'fileprivate' or higher visibility",
            severity: .error,
            fixIts: [Self.replacePrivateWithFileprivateFixIt(for: privateModifier)]
          )
        )
      }
      throw DiagnosticAlreadyEmitted()
    }

    // Check enclosing nested types (excluding the outermost decl group, since a top-level
    // `private` type is effectively `fileprivate`, and excluding `extension` declarations,
    // where `private extension` defaults members to `fileprivate`).
    for enclosing in enclosingDeclGroups.dropLast() {
      guard !enclosing.is(ExtensionDeclSyntax.self) else { continue }
      guard Self.privateAccessModifier(in: enclosing.modifiers) != nil else { continue }

      if emitAdvisories {
        let enclosingName = (enclosing as? any NamedDeclSyntax)?.name.trimmedDescription ?? "enclosing type"
        context.diagnose(
          makeDiagnostic(
            node: node,
            message:
              "@\(macroName) cannot be applied to a type nested inside 'private' type '\(enclosingName)' because the generated extension at file scope cannot access it; use 'fileprivate' or higher visibility on '\(enclosingName)'",
            severity: .error
          )
        )
      }
      throw DiagnosticAlreadyEmitted()
    }
  }
}

// MARK: - Hooks Presence Model
internal enum HookArgKind: Sendable { case none, decoder, encoder }

internal struct Hook: Sendable {
  let name: String
  let kind: HookArgKind
  let isStatic: Bool
  let isThrowing: Bool
}

internal struct HooksPresence: Sendable {
  let willDecode: [Hook]
  let didDecode: [Hook]
  let willEncode: [Hook]
  let didEncode: [Hook]
  var hasAny: Bool { !willDecode.isEmpty || !didDecode.isEmpty || !willEncode.isEmpty || !didEncode.isEmpty }
}

extension CodeGenCore {
  func properties(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> [Property] {
    properties[key(for: declaration, in: context)] ?? []
  }

  func accessModifier(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> DeclModifierSyntax {
    if let accessModifier = accessModifiers[key(for: declaration, in: context)] {
      return accessModifier
    }

    throw SimpleDiagnosticMessage(
      message: "Access modifier for declaration not found",
      severity: .error
    )
  }

  func accessStructureType(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> StructureType {
    if let structureType = structureTypes[key(for: declaration, in: context)] {
      return structureType
    }

    throw SimpleDiagnosticMessage(
      message: "Structure type for declaration not found",
      severity: .error
    )
  }

  func accessCodableType(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> CodableType {
    if let codableType = codableTypes[key(for: declaration, in: context)] {
      return codableType
    }

    throw SimpleDiagnosticMessage(
      message: "Codable type for declaration not found",
      severity: .error
    )
  }

  func accessCodableOptions(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> CodableOptions {
    if let codableOptions = codableOptions[key(for: declaration, in: context)] {
      return codableOptions
    }

    throw SimpleDiagnosticMessage(
      message: "Codable options for declaration not found",
      severity: .error
    )
  }

  func accessDerivedFromDefault(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) -> String? {
    derivedFromDefaults[key(for: declaration, in: context)] ?? nil
  }

  func accessHooksPresence(
    for declaration: some SyntaxProtocol,
    in context: some MacroExpansionContext
  ) throws -> HooksPresence {
    if let hooks = hooksPresence[key(for: declaration, in: context)] {
      return hooks
    }

    throw SimpleDiagnosticMessage(
      message: "Hooks presence for declaration not found",
      severity: .error
    )
  }
}

// MARK: - Code Generation Preparation
extension CodeGenCore {
  fileprivate static func shouldWarnAboutSuperCoding(for declaration: some DeclGroupSyntax) -> Bool {
    let inherited = directInheritedTypeNames(in: declaration)
    return inherited.contains("NSObject")
  }

  fileprivate static func stringLiteralArgument(
    named label: String,
    in node: AttributeSyntax
  ) -> String? {
    guard
      let expr = node.arguments?
        .as(LabeledExprListSyntax.self)?
        .getExpr(label: label)?
        .expression,
      let stringLiteral = expr.as(StringLiteralExprSyntax.self),
      stringLiteral.segments.count == 1,
      let segment = stringLiteral.segments.first?.as(StringSegmentSyntax.self)
    else { return nil }

    let text = segment.content.text
    return text.isEmpty ? nil : text
  }

  fileprivate static func hasArgument(
    named label: String,
    in node: AttributeSyntax
  ) -> Bool {
    node.arguments?
      .as(LabeledExprListSyntax.self)?
      .getExpr(label: label) != nil
  }

  fileprivate static func hasInstanceMethod(
    named name: String,
    parameterCount: Int,
    in declaration: some DeclGroupSyntax
  ) -> Bool {
    declaration.memberBlock.members.contains { member in
      guard let functionDecl = member.decl.as(FunctionDeclSyntax.self) else { return false }
      guard functionDecl.name.text == name else { return false }
      guard functionDecl.signature.parameterClause.parameters.count == parameterCount else { return false }
      return !functionDecl.modifiers.contains { $0.name.text == "static" || $0.name.text == "class" }
    }
  }

  /// Validate that the macro is being applied to a struct declaration
  fileprivate func validateDeclaration(
    for declaration: some DeclGroupSyntax,
    in context: some MacroExpansionContext
  ) throws {
    let id = key(for: declaration, in: context)
    // Struct
    if declaration.as(StructDeclSyntax.self) != nil {
      structureTypes[id] = .structType
      return
    }

    // Class
    if let declaration = declaration.as(ClassDeclSyntax.self) {
      // Check if the class has a superclass. Actually, it is impossible to check if a class has a
      // superclass or not during macro expansion. So, we just check if the inheritance clause is empty,
      // this is a trade-off, otherwise, we cannot implement @Codable as expected.
      let hasSuperclass = declaration.inheritanceClause?.inheritedTypes.isEmpty == false
      structureTypes[id] = .classType(hasSuperclass: hasSuperclass)
      return
    }

    // Enum
    if declaration.as(EnumDeclSyntax.self) != nil {
      structureTypes[id] = .enumType
      return
    }

    throw SimpleDiagnosticMessage(
      message: "Macro `CodableMacro` can only be applied to the struct, class or enum declaration.",
      severity: .error
    )
  }

  /// Prepare the code generation by extracting properties and access modifier.
  func prepareCodeGeneration(
    of node: AttributeSyntax,
    for declaration: some DeclGroupSyntax,
    in context: some MacroExpansionContext,
    conformingTo protocols: [TypeSyntax] = [],
    emitAdvisories: Bool = true
  ) throws {
    let id = key(for: declaration, in: context)

    func error(_ message: String) -> SimpleDiagnosticMessage {
      SimpleDiagnosticMessage(message: message, severity: .error)
    }

    guard preparedDeclarations.contains(id) == false else {
      // Since we have two macro implementations, so this method could be called twice. If in the first call, the
      // properties are not found, it means there are some errors in the first call. So, the error should be thrown
      // in the first call already. We just return here.
      return
    }

    // The codable type of the macro, for example, for @Codable, the codable type is .codable
    let macroCodableType = CodableType.from([node.attributeName])
    let codableType = CodableType.from(protocols)
    let options: CodableOptions =
      node.arguments?
      .as(LabeledExprListSyntax.self)?
      .first(where: { $0.label?.text == "options" })?
      .parseCodableOptions() ?? .default
    let derivedFromDefault = Self.stringLiteralArgument(named: "derivedFrom", in: node)

    codableTypes[id] = options.contains(.skipProtocolConformance) ? codableType.union(macroCodableType) : codableType
    codableOptions[id] = options
    derivedFromDefaults[id] = derivedFromDefault

    if Self.hasArgument(named: "derivedFrom", in: node),
      derivedFromDefault == nil
    {
      if emitAdvisories {
        context.diagnose(
          makeDiagnostic(
            node: node,
            message: "\(node.attributeName.trimmedDescription) requires 'derivedFrom:' to be a non-empty string literal",
            severity: .error
          )
        )
      }
      throw DiagnosticAlreadyEmitted()
    }

    try validateDeclaration(for: declaration, in: context)
    try validateNestedPrivateVisibility(of: node, for: declaration, in: context, emitAdvisories: emitAdvisories)

    if emitAdvisories,
      case .classType(let hasSuperclass) = structureTypes[id],
      hasSuperclass,
      Self.shouldWarnAboutSuperCoding(for: declaration),
      !options.contains(.skipSuperCoding)
    {
      let message = "If the inherited type is not Codable, add '.skipSuperCoding' to avoid generating super encode/decode calls"
      let fixIts = Self.skipSuperCodingFixIt(for: node).map { [$0] } ?? []
      context.diagnose(makeDiagnostic(node: node, message: message, fixIts: fixIts))
    }

    defer {
      preparedDeclarations.insert(id)
    }

    // By default, warn when the developer manually declares the same conformance that the macro provides.
    // This is advisory only; the extension macro may still omit attaching redundant conformances.
    if emitAdvisories, !options.contains(.skipProtocolConformance) {
      let inherited = Self.directInheritedTypeNames(in: declaration)

      func warn(_ message: String) {
        context.diagnose(
          Diagnostic(
            node: node,
            message: SimpleDiagnosticMessage(message: message, severity: .warning)
          )
        )
      }

      if codableType.contains(.codable) {
        if inherited.contains("Codable") {
          warn("Conformance 'Codable' is redundant when using @Codable")
        }
        if inherited.contains("Encodable") {
          warn("Conformance 'Encodable' is redundant when using @Codable")
        }
        if inherited.contains("Decodable") {
          warn("Conformance 'Decodable' is redundant when using @Codable")
        }
      } else if codableType.contains(.decodable) {
        if inherited.contains("Decodable") {
          warn("Conformance 'Decodable' is redundant when using @Decodable")
        }
      } else if codableType.contains(.encodable) {
        if inherited.contains("Encodable") {
          warn("Conformance 'Encodable' is redundant when using @Encodable")
        }
      }
    }

    // Check if properties and access modifier are already prepared

    if accessModifiers[id] == nil {
      accessModifiers[id] =
        if let accessModifier = declaration.modifiers.first(where: \.name.isAccessModifierKeyword) {
          accessModifier
        } else {
          DeclModifierSyntax(name: .keyword(.internal))
        }
    }

    if properties[id]?.isEmpty ?? true {
      let extractedProperties = try Property.extract(from: declaration)

      if extractedProperties.isEmpty {
        throw error("No properties found")
      }

      // Check if there are key conflicts. Derived properties have no coding key of their own,
      // so they cannot conflict with coded keys.
      let notIgnoredProperties = extractedProperties.filter({ !$0.ignored && !$0.isDerived })
      var propertiesKeySet = Set(notIgnoredProperties.map(\.normalizedName))
      if propertiesKeySet.count != notIgnoredProperties.count {
        for property in notIgnoredProperties {
          if propertiesKeySet.contains(property.normalizedName) {
            propertiesKeySet.remove(property.normalizedName)
          } else {
            throw error("Key conflict found: \(property.normalizedName)")
          }
        }
      }

      for property in extractedProperties {
        let attachedKeyMacros = property.attachedKeyMacros
        // Validate the Key macro types, the CodableKey macro cannot be used with the DecodableKey and EncodableKey macro.
        if attachedKeyMacros.contains("CodableKey")
          && (attachedKeyMacros.contains("DecodableKey") || attachedKeyMacros.contains("EncodableKey"))
        {
          throw error("CodableKey macro cannot be used with the DecodableKey and EncodableKey macro")
        }

        // Make sure the same Key macro are not attached to the same property multiple times
        if attachedKeyMacros.count != Set(attachedKeyMacros).count {
          throw error("The same Key macro are not supported for multiple pattern bindings")
        }

        let attachedMacroType = attachedKeyMacros.reduce(into: CodableType.none) { $0.insert(CodableType.from($1)) }
        // Ensure that the Key macro matches the Container macro.
        // For instance, if the property is @DecodableKey, the container must be @Decodable or @Codable.
        // Mathematically, the attachedMacroType should share elements with the codableType.
        if attachedMacroType.intersection(codableType).isEmpty && attachedMacroType != .none && codableType != .none {
          throw error("The attached Key macro \(attachedMacroType) does not match the Container macro \(codableType)")
        }
      }

      // Validate @DerivedKey usage. Derived properties are decode-only: they have no coding key,
      // are never encoded, and are computed at the end of `init(from:)` from a decoded sibling.
      // Failures are attached to the offending @DerivedKey attribute and only emitted on the
      // advisory (member macro) path, so each diagnostic surfaces exactly once; generation is
      // then aborted via `DiagnosticAlreadyEmitted`.
      for property in extractedProperties where property.isDerived {
        guard let derivedAttribute = property.derivedKeyAttribute else { continue }

        func derivedError(_ message: String) -> any Error {
          if emitAdvisories {
            context.diagnose(makeDiagnostic(node: derivedAttribute, message: message, severity: .error))
          }
          return DiagnosticAlreadyEmitted()
        }

        if !property.attachedKeyMacros.isEmpty {
          throw derivedError(
            "@DerivedKey cannot be combined with @CodableKey, @DecodableKey, or @EncodableKey on the same property")
        }

        if !macroCodableType.contains(.decodable) {
          throw derivedError(
            "@DerivedKey is decode-only and cannot be used in an @Encodable-only type; use @Codable or @Decodable")
        }

        if property.isConstant {
          throw derivedError("@DerivedKey cannot be applied to a 'let' property; use 'var' so generated rederiveValues() can update it")
        }

        if property.hasExplicitDerivedFromArgument, property.derivedFromPropertyName == nil {
          throw derivedError(
            "@DerivedKey requires a 'from:' argument that is a non-empty string literal naming a sibling stored property"
          )
        }

        let derivedFromName = property.derivedFromPropertyName ?? derivedFromDefault
        guard let derivedFromName else {
          throw derivedError(
            "@DerivedKey requires a 'from:' argument or a non-empty top-level 'derivedFrom:' default naming a sibling stored property"
          )
        }

        guard let sourceProperty = extractedProperties.first(where: { $0.name.trimmedDescription == derivedFromName })
        else {
          throw derivedError(
            "@DerivedKey source property '\(derivedFromName)' does not exist as a stored property of this type; inherited properties are not supported as 'from:' sources"
          )
        }

        if sourceProperty.isDerived {
          throw derivedError(
            "@DerivedKey source property '\(derivedFromName)' is itself derived; derived properties may only depend on coded properties"
          )
        }

        if sourceProperty.generateProperty(for: .decodable).ignored {
          throw derivedError(
            "@DerivedKey source property '\(derivedFromName)' is excluded from decoding (.ignored); derived properties may only depend on decoded properties"
          )
        }

        if property.derivedTransformerExpr == nil {
          throw derivedError("@DerivedKey requires a 'transformer:' argument")
        }
      }

      if macroCodableType.contains(.decodable),
        extractedProperties.contains(where: \.isDerived),
        Self.hasInstanceMethod(named: "rederiveValues", parameterCount: 0, in: declaration)
      {
        if emitAdvisories {
          context.diagnose(
            makeDiagnostic(
              node: declaration,
              message: "Types with @DerivedKey properties cannot declare rederiveValues(); it is generated by the macro",
              severity: .error
            )
          )
        }
        throw DiagnosticAlreadyEmitted()
      }

      properties[id] = extractedProperties
    }
    // Detect lifecycle hook methods on the declaration (only once per declaration)
    if hooksPresence[id] == nil {
      hooksPresence[id] = Self.detectHooks(in: declaration)
    }

    // v2 explicit hooks: warn when conventional hook method names exist without @CodableHook.
    if emitAdvisories {
      let relevantNames: Set<String> =
        if codableType.contains(.codable) {
          ["willDecode", "didDecode", "willEncode", "didEncode"]
        } else if codableType.contains(.decodable) {
          ["willDecode", "didDecode"]
        } else if codableType.contains(.encodable) {
          ["willEncode", "didEncode"]
        } else {
          []
        }

      func hasCodableHookAttribute(_ funcDecl: FunctionDeclSyntax) -> Bool {
        for attr in funcDecl.attributes {
          if let a = AttributeSyntax(attr),
            a.attributeName.as(IdentifierTypeSyntax.self)?.name.text == "CodableHook"
          {
            return true
          }
        }
        return false
      }

      func stageToken(for conventionalName: String) -> String? {
        switch conventionalName {
        case "willDecode": "willDecode"
        case "didDecode": "didDecode"
        case "willEncode": "willEncode"
        case "didEncode": "didEncode"
        default: nil
        }
      }

      func looksLikeOldHookSignature(_ funcDecl: FunctionDeclSyntax, for name: String) -> Bool {
        let params = funcDecl.signature.parameterClause.parameters
        if params.count == 0 { return true }
        guard params.count == 1, let first = params.first else { return false }
        switch name {
        case "willDecode", "didDecode":
          return first.type.description.contains("Decoder")
        case "willEncode", "didEncode":
          return first.type.description.contains("Encoder")
        default:
          return false
        }
      }

      for member in declaration.memberBlock.members {
        guard let funcDecl = member.decl.as(FunctionDeclSyntax.self) else { continue }
        let name = funcDecl.name.text
        guard relevantNames.contains(name) else { continue }
        guard !hasCodableHookAttribute(funcDecl) else { continue }
        guard looksLikeOldHookSignature(funcDecl, for: name) else { continue }
        guard let stage = stageToken(for: name) else { continue }

        context.diagnose(
          makeDiagnostic(
            node: funcDecl,
            message: "Hook method '\(name)' will not be invoked unless annotated with @CodableHook(.\(stage))",
            severity: .error,
            fixIts: [Self.codableHookFixIt(for: funcDecl, stage: stage)]
          )
        )
      }
    }
  }

  func prepareCodeGeneration(
    for declaration: some DeclSyntaxProtocol,
    in context: some MacroExpansionContext,
    with node: AttributeSyntax
  ) throws -> [Property] {
    let id = key(for: declaration, in: context)

    // Check if the declaration is a variable declaration
    guard var declaration = VariableDeclSyntax(declaration) else {
      if let caseDecl = EnumCaseDeclSyntax(declaration) {
        do {
          try Property.extract(from: caseDecl).forEach { proxy in
            try proxy.checkOptionsAvailability(for: .enumType)
          }
          return []
        } catch {
          throw SimpleDiagnosticMessage(
            message: error.localizedDescription,
            severity: .error
          )
        }
      } else {
        throw SimpleDiagnosticMessage(
          message: "Only variable declarations are supported",
          severity: .error
        )
      }
    }

    // Check if the variable is a compute property
    guard declaration.bindings.first?.accessorBlock == nil else {
      throw SimpleDiagnosticMessage(
        message: "Only variable declarations with no accessor block are supported",
        severity: .error
      )
    }

    // Check if the variable is not static or class property
    guard !declaration.modifiers.contains(where: \.name.isTypePropertyKeyword) else {
      throw SimpleDiagnosticMessage(
        message: "Only non-static variable declarations are supported",
        severity: .error
      )
    }

    declaration.attributes.append(.init(node))

    if properties[id]?.isEmpty ?? true {
      let extractedProperties = try Property.extract(from: declaration)

      for property in extractedProperties {
        if property.options.contains(.useDefaultOnFailure), !property.isOptional, property.defaultValue == nil {
          let message = "Option '.useDefaultOnFailure' has no effect for non-optional property without a default value"
          context.diagnose(makeDiagnostic(node: node, message: message))
        }

        // Warn when `.explicitNil` is used on a non-optional property
        if property.options.contains(.explicitNil), !property.isOptional {
          let message = "Option '.explicitNil' has no effect on non-optional property"
          context.diagnose(makeDiagnostic(node: node, message: message))
        }

        // Warn on `.lossy` used on unsupported type
        if property.options.contains(.lossy)
          && !(property.isArrayType || property.isSetType || property.isDictionaryType)
        {
          let message = "Option '.lossy' supports only Array<T>, Set<T>, or Dictionary<K, V> properties"
          context.diagnose(makeDiagnostic(node: node, message: message))
        }

        if let message = property.customCodableKeyPathValidationMessage {
          context.diagnose(makeDiagnostic(node: node, message: message))
        }
      }

      guard !extractedProperties.isEmpty else {
        // for single variable declaration, if no property is found, which means the error should be thrown in the
        // extractProperty method. If the error is not thrown, it means the property is ignored.
        return []
      }

      // Since the properties extracted from the declaration share the same CodableKey, we can check the first property
      // to see if it has a custom CodableKey. And if there are some CodableKey options which support multiple pattern
      // bindings in the future, the following condition guard should not forbid them.
      if extractedProperties.count > 1 && extractedProperties.first?.customCodableKey != nil {
        context.diagnose(
          Diagnostic(
            node: node,
            message: SimpleDiagnosticMessage(
              message: "Custom Codable keys and per-property options are not supported for multiple pattern bindings; split the declaration into separate properties",
              severity: .error
            )
          )
        )
      }

      properties[id] = extractedProperties
    }

    return properties[id] ?? []
  }
}

// MARK: Code Generation Helpers
extension CodeGenCore {
  /// Generate a member access expression with a list of members like `A.B.C`.
  fileprivate static func genChainingMembers(
    _ names: some Collection<String>,
    attachedTo expr: ExprSyntax? = nil
  ) -> ExprSyntax {
    if let first = names.first {
      switch names.count {
      case 1: ExprSyntax(fromProtocol: MemberAccessExprSyntax(name: .identifier(first)))
      case 2:
        ExprSyntax(
          fromProtocol: MemberAccessExprSyntax(
            base: DeclReferenceExprSyntax(baseName: .identifier(first)),
            declName: DeclReferenceExprSyntax(baseName: .identifier(names.dropFirst().first!))
          )
        )
      default:
        genChainingMembers(
          names.dropFirst(),
          attachedTo: ExprSyntax(
            fromProtocol: MemberAccessExprSyntax(
              base: expr,
              declName: DeclReferenceExprSyntax(baseName: .identifier(first))
            )
          )
        )
      }
    } else {
      expr!
    }
  }

  static func genChainingMembers(_ names: String...) -> MemberAccessExprSyntax {
    genChainingMembers(names, attachedTo: nil).as(MemberAccessExprSyntax.self)!
  }
}

extension CodeGenCore {
  /// Generate a variable declaration.
  static func genVariableDecl(
    bindingSpecifier: TokenSyntax = .keyword(.let),
    name: String,
    type: String? = nil,
    initializer: (some ExprSyntaxProtocol)? = nil
  ) -> VariableDeclSyntax {
    let typeAnnotation = type.map {
      TypeAnnotationSyntax(type: TypeSyntax(IdentifierTypeSyntax(name: .identifier($0))))
    }
    let initializerClause = initializer.map { InitializerClauseSyntax(value: $0) }
    return VariableDeclSyntax(bindingSpecifier: bindingSpecifier) {
      PatternBindingSyntax(
        pattern: IdentifierPatternSyntax(identifier: .identifier(name)),
        typeAnnotation: typeAnnotation,
        initializer: initializerClause
      )
    }
  }
}

// MARK: - Hook Detection
extension CodeGenCore {
  /// Detect lifecycle hook methods defined in the declaration.
  /// v2 behavior: hooks are explicit — only annotated hooks (@CodableHook) are invoked.
  fileprivate static func detectHooks(in declaration: some DeclGroupSyntax) -> HooksPresence {
    var willDecode: [Hook] = []
    var didDecode: [Hook] = []
    var willEncode: [Hook] = []
    var didEncode: [Hook] = []

    func typeContains(_ param: FunctionParameterSyntax, token: String) -> Bool {
      param.type.description.contains(token)
    }

    // First pass: annotated hooks
    for member in declaration.memberBlock.members {
      guard let funcDecl = member.decl.as(FunctionDeclSyntax.self) else { continue }
      let isThrowing = funcDecl.signature.effectSpecifiers?.throwsClause != nil
      let params = funcDecl.signature.parameterClause.parameters
      let isStatic = funcDecl.modifiers.contains(where: { $0.name.text == "static" || $0.name.text == "class" })
      let isMutating = funcDecl.modifiers.contains(where: { $0.name.text == "mutating" })
      let attributes = funcDecl.attributes
      guard attributes.isEmpty == false else { continue }
      for attr in attributes {
        guard let attr = AttributeSyntax(attr),
          attr.attributeName.as(IdentifierTypeSyntax.self)?.name.text == "CodableHook"
        else { continue }
        guard let arg = attr.arguments?.as(LabeledExprListSyntax.self)?.first?.expression else { continue }
        let stage = arg.description
        if params.count > 1 { continue }
        switch true {
        case stage.contains("willDecode"):
          guard isStatic else { continue }
          guard params.isEmpty || (params.count == 1 && typeContains(params.first!, token: "Decoder")) else { continue }
          let kind: HookArgKind = params.isEmpty ? .none : .decoder
          willDecode.append(.init(name: funcDecl.name.text, kind: kind, isStatic: true, isThrowing: isThrowing))
        case stage.contains("didDecode"):
          guard !isStatic else { continue }
          guard params.isEmpty || (params.count == 1 && typeContains(params.first!, token: "Decoder")) else { continue }
          let kind: HookArgKind = params.isEmpty ? .none : .decoder
          didDecode.append(.init(name: funcDecl.name.text, kind: kind, isStatic: false, isThrowing: isThrowing))
        case stage.contains("willEncode"):
          guard !isStatic, !isMutating else { continue }
          guard params.isEmpty || (params.count == 1 && typeContains(params.first!, token: "Encoder")) else { continue }
          let kind: HookArgKind = params.isEmpty ? .none : .encoder
          willEncode.append(.init(name: funcDecl.name.text, kind: kind, isStatic: false, isThrowing: isThrowing))
        case stage.contains("didEncode"):
          guard !isStatic, !isMutating else { continue }
          guard params.isEmpty || (params.count == 1 && typeContains(params.first!, token: "Encoder")) else { continue }
          let kind: HookArgKind = params.isEmpty ? .none : .encoder
          didEncode.append(.init(name: funcDecl.name.text, kind: kind, isStatic: false, isThrowing: isThrowing))
        default: break
        }
      }
    }

    return HooksPresence(willDecode: willDecode, didDecode: didDecode, willEncode: willEncode, didEncode: didEncode)
  }
}
