import CZmd
import Foundation

/// Hard limits on a render (zero fields keep the defaults).
public struct TemplateLimits: Sendable, Hashable {
    public var maxTemplateLength: UInt64 = 0
    public var maxOutputLength: UInt64 = 0
    public var maxValueLength: UInt64 = 0
    public var maxOperations: UInt64 = 0
    public var maxDepth: UInt64 = 0
    public init() {}
}

/// An error or warning from a template, with its position.
public struct TemplateDiagnostic: Sendable, Hashable {
    public let message: String
    /// 1-based.
    public let line: Int
    /// 1-based, in UTF-16 units.
    public let column: Int
    /// e.g. `PARSE_ERROR`, `UNKNOWN_FILTER`, `FILTER_WARNING`.
    public let code: String
    /// The filter a warning came from.
    public let filter: String?
}

public struct TemplateResult: Sendable {
    public let output: String
    public let errors: [TemplateDiagnostic]
    public let warnings: [TemplateDiagnostic]
    public var succeeded: Bool { errors.isEmpty }
}

public enum TemplateEngineError: Error {
    case outOfMemory
    /// The variables could not be encoded as a JSON object.
    case invalidVariables
    /// A custom filter name that can't be written in a template
    /// (allowed: `[A-Za-z_@][A-Za-z0-9_@.-]*`).
    case invalidFilterName(String)
}

/// One call of a custom filter. Only valid while the filter runs.
public struct TemplateFilterCall {
    /// The input, serialised the way built-in filters see it (arrays and objects as JSON).
    public let value: String
    /// The raw parameter text as the engine passes it (string arguments keep their quotes),
    /// or `nil` when the filter has no parameter.
    public let param: String?
    fileprivate let handle: OpaquePointer

    /// The input before serialisation (`nil` when undefined, `NSNull` for null).
    public var rawValue: Any? { jsonValue(zmd_tpl_filter_raw_value) }

    /// The evaluated arguments, before they were joined into `param`.
    public var arguments: [Any] { (jsonValue(zmd_tpl_filter_raw_arguments) as? [Any]) ?? [] }

    /// Report a `FILTER_WARNING` (rendering continues).
    public func warn(_ message: String) {
        var m = message
        _ = m.withUTF8 { zmd_tpl_filter_warn(handle, UnsafeRawPointer($0.baseAddress)?.assumingMemoryBound(to: CChar.self), $0.count) }
    }

