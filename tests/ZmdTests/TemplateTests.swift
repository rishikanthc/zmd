import Foundation
import Testing
@testable import Zmd

@Test func rendersVariablesAndLogic() throws {
    let engine = TemplateEngine()
    let r = try engine.render("Hello {{ name }}! {% if n > 1 %}many{% else %}few{% endif %}", variables: ["name": "Ann", "n": 3])
    #expect(r.output == "Hello Ann! many")
    #expect(r.succeeded)
}

@Test func reportsTemplateErrorsWithPositions() throws {
    let engine = TemplateEngine()
    let r = try engine.render("line one\n{{ x | definitelynotafilter }}")
    #expect(r.errors.first?.code == "UNKNOWN_FILTER")
    #expect(r.errors.first?.line == 2)
}

@Test func validatesWithoutData() {
    let engine = TemplateEngine()
    #expect(engine.validate("{{ title }}").isEmpty)
    #expect(engine.validate("{% if x %}").first?.code == "PARSE_ERROR")
}

@Test func resolvesMissingNamesFromTheHost() throws {
    let engine = TemplateEngine()
    let r = try engine.render("{{ host }}|{{ other }}", resolve: { $0 == "host" ? ["a": 1] : nil })
    #expect(r.output == #"{"a":1}|"#)
}

@Test func rejectsNonObjectVariables() {
    let engine = TemplateEngine()
    #expect(throws: TemplateEngineError.self) {
        try engine.render("x", variablesJSON: Data("[1]".utf8))
    }
}

@Test func enforcesLimits() throws {
    var limits = TemplateLimits()
    limits.maxOutputLength = 5
    let engine = TemplateEngine(limits: limits)
    let r = try engine.render("0123456789")
    #expect(r.errors.first?.code == "LIMIT_EXCEEDED")
}

@Test func customFiltersReturnStringsAndTypedValues() throws {
    let engine = try TemplateEngine(filters: [
        "shout": { $0.value.uppercased() + "!" },
        "pair": { _ in ["a", "b"] },
        "args": { call in call.arguments.count },
    ])
    let r = try engine.render(
        "{{ name | shout }} {{ x | pair | join:\"+\" }} {{ x | args:(1, \"two\") }}",
        variables: ["name": "ann"])
    #expect(r.errors.isEmpty)
    #expect(r.output == "ANN! a+b 2")
    #expect(engine.validate("{{ a | shout | pair }}").isEmpty)
}

@Test func customFiltersSeeRawValuesAndReportProblems() throws {
    struct Nope: Error, CustomStringConvertible { var description: String { "nope" } }
    let engine = TemplateEngine()
    try engine.addFilter("kind") { call in
        call.warn("careful")
        return call.rawValue is [Any] ? "array" : "other"
    }
    try engine.addFilter("fails") { _ in throw Nope() }
    let r = try engine.render("{{ n | kind }}", variables: ["n": [1, 2]])
    #expect(r.output == "array")
    #expect(r.warnings.first?.message == "careful")
    #expect(r.warnings.first?.filter == "kind")
    let f = try engine.render("{{ a | fails }}")
    #expect(f.errors.first?.code == "FILTER_ERROR")
    #expect(f.errors.first?.message == #"Filter "fails" failed: nope"#)
    #expect(throws: TemplateEngineError.self) { try engine.addFilter("not valid") { _ in nil } }
}

@Test func customFiltersCanReplaceBuiltIns() throws {
    let engine = try TemplateEngine(filters: ["upper": { _ in "custom" }])
    #expect(try engine.render("{{ \"x\" | upper }}").output == "custom")
}