    private func jsonValue(_ get: (OpaquePointer?, UnsafeMutablePointer<Int>?) -> UnsafePointer<CChar>?) -> Any? {
        var n = 0
        guard let p = get(handle, &n) else { return nil }
        let data = Data(bytes: p, count: n)
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

/// A custom filter. Return a `String` for a string result, or any other
/// JSON-compatible value (numbers, `Bool`, arrays, dictionaries, `NSNull`) for a
/// typed result; `nil` gives an empty string. Throwing reports a `FILTER_ERROR`.
public typealias TemplateFilter = @Sendable (TemplateFilterCall) throws -> Any?

/// zmd's template language: `{{ variable | filter }}`, `{% if %}`, `{% for %}`.
///
/// Template problems are reported in `TemplateResult`; they are not thrown.
/// An engine can render from several threads once it is configured.
public final class TemplateEngine: @unchecked Sendable {
    private let handle: OpaquePointer
    /// Retained filter closures; the C engine holds unretained pointers to them.
    private var filterBoxes: [Unmanaged<FilterBox>] = []

    /// `filters` are added as by `addFilter`, replacing built-ins with the same name.
    public convenience init(
        limits: TemplateLimits = TemplateLimits(),
        allowRegex: Bool = true,
        filters: [String: TemplateFilter]
    ) throws {
        self.init(limits: limits, allowRegex: allowRegex)
        for (name, fn) in filters.sorted(by: { $0.key < $1.key }) { try addFilter(name, fn) }
    }

    public init(limits: TemplateLimits = TemplateLimits(), allowRegex: Bool = true) {
        guard let h = zmd_tpl_engine_new() else { fatalError("zmd: out of memory") }
        handle = h
        var l = ZmdTplLimits(
            max_template_length: limits.maxTemplateLength,
            max_output_length: limits.maxOutputLength,
            max_value_length: limits.maxValueLength,
            max_operations: limits.maxOperations,
            max_depth: limits.maxDepth)
        _ = zmd_tpl_engine_set_limits(h, &l)
        zmd_tpl_engine_set_allow_regex(h, allowRegex ? 1 : 0)
    }

    deinit {
        zmd_tpl_engine_free(handle)
        for box in filterBoxes { box.release() }
    }

    /// Register a custom filter, replacing any filter with the same name (built-ins
    /// included). Add filters before sharing the engine between threads.
    public func addFilter(_ name: String, _ fn: @escaping TemplateFilter) throws {
        let box = Unmanaged.passRetained(FilterBox(fn))
        var n = name
        let rc: Int32 = n.withUTF8 { b in
            zmd_tpl_engine_add_filter(
                handle, UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), b.count,
                filterTrampoline, box.toOpaque())
        }
        guard rc == 0 else {
            box.release()
            if rc == ZMD_TPL_ENOMEM { throw TemplateEngineError.outOfMemory }
            throw TemplateEngineError.invalidFilterName(name)
        }
        filterBoxes.append(box)
    }

    /// Render with variables given as a JSON-compatible dictionary
    /// (`String`, `NSNumber`/`Int`/`Double`/`Bool`, arrays, dictionaries, `NSNull`).
    ///
    /// `resolve` supplies names missing from `variables`; return `nil` for
    /// "undefined". Throwing reports a `RESOLVE_ERROR` in the result.
    public func render(
        _ template: String,
        variables: [String: Any] = [:],
        trimOutput: Bool = false,
        resolve: ((String) throws -> Any?)? = nil
    ) throws -> TemplateResult {
        guard JSONSerialization.isValidJSONObject(variables),
              let data = try? JSONSerialization.data(withJSONObject: variables)
        else { throw TemplateEngineError.invalidVariables }
        return try render(template, variablesJSON: data, trimOutput: trimOutput, resolve: resolve)
    }

    /// Render with variables supplied as UTF-8 JSON text (an object).
    public func render(
        _ template: String,
        variablesJSON: Data,
        trimOutput: Bool = false,
        resolve: ((String) throws -> Any?)? = nil
    ) throws -> TemplateResult {
        var out: UnsafeMutablePointer<ZmdTplResult>?
        var tpl = template
        let rc: Int32 = tpl.withUTF8 { t in
            variablesJSON.withUnsafeBytes { v in
                let vars = v.bindMemory(to: CChar.self).baseAddress
                if let resolve {
                    let box = Unmanaged.passRetained(ResolverBox(resolve))
                    defer { box.release() }
                    return zmd_tpl_render(
                        handle, t.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }, t.count,
                        vars, v.count, trimOutput ? 1 : 0, resolverTrampoline, box.toOpaque(), &out)
                }
                return zmd_tpl_render(
                    handle, t.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }, t.count,
                    vars, v.count, trimOutput ? 1 : 0, nil, nil, &out)
            }
        }
        try check(rc)
        defer { zmd_tpl_result_free(out) }
        return convert(out!.pointee)
    }

    /// Static checks only: syntax, filter names and literal filter arguments.
    public func validate(_ template: String) -> [TemplateDiagnostic] {
        var out: UnsafeMutablePointer<ZmdTplResult>?
        var tpl = template
        let rc: Int32 = tpl.withUTF8 { t in
            zmd_tpl_validate(handle, t.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }, t.count, &out)
        }
        guard rc == 0, let out else { return [] }
        defer { zmd_tpl_result_free(out) }
        return convert(out.pointee).errors
    }

    private func check(_ rc: Int32) throws {
        switch rc {
        case 0: return
        case ZMD_TPL_ENOMEM: throw TemplateEngineError.outOfMemory
        default: throw TemplateEngineError.invalidVariables
        }
    }

    private func convert(_ r: ZmdTplResult) -> TemplateResult {
        func diags(_ p: UnsafePointer<ZmdTplDiagnostic>?, _ n: Int) -> [TemplateDiagnostic] {
            guard let p else { return [] }
            return (0..<n).map { i in
                let d = p[i]
                let filter = text(d.filter, d.filter_len)
                return TemplateDiagnostic(
                    message: text(d.message, d.message_len), line: Int(d.line), column: Int(d.column),
                    code: String(cString: d.code), filter: filter.isEmpty ? nil : filter)
            }
        }
        return TemplateResult(
            output: text(r.output, r.output_len),
            errors: diags(r.errors, r.error_count),
            warnings: diags(r.warnings, r.warning_count))
    }
}

private final class ResolverBox {
    let fn: (String) throws -> Any?
    init(_ fn: @escaping (String) throws -> Any?) { self.fn = fn }
}

private final class FilterBox {
    let fn: TemplateFilter
    init(_ fn: @escaping TemplateFilter) { self.fn = fn }
}

/// JSON text for any JSON-compatible value, including top-level scalars.
private func jsonText(_ value: Any) throws -> String {
    // JSONSerialization needs a container at the top level; wrap and unwrap.
    let wrapped = try JSONSerialization.data(withJSONObject: ["v": value])
    // {"v":<value>} → <value>
    return String(String(decoding: wrapped, as: UTF8.self).dropFirst(5).dropLast(1))
}

private func text(_ p: UnsafePointer<CChar>?, _ n: Int) -> String {
    guard let p, n > 0 else { return "" }
    return String(decoding: UnsafeRawBufferPointer(start: p, count: n), as: UTF8.self)
}

private let filterTrampoline: @convention(c) (
    UnsafeMutableRawPointer?, OpaquePointer?, UnsafePointer<CChar>?, Int, UnsafePointer<CChar>?, Int,
    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<Int>?
) -> Int32 = { user, call, value, valueLen, param, paramLen, out, outLen in
    guard let user, let call, let out, let outLen else { return ZMD_TPL_FILTER_ERROR }
    let box = Unmanaged<FilterBox>.fromOpaque(user).takeUnretainedValue()
    let c = TemplateFilterCall(
        value: text(value, valueLen), param: param.map { text($0, paramLen) }, handle: call)
    do {
        switch try box.fn(c) {
        case nil:
            return ZMD_TPL_FILTER_STRING
        case let s as String:
            mallocCopy(Array(s.utf8), out, outLen)
            return ZMD_TPL_FILTER_STRING
        case let v?:
            mallocCopy(Array(try jsonText(v).utf8), out, outLen)
            return ZMD_TPL_FILTER_JSON
        }
    } catch {
        mallocCopy(Array(String(describing: error).utf8), out, outLen)
        return ZMD_TPL_FILTER_ERROR
    }
}

private func mallocCopy(_ bytes: [UInt8], _ json: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, _ len: UnsafeMutablePointer<Int>) {
    let p = malloc(max(bytes.count, 1))!.assumingMemoryBound(to: CChar.self)
    bytes.withUnsafeBytes { src in
        if let base = src.baseAddress { memcpy(p, base, bytes.count) }
    }
    json.pointee = p
    len.pointee = bytes.count
}

private let resolverTrampoline: @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<Int>?
) -> Int32 = { user, name, nameLen, json, len in
    guard let user, let name, let json, let len else { return 1 }
    let box = Unmanaged<ResolverBox>.fromOpaque(user).takeUnretainedValue()
    let key = String(decoding: UnsafeRawBufferPointer(start: name, count: nameLen), as: UTF8.self)
    do {
        guard let value = try box.fn(key) else { return 1 }
        mallocCopy(Array(try jsonText(value).utf8), json, len)
        return 0
    } catch {
        mallocCopy(Array(String(describing: error).utf8), json, len)
        return -1
    }
}
