import CryptoKit
import CommonCrypto
import Foundation
import JavaScriptCore
import SwiftSoup
#if canImport(UIKit)
import UIKit
#endif

public struct RuleExecutionContext: Sendable {
    var nestedRuleDepth = 0
    var replacesEachListItem = false
    var explore: ExploreScriptState?
    var cancellation: RuleExecutionCancellation?
    var requestTimeout: TimeInterval?
    var maximumResponseBytes: Int?

    func checkCancellation() throws {
        try cancellation?.check()
        try Task.checkCancellation()
    }
    public var variables: [String: String]
    public var baseURL: String
    public var key: String?
    public var page: Int?
    public var source: BookSource?
    public var book: Book?
    public var chapter: BookChapter?
    public var rssArticle: RssArticle?
    public var isHTMLFragment: Bool
    public var content: JSONValue?

    public init(
        variables: [String: String] = [:],
        baseURL: String = "",
        key: String? = nil,
        page: Int? = nil,
        source: BookSource? = nil,
        book: Book? = nil,
        chapter: BookChapter? = nil,
        rssArticle: RssArticle? = nil,
        isHTMLFragment: Bool = false,
        content: JSONValue? = nil
    ) {
        self.variables = rssArticle?.variableMap.merging(variables) { _, current in current } ?? variables
        self.baseURL = baseURL
        self.key = key
        self.page = page
        self.source = source
        self.book = book
        self.chapter = chapter
        self.rssArticle = rssArticle
        self.isHTMLFragment = isHTMLFragment
        self.content = content
    }
}

/// Carries cancellation across the synchronous worker and all nested rules.
/// It checks cooperative boundaries; it cannot interrupt a running JS opcode.
final class RuleExecutionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    func cancel() {
        let pending: [@Sendable () -> Void] = lock.withLock {
            guard !cancelled else { return [] }
            cancelled = true
            let values = Array(handlers.values)
            handlers.removeAll()
            return values
        }
        for handler in pending { handler() }
    }

    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    func addHandler(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let alreadyCancelled: Bool = lock.withLock {
            if cancelled { return true }
            handlers[id] = handler
            return false
        }
        if alreadyCancelled { handler() }
        return id
    }

    func removeHandler(_ id: UUID) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }
}

public struct JavaScriptRuleResult: Sendable {
    public var value: JSONValue
    public var variables: [String: String]
    public var rssArticle: RssArticle? = nil
}

/// JavaScript's synchronous network bridges can block. Keep those calls off
/// Swift's cooperative executor and off shared actors such as the cookie policy.
enum RuleExecutionWorker {
    private static let rulePool = RuleExecutionThreadPool(namePrefix: "Legado.RuleWorker")
    private static let scriptPool = RuleExecutionThreadPool(namePrefix: "Legado.ScriptWorker")

    static var isCurrentWorker: Bool { RuleExecutionThreadPool.isCurrentWorker }

    static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let result = try await withCheckedThrowingContinuation { continuation in
            scriptPool.submit { continuation.resume(with: Result { try operation() }) }
        }
        try Task.checkCancellation()
        return result
    }

    static func runRule<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let result = try await withCheckedThrowingContinuation { continuation in
            rulePool.submit { continuation.resume(with: Result { try operation() }) }
        }
        try Task.checkCancellation()
        return result
    }

    static func nestedRule<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) throws -> Value {
        if RuleExecutionThreadPool.isCurrentWorker { return try operation() }
        let ready = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var output: Result<Value, Error>?
        rulePool.submit {
            let result = Result { try operation() }
            lock.withLock { output = result }
            ready.signal()
        }
        ready.wait()
        return try lock.withLock { try output!.get() }
    }

    static func withVirtualMachine<Value>(_ operation: (JSVirtualMachine) throws -> Value) rethrows -> Value {
        try RuleExecutionThreadPool.withVirtualMachine(operation)
    }

    static func recycleVirtualMachineIfNeeded(force: Bool = false) {
        RuleExecutionThreadPool.recycleVirtualMachineIfNeeded(force: force)
    }
}

/// SwiftSoup and nested JSC calls need more stack than GCD's small default.
/// A fixed pool bounds memory/thread growth; nested calls reuse their worker.
private final class RuleExecutionThreadPool: @unchecked Sendable {
    private final class WorkerVMState {
        var virtualMachine: JSVirtualMachine?
        var evaluations = 0
        var activeDepth = 0
    }

    private static let marker = "Legado.RuleExecutionWorker"
    private static let vmStateKey = "Legado.RuleExecutionWorker.VMState"
    private static let vmRecycleThreshold = 24

    static var isCurrentWorker: Bool { Thread.current.threadDictionary[marker] as? Bool == true }

    static func withVirtualMachine<Value>(_ operation: (JSVirtualMachine) throws -> Value) rethrows -> Value {
        guard let state = Thread.current.threadDictionary[vmStateKey] as? WorkerVMState else {
            return try autoreleasepool {
                try operation(JSVirtualMachine())
            }
        }
        let vm: JSVirtualMachine
        if let existing = state.virtualMachine {
            vm = existing
        } else {
            vm = JSVirtualMachine()
            state.virtualMachine = vm
            state.evaluations = 0
        }
        state.activeDepth += 1
        state.evaluations += 1
        defer { state.activeDepth -= 1 }
        return try autoreleasepool {
            try operation(vm)
        }
    }

    static func recycleVirtualMachineIfNeeded(force: Bool = false) {
        guard let state = Thread.current.threadDictionary[vmStateKey] as? WorkerVMState,
              state.activeDepth == 0,
              state.virtualMachine != nil,
              force || state.evaluations >= vmRecycleThreshold else { return }
        autoreleasepool {
            state.virtualMachine = nil
            state.evaluations = 0
        }
    }

    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var threads: [Thread] = []

    init(namePrefix: String) {
        for index in 0..<min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 8) {
            let thread = Thread { [self] in
                Thread.current.threadDictionary[Self.marker] = true
                Thread.current.threadDictionary[Self.vmStateKey] = WorkerVMState()
                while true {
                    condition.lock()
                    while jobs.isEmpty { condition.wait() }
                    let job = jobs.removeFirst()
                    condition.unlock()
                    autoreleasepool {
                        job()
                        // Reuse the DOM across fields in one job, but don't pin
                        // large pages on long-lived workers between sources.
                        ThreadLocalDOMCache.releaseCurrent()
                    }
                    condition.lock()
                    let isIdle = jobs.isEmpty
                    condition.unlock()
                    Self.recycleVirtualMachineIfNeeded(force: isIdle)
                }
            }
            thread.name = "\(namePrefix).\(index)"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 * 1_024 * 1_024
            threads.append(thread)
            thread.start()
        }
    }

    func submit(_ job: @escaping @Sendable () -> Void) {
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }
}

public protocol JavaScriptNetworkLoading: Sendable {
    func load(_ request: URLRequest) throws -> HTTPResponse
}

public protocol JavaScriptRedirectNetworkLoading: JavaScriptNetworkLoading {
    func load(_ request: URLRequest, followRedirects: Bool) throws -> HTTPResponse
}

public final class SynchronousJavaScriptNetworkLoader: JavaScriptRedirectNetworkLoading, @unchecked Sendable {
    public init() {}

    public func load(_ request: URLRequest) throws -> HTTPResponse {
        try load(request, followRedirects: true, cancellation: nil)
    }

    public func load(_ original: URLRequest, followRedirects: Bool) throws -> HTTPResponse {
        try load(original, followRedirects: followRedirects, cancellation: nil)
    }

    func load(
        _ original: URLRequest,
        followRedirects: Bool,
        cancellation: RuleExecutionCancellation?
    ) throws -> HTTPResponse {
        try cancellation?.check()
        let settings = ApplicationSettingsStore.shared.settings
        var request = settings.configure(original)
        if !followRedirects {
            let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
            URLProtocol.setProperty(true, forKey: LegadoHTTPRequestProperty.sourceHandlesRedirects, in: mutable)
            request = mutable as URLRequest
        }
        let configuredRequest = request
        let signal = BlockingRequestSignal<HTTPResponse>()
        // The synchronous JS caller waits for this request. Detached tasks
        // otherwise default to medium priority and cause priority inversion
        // during interactive search/source switching.
        let task = Task.detached(priority: Task.currentPriority) {
            let value: Result<HTTPResponse, Error>
            do {
                let response = try await URLSessionHTTPTransport.shared.data(for: configuredRequest)
                value = .success(response)
            } catch HTTPClientError.statusResponse(let response) {
                value = .success(response)
            } catch {
                value = .failure(error)
            }
            signal.complete(value)
        }
        let cancelToken = cancellation?.addHandler {
            task.cancel()
            signal.complete(.failure(CancellationError()))
        }
        defer { if let cancelToken { cancellation?.removeHandler(cancelToken) } }
        let timeout = min(max(configuredRequest.timeoutInterval, 1), 180)
        guard signal.wait(timeout: timeout + 1) else {
            task.cancel()
            throw URLError(.timedOut)
        }
        return try signal.result().get()
    }
}

private final class BlockingRequestSignal<Value: Sendable>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: Result<Value, Error>?

    func complete(_ value: Result<Value, Error>) {
        let shouldSignal: Bool = lock.withLock {
            guard stored == nil else { return false }
            stored = value
            return true
        }
        if shouldSignal { semaphore.signal() }
    }

    func wait(timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeout) == .success
    }

    func result() -> Result<Value, Error> {
        lock.withLock { stored ?? .failure(HTTPClientError.nonHTTPResponse) }
    }
}

/// Installed only while a user is interacting with a source.
public protocol SourceScriptInteraction: Sendable {
    func browse(_ address: String, title: String, waitsForDismissal: Bool) -> [String: String]
    func requestVerificationCode(_ imageURL: String) -> String
    func showMessage(_ message: String)
    func refreshDiscovery()
}

public extension SourceScriptInteraction {
    func requestVerificationCode(_ imageURL: String) -> String { "" }
}

private final class ScriptMemoryValues: @unchecked Sendable {
    static let shared = ScriptMemoryValues()
    let values = NSCache<NSString, NSString>()
    private init() { values.totalCostLimit = 4 * 1024 * 1024 }
}

public struct JavaScriptRuleEvaluator: Sendable {
    public var interaction: (any SourceScriptInteraction)?
    public var maximumScriptLength: Int
    public var maximumLibraryLength: Int
    public var maximumResultLength: Int
    private let networkLoader: any JavaScriptNetworkLoading
    private let urlBuilder: LegadoURLBuilder
    private let rssVariableStore: RSSVariableStore

    public func evaluateAsync(script: String, result: JSONValue, executionContext: RuleExecutionContext) async throws -> JavaScriptRuleResult {
        try await RuleExecutionWorker.run {
            try evaluate(script: script, result: result, executionContext: executionContext)
        }
    }

    public init(
        maximumScriptLength: Int = 64 * 1_024,
        maximumLibraryLength: Int = 128 * 1_024,
        maximumResultLength: Int = 2 * 1_024 * 1_024,
        networkLoader: any JavaScriptNetworkLoading = SynchronousJavaScriptNetworkLoader(),
        urlBuilder: LegadoURLBuilder = .init(),
        rssVariableStore: RSSVariableStore = .shared
    ) {
        self.maximumScriptLength = maximumScriptLength
        self.maximumLibraryLength = maximumLibraryLength
        self.maximumResultLength = maximumResultLength
        self.networkLoader = networkLoader
        self.urlBuilder = urlBuilder
        self.rssVariableStore = rssVariableStore
    }

    public func evaluate(
        script: String,
        result: JSONValue,
        executionContext: RuleExecutionContext
    ) throws -> JavaScriptRuleResult {
        try RuleExecutionWorker.withVirtualMachine { virtualMachine in
            try evaluate(script: script, result: result, executionContext: executionContext,
                         virtualMachine: virtualMachine, stringifyResult: false)
        }
    }

    func settingVariable(_ key: String, value: String, context: RuleExecutionContext) throws -> RuleExecutionContext {
        try context.checkCancellation()
        var context = context
        guard var article = context.rssArticle else {
            context.variables[key] = value
            return context
        }
        let box = JSVariableBox(context.variables)
        box.rssState = article.ruleVariableState ?? RSSVariableState(store: rssVariableStore, article: article)
        box.putVariable(key, value)
        try box.rssState?.commit()
        article.variable = String(decoding: try JSONEncoder().encode(box.values), as: UTF8.self)
        article.ruleVariableState = box.rssState
        context.variables = box.values
        context.rssArticle = article
        return context
    }

    func variable(_ key: String, context: RuleExecutionContext) throws -> String {
        try context.checkCancellation()
        if let value = context.variables[key] { return value }
        guard let article = context.rssArticle else { return "" }
        let state = article.ruleVariableState ?? RSSVariableState(store: rssVariableStore, article: article)
        return try state.get(key) ?? ""
    }

    func evaluateBookUpdateAsync(
        script: String, book: Book, source: BookSource, refresher: any BookUpdateJavaScriptRefreshing
    ) async throws -> Book {
        try await RuleExecutionWorker.run {
            let variables = book.variable.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
            let result = try RuleExecutionWorker.withVirtualMachine { virtualMachine in
                // preUpdateJs receives a Codable snapshot. Keep personal notes out of source scripts.
                var metadata = book
                metadata.remark = nil
                return try evaluate(
                    script: script + "\n;JSON.stringify(book)", result: .null,
                    executionContext: .init(variables: variables, baseURL: book.bookUrl, source: source, book: metadata),
                    virtualMachine: virtualMachine, stringifyResult: false, bookRefresher: refresher
                )
            }
            var updated: Book
            do { updated = try JSONDecoder().decode(Book.self, from: Data(result.value.stringValue.utf8)) }
            catch { throw RuleEngineError.invalidInput(rule: script, expected: "更新前脚本产生了无效书籍字段：\(error.localizedDescription)") }
            updated.remark = book.remark
            updated.variable = result.variables.isEmpty ? nil : String(decoding: try JSONEncoder().encode(result.variables), as: UTF8.self)
            return updated
        }
    }

    /// TOC formatJs runs after deduplication in reading order. Android reuses
    /// its script bindings so gInt and other script globals survive each title.
    func formatChapterTitles(
        script: String,
        chapters: [BookChapter]
    ) async throws -> (chapters: [BookChapter], diagnostics: [RuleDiagnostic]) {
        try await RuleExecutionWorker.run {
            guard script.utf8.count <= maximumScriptLength else {
                throw RuleEngineError.resourceLimit(rule: script, detail: "JavaScript 规则超过长度上限")
            }
            try rejectUnboundedExecution(script)
            guard let context = JSContext() else {
                throw RuleEngineError.invalidInput(rule: script, expected: "无法创建 JavaScriptCore 上下文")
            }
            var exceptionMessage: String?
            var handlingException = false
            context.exceptionHandler = { _, exception in
                guard !handlingException else {
                    exceptionMessage = exceptionMessage ?? "JavaScript 异常（异常对象无法转换为文本）"
                    return
                }
                handlingException = true
                defer { handlingException = false }
                exceptionMessage = exception?.toString() ?? exceptionMessage ?? "未知 JavaScript 异常"
            }
            context.setObject(0, forKeyedSubscript: "gInt" as NSString)
            let preparedScript = RhinoScriptCompatibility.normalize(script)
            var formatted = chapters
            var diagnostics: [RuleDiagnostic] = []
            for index in formatted.indices {
                autoreleasepool {
                    exceptionMessage = nil
                    context.exception = nil
                    installChapter(in: context, chapter: formatted[index])
                    context.setObject(index + 1, forKeyedSubscript: "index" as NSString)
                    let value = context.evaluateScript(preparedScript)
                    // Rhino unwraps null/undefined to null: keep the old title.
                    let title = value.flatMap { $0.isNull || $0.isUndefined ? nil : $0.toString() }
                    if let exceptionMessage {
                        diagnostics.append(.init(severity: .warning, code: "toc.format",
                            message: "第\(index + 1)项标题处理失败：\(exceptionMessage)", rule: script))
                    } else if let title {
                        if title.utf8.count <= maximumResultLength {
                            formatted[index].title = title
                        } else {
                            diagnostics.append(.init(severity: .warning, code: "toc.format",
                                message: "第\(index + 1)项标题处理结果超过长度上限", rule: script))
                        }
                    }
                }
            }
            return (formatted, diagnostics)
        }
    }

    /// A rule shares java.get/put storage, but each match gets fresh JS globals.
    /// Keep this closure on the synchronous replacement call's thread.
    func replacementEvaluator(script: String, book: Book, chapter: BookChapter) -> (String) throws -> String {
        var virtualMachine: JSVirtualMachine?
        var executionContext = RuleExecutionContext(book: book, chapter: chapter)
        return { match in
            if virtualMachine == nil { virtualMachine = JSVirtualMachine() }
            let result = try autoreleasepool {
                try evaluate(script: script, result: .string(match), executionContext: executionContext,
                             virtualMachine: virtualMachine!, stringifyResult: true)
            }
            executionContext.variables = result.variables
            return result.value.stringValue
        }
    }

    private func evaluate(
        script: String,
        result: JSONValue,
        executionContext: RuleExecutionContext,
        virtualMachine: JSVirtualMachine,
        stringifyResult: Bool,
        bookRefresher: (any BookUpdateJavaScriptRefreshing)? = nil
    ) throws -> JavaScriptRuleResult {
        try executionContext.checkCancellation()
        guard script.utf8.count <= maximumScriptLength else {
            throw RuleEngineError.resourceLimit(rule: script, detail: "JavaScript 规则超过长度上限")
        }
        try rejectUnboundedExecution(script)

        let box = JSVariableBox(executionContext.rssArticle?.variableMap.merging(executionContext.variables) { _, current in current }
            ?? executionContext.variables)
        if let article = executionContext.rssArticle {
            box.rssState = article.ruleVariableState ?? RSSVariableState(store: rssVariableStore, article: article)
        }
        guard let context = JSContext(virtualMachine: virtualMachine) else {
            throw RuleEngineError.invalidInput(rule: script, expected: "无法创建 JavaScriptCore 上下文")
        }
        var exceptionMessage: String?
        var handlingException = false
        context.exceptionHandler = { _, exception in
            guard !handlingException else {
                exceptionMessage = exceptionMessage ?? "JavaScript 异常（异常对象无法转换为文本）"
                return
            }
            handlingException = true
            defer { handlingException = false }
            exceptionMessage = exception?.toString() ?? exceptionMessage ?? "未知 JavaScript 异常"
            DiagnosticLog.shared.record(.error, category: "JS", message: exceptionMessage ?? "未知 JavaScript 异常")
        }
        box.onError = { [weak context] error in
            context?.exception = JSValue(newErrorFromMessage: "RSS 变量存储失败：\(error.localizedDescription)", in: context)
        }
        context.setObject(result.foundationObject, forKeyedSubscript: "result" as NSString)
        context.setObject((executionContext.content ?? result).foundationObject, forKeyedSubscript: "src" as NSString)
        context.setObject(result.foundationObject, forKeyedSubscript: "$" as NSString)
        context.setObject(executionContext.baseURL, forKeyedSubscript: "baseUrl" as NSString)
        context.setObject(executionContext.key ?? "", forKeyedSubscript: "key" as NSString)
        context.setObject(executionContext.page ?? 0, forKeyedSubscript: "page" as NSString)
        for key in ["speakText", "speakVoice"] {
            if let value = executionContext.variables[key] {
                context.setObject(value, forKeyedSubscript: key as NSString)
            }
        }
        // Android exposes a numeric rate in expressions, while java.get reads the original string.
        if let rate = executionContext.variables["speakSpeed"].flatMap(Int.init) {
            context.setObject(rate, forKeyedSubscript: "speakSpeed" as NSString)
        }
        installJava(in: context, variables: box, result: result, executionContext: executionContext)
        installCookie(in: context, source: executionContext.source)
        if let source = executionContext.source { installCache(in: context, sourceID: source.id) }
        installJavaImporterCompatibility(in: context)
        installSource(in: context, source: executionContext.source, variables: box)
        if let explore = executionContext.explore {
            installExploreInfoMap(explore, sourceID: executionContext.source?.id, in: context)
        }
        installBook(in: context, book: executionContext.book)
        if let bookRefresher, let book = executionContext.book {
            try installUpdatableBook(in: context, book: book, variables: box, refresher: bookRefresher)
        }
        installChapter(in: context, chapter: executionContext.chapter)
        let articleObject = installRSSArticle(in: context, article: executionContext.rssArticle, variables: box)
        context.evaluateScript("""
            (function () {
              // Coerce only the input bindings. Keep field names (including
              // "toString") and normal array concatenation available to rules.
              const encode = JSON.stringify;
              function bindJSON(input) {
                if (!input || typeof input !== 'object') return;
                if (!Object.prototype.hasOwnProperty.call(input, 'toString')) {
                  Object.defineProperty(input, 'toString', {
                    configurable: true, writable: true,
                    value() { return encode(this); }
                  });
                }
                const joinArray = Array.isArray(input) ? Array.prototype.toString : null;
                Object.defineProperty(input, Symbol.toPrimitive, {
                  configurable: true,
                  value(hint) { return joinArray && hint !== 'string' ? joinArray.call(this) : encode(this); }
                });
              }
              bindJSON(result);
              bindJSON($);
              bindJSON(src);
              var nativeParse = JSON.parse;
              JSON.parse = function (value) {
                if (typeof value !== 'string') return value;
                var text = value;
                if (text.charCodeAt(0) === 0xFEFF) text = text.slice(1);
                text = text.trim();
                if (text.length > 0 && '[{"-0123456789tfn'.indexOf(text.charAt(0)) < 0) return value;
                return nativeParse(text);
              };
            })();
            """)

        // A syntax or runtime error in the shared bootstrap would otherwise stay
        // in exceptionMessage and be misreported as a jsLib or rule failure.
        if let exceptionMessage {
            throw RuleEngineError.malformedRule(rule: script, detail: "书源脚本环境初始化失败：\(exceptionMessage)")
        }
        context.exception = nil

        if let library = executionContext.source?.jsLib?.trimmingCharacters(in: .whitespacesAndNewlines),
           !library.isEmpty {
            guard library.utf8.count <= maximumLibraryLength else {
                throw RuleEngineError.resourceLimit(rule: library, detail: "书源 jsLib 超过长度上限")
            }
            try rejectUnboundedExecution(library)
            // 兼容 Rhino 解构箭头参数，并把 JSON 形式的在线脚本库展开为可执行脚本。
            let preparedLibrary = RhinoScriptCompatibility.prepareLibrary(library)
            guard preparedLibrary.utf8.count <= maximumLibraryLength else {
                throw RuleEngineError.resourceLimit(rule: library, detail: "书源 jsLib 展开后超过长度上限")
            }
            if !preparedLibrary.isEmpty {
                context.evaluateScript(preparedLibrary)
                if let exceptionMessage {
                    throw RuleEngineError.malformedRule(rule: library, detail: "书源 jsLib 执行失败：\(exceptionMessage)")
                }
            }
            context.exception = nil
        }

        let evaluated = context.evaluateScript(RhinoScriptCompatibility.normalize(script))
        if let exceptionMessage {
            throw RuleEngineError.malformedRule(rule: script, detail: "JavaScript 执行失败：\(exceptionMessage)")
        }
        // JavaString supplies getBytes() on a boxed JS String. JSC otherwise
        // bridges it as {"0":"第", "1":"一", ...}, corrupting decrypted text.
        let normalized = evaluated.flatMap {
            context.objectForKeyedSubscript("__legadoUnboxString")?.call(withArguments: [$0])
        }
        let value: JSONValue
        if stringifyResult {
            // Rhino unwraps undefined to null before RegexExtensions.kt calls
            // toString(). Preserve strings directly, rather than JSON encoding.
            if let evaluated, !evaluated.isUndefined, !evaluated.isNull {
                let text = evaluated.toString() ?? "null"
                if evaluated.isNumber {
                    // The reference runs Rhino in interpreted mode, yielding JVM Doubles.
                    let number = evaluated.toDouble()
                    value = .string(number.isFinite ? String(number) : text)
                } else {
                    value = .string(text)
                }
            } else {
                value = .string("null")
            }
        } else {
            value = JSONValue.bridge(normalized?.toObject())
        }
        if let exceptionMessage {
            throw RuleEngineError.malformedRule(rule: script, detail: "JavaScript 执行失败：\(exceptionMessage)")
        }
        guard value.stringValue.utf8.count <= maximumResultLength else {
            throw RuleEngineError.resourceLimit(rule: script, detail: "JavaScript 结果超过长度上限")
        }
        if let explore = executionContext.explore, explore.canPersist {
            let map = try exploreValues(context.objectForKeyedSubscript("infoMap")?.toObject(), script: script)
            explore.update(map)
        }
        if let error = box.error { throw error }
        try executionContext.checkCancellation()
        var article = try updatedRSSArticle(articleObject, original: executionContext.rssArticle, variables: box.values, variableState: box.rssState)
        try executionContext.checkCancellation()
        try box.rssState?.commit()
        article?.ruleVariableState = box.rssState
        return .init(value: value, variables: box.values, rssArticle: article)
    }

    private func installJava(
        in context: JSContext,
        variables: AnyObject,
        result: JSONValue,
        executionContext: RuleExecutionContext
    ) {
        guard let box = variables as? JSVariableBox else { return }
        installJavaBlocks(
            in: context,
            get: { key in
                if key == "bookName", let book = executionContext.book { return book.name }
                if key == "title", let chapter = executionContext.chapter { return chapter.title }
                return box.get(key)
            },
            put: { box.put($0, $1) },
            result: result,
            executionContext: executionContext,
            currentContext: { [weak context] in
                try executionContext.checkCancellation()
                var current = executionContext
                current.variables = box.values
                current.rssArticle = try self.updatedRSSArticle(
                    context?.objectForKeyedSubscript("rssArticle"), original: executionContext.rssArticle,
                    variables: box.values, variableState: box.rssState
                )
                return current
            },
            applyState: { [weak context] values, updatedArticle in
                box.values = values
                guard let article = updatedArticle else { return }
                box.rssState = article.ruleVariableState
                // Keep the same JS object: scripts may hold aliases to it.
                if let object = context?.objectForKeyedSubscript("rssArticle") {
                    self.setRSSArticleFields(article, on: object)
                }
            }
        )
    }

    private func installCookie(in context: JSContext, source: BookSource?) {
        let object = JSValue(newObjectIn: context)
        let getCookie: @convention(block) (String) -> String = {
            LegadoCookieStore.shared.cookieHeader(for: $0)
        }
        let getKey: @convention(block) (String, String) -> String = {
            LegadoCookieStore.shared.cookie(for: $0, key: $1)
        }
        let setCookie: @convention(block) (String, String?) -> Void = { url, value in
            let text = value ?? ""
            LegadoCookieStore.shared.setScriptCookies(text, for: url)
            if let source, source.enabledCookieJar == true,
               let parsed = URL(string: url)?.scheme != nil ? URL(string: url) : URL(string: "https://\(url)") {
                SourceNetworkPolicy.shared.enqueueScriptCookies(text, sourceID: source.id, url: parsed, isSetCookie: true)
            }
        }
        let removeCookie: @convention(block) (String) -> Void = {
            LegadoCookieStore.shared.removeCookies(for: $0)
        }
        object?.setObject(getCookie, forKeyedSubscript: "getCookie" as NSString)
        object?.setObject(getKey, forKeyedSubscript: "getKey" as NSString)
        object?.setObject(setCookie, forKeyedSubscript: "setCookie" as NSString)
        object?.setObject(setCookie, forKeyedSubscript: "replaceCookie" as NSString)
        object?.setObject(setCookie, forKeyedSubscript: "setWebCookie" as NSString)
        object?.setObject(removeCookie, forKeyedSubscript: "removeCookie" as NSString)
        context.setObject(object, forKeyedSubscript: "cookie" as NSString)
        context.evaluateScript("""
            (function () {
              cookie.cookieToMap = function (header) {
                var map = {};
                String(header || '').split(';').forEach(function (part) {
                  var separator = part.indexOf('=');
                  if (separator <= 0) return;
                  var key = part.slice(0, separator).trim();
                  var value = part.slice(separator + 1).trim();
                  if (value || value === 'null') map[key] = value;
                });
                return map;
              };
              cookie.mapToCookie = function (map) {
                if (!map) return null;
                var values = [];
                for (var key in map) {
                  if (Object.prototype.hasOwnProperty.call(map, key)) {
                    values.push(key + '=' + map[key]);
                  }
                }
                return values.length ? values.join('; ') : null;
              };
            })();
            """)
    }

    private func installCache(in context: JSContext, sourceID: String) {
        let prefix = "jsCache_\(sourceID.utf8.count)_\(sourceID)_"
        let cache = JSValue(newObjectIn: context)
        let get: @convention(block) (String) -> Any = { key in
            PersistentRuntimeCache.shared.get(prefix + key) as Any? ?? NSNull()
        }
        let put: @convention(block) (String, String, Int32) -> Void = { key, value, seconds in
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let deadline = seconds == 0 ? 0 : now + Int64(seconds) * 1_000
            PersistentRuntimeCache.shared.put(prefix + key, value: value, deadline: deadline)
        }
        let delete: @convention(block) (String) -> Void = { key in
            PersistentRuntimeCache.shared.remove(prefix + key)
        }
        let memory = ScriptMemoryValues.shared.values
        let getMemory: @convention(block) (String) -> String? = { memory.object(forKey: (prefix + $0) as NSString) as String? }
        let putMemory: @convention(block) (String, String) -> Void = { key, value in
            memory.setObject(value as NSString, forKey: (prefix + key) as NSString, cost: value.utf8.count)
        }
        let dropMemory: @convention(block) (String) -> Void = { memory.removeObject(forKey: (prefix + $0) as NSString) }
        cache?.setObject(getMemory, forKeyedSubscript: "getFromMemory" as NSString)
        cache?.setObject(putMemory, forKeyedSubscript: "putMemory" as NSString)
        cache?.setObject(dropMemory, forKeyedSubscript: "deleteMemory" as NSString)
        cache?.setObject(get, forKeyedSubscript: "get" as NSString)
        cache?.setObject(put, forKeyedSubscript: "put" as NSString)
        cache?.setObject(delete, forKeyedSubscript: "delete" as NSString)
        context.setObject(cache, forKeyedSubscript: "cache" as NSString)
        context.evaluateScript("cache.getInt = cache.getLong = function(k) { return parseInt(cache.get(k), 10) || 0; };")
    }

    private func installJavaImporterCompatibility(in context: JSContext) {
        let utf8Bytes: @convention(block) (String) -> [Int] = { value in
            Data(value.utf8).map { Int(Int8(bitPattern: $0)) }
        }
        let utf8String: @convention(block) (Any?) -> String = { value in
            String(decoding: Self.byteData(from: value), as: UTF8.self)
        }
        let maximumBytes = maximumResultLength
        let unescapeEntities: @convention(block) (String, Bool) -> String = { value, inAttribute in
            (try? Parser.unescapeEntities(value, inAttribute)) ?? value
        }
        let encodeCharset: @convention(block) (String, String) -> [Int]? = { text, charset in
            guard let encoding = HTTPTextDecoder.encoding(named: charset),
                  let data = text.data(using: encoding) else { return nil }
            return data.map { Int(Int8(bitPattern: $0)) }
        }
        let decodeCharset: @convention(block) (Any?, String) -> String? = { value, charset in
            guard let encoding = HTTPTextDecoder.encoding(named: charset) else { return nil }
            return String(data: Self.byteData(from: value), encoding: encoding)
        }
        let aes: @convention(block) (Int, Any?, Any?, Any?) -> [Int]? = { operation, keyValue, ivValue, dataValue in
            let key = Self.byteData(from: keyValue)
            let ecb = ivValue == nil || ivValue is NSNull
            let iv = Self.byteData(from: ivValue)
            let input = Self.byteData(from: dataValue)
            guard [1, 2].contains(operation), [16, 24, 32].contains(key.count),
                  (ecb || iv.count == kCCBlockSizeAES128), input.count <= maximumBytes else { return nil }
            var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
            let capacity = output.count
            var written = 0
            let status = key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    input.withUnsafeBytes { inputBytes in
                        CCCrypt(operation == 1 ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding | (ecb ? kCCOptionECBMode : 0)),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                inputBytes.baseAddress, input.count, &output, capacity, &written)
                    }
                }
            }
            guard status == kCCSuccess else { return nil }
            return output.prefix(written).map { Int(Int8(bitPattern: $0)) }
        }
        let base64EncodeBytes: @convention(block) (Any?) -> String = { value in
            Self.byteData(from: value).base64EncodedString()
        }
        let base64DecodeBytes: @convention(block) (String) -> [Int] = { value in
            guard let data = Data(base64Encoded: value) else { return [] }
            return data.map { Int(Int8(bitPattern: $0)) }
        }
        let hexEncodeBytes: @convention(block) (Any?) -> String = { value in
            Self.byteData(from: value).map { String(format: "%02X", $0) }.joined()
        }
        let hmacSHA1: @convention(block) (Any?, Any?) -> [Int] = { keyValue, dataValue in
            let key = SymmetricKey(data: Self.byteData(from: keyValue))
            let authentication = HMAC<Insecure.SHA1>.authenticationCode(
                for: Self.byteData(from: dataValue),
                using: key
            )
            return authentication.map { Int(Int8(bitPattern: $0)) }
        }
        let formURLEncode: @convention(block) (String) -> String = { Self.formURLEncode($0) }
        let digest: @convention(block) (String, Any?) -> [Int] = { algorithm, value in
            let data = Self.byteData(from: value)
            let normalized = algorithm.uppercased()
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
            let bytes: [UInt8]
            switch normalized {
            case "MD5": bytes = Array(Insecure.MD5.hash(data: data))
            case "SHA1": bytes = Array(Insecure.SHA1.hash(data: data))
            case "SHA256": bytes = Array(SHA256.hash(data: data))
            case "SHA384": bytes = Array(SHA384.hash(data: data))
            case "SHA512": bytes = Array(SHA512.hash(data: data))
            default: return []
            }
            return bytes.map { Int(Int8(bitPattern: $0)) }
        }
        let randomBytes: @convention(block) (Int) -> [Int] = { count in
            let bounded = max(0, min(count, 65_536))
            return (0..<bounded).map { _ in Int(Int8(bitPattern: UInt8.random(in: 0...255))) }
        }
        var remainingSleepMilliseconds = 5_000.0
        let sleep: @convention(block) (Double) -> Void = { [weak context] milliseconds in
            guard milliseconds > 0 else { return }
            guard !Thread.isMainThread, milliseconds <= remainingSleepMilliseconds else {
                context?.exception = JSValue(newErrorFromMessage: "脚本等待时间超过上限", in: context)
                return
            }
            remainingSleepMilliseconds -= milliseconds
            Thread.sleep(forTimeInterval: milliseconds / 1_000)
        }
        // Generic block cipher for AES / DES / 3DES (ECB and CBC, PKCS5/7 padding).
        let cipher: @convention(block) (String, Int, Any?, Any?, Any?) -> [Int]? = { transformation, operation, keyValue, ivValue, dataValue in
            guard operation == 1 || operation == 2 else { return nil }
            let parts = transformation.uppercased().split(separator: "/").map(String.init)
            let algorithm = parts.first ?? "AES"
            let mode = parts.count > 1 ? parts[1] : "ECB"
            let padding = parts.count > 2 ? parts[2] : "PKCS5PADDING"
            let rawKey = Self.byteData(from: keyValue)
            let rawIV = Self.byteData(from: ivValue)
            let input = Self.byteData(from: dataValue)
            guard input.count <= maximumBytes else { return nil }
            let ccAlgorithm: Int
            let blockSize: Int
            let key: Data
            switch algorithm {
            case "AES":
                guard [16, 24, 32].contains(rawKey.count) else { return nil }
                ccAlgorithm = Int(kCCAlgorithmAES)
                blockSize = Int(kCCBlockSizeAES128)
                key = rawKey
            case "DES":
                ccAlgorithm = Int(kCCAlgorithmDES)
                blockSize = Int(kCCBlockSizeDES)
                key = rawKey.count >= blockSize ? Data(rawKey.prefix(blockSize)) : rawKey + Data(count: blockSize - rawKey.count)
            case "DESEDE", "TRIPLEDES", "3DES":
                ccAlgorithm = Int(kCCAlgorithm3DES)
                blockSize = Int(kCCBlockSize3DES)
                var expanded = rawKey
                if expanded.count == 16 { expanded += expanded.prefix(8) }
                else if expanded.count < 24 { expanded += Data(count: 24 - expanded.count) }
                else if expanded.count > 24 { expanded = Data(expanded.prefix(24)) }
                key = expanded
            default:
                return nil
            }
            var options = padding.contains("NOPADDING") ? CCOptions(0) : CCOptions(kCCOptionPKCS7Padding)
            var iv = Data()
            if mode == "CBC" {
                guard rawIV.count > 0 else { return nil }
                if rawIV.count == blockSize { iv = rawIV }
                else if rawIV.count < blockSize { iv = rawIV + Data(count: blockSize - rawIV.count) }
                else { iv = Data(rawIV.prefix(blockSize)) }
            } else {
                options |= CCOptions(kCCOptionECBMode)
            }
            var output = [UInt8](repeating: 0, count: input.count + blockSize)
            let capacity = output.count
            var written = 0
            let status = key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    input.withUnsafeBytes { inputBytes in
                        CCCrypt(CCOperation(operation == 1 ? kCCEncrypt : kCCDecrypt),
                                CCAlgorithm(ccAlgorithm), options,
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                inputBytes.baseAddress, input.count, &output, capacity, &written)
                    }
                }
            }
            guard status == kCCSuccess else { return nil }
            return output.prefix(written).map { Int(Int8(bitPattern: $0)) }
        }
        let hmac: @convention(block) (String, Any?, Any?) -> [Int]? = { algorithm, keyValue, dataValue in
            let normalized = algorithm.uppercased()
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: " ", with: "")
            let key = SymmetricKey(data: Self.byteData(from: keyValue))
            let data = Self.byteData(from: dataValue)
            let code: [UInt8]
            switch normalized {
            case "HMACSHA1": code = Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
            case "HMACSHA256": code = Array(HMAC<SHA256>.authenticationCode(for: data, using: key))
            case "HMACSHA384": code = Array(HMAC<SHA384>.authenticationCode(for: data, using: key))
            case "HMACSHA512": code = Array(HMAC<SHA512>.authenticationCode(for: data, using: key))
            case "HMACMD5": code = Array(HMAC<Insecure.MD5>.authenticationCode(for: data, using: key))
            default: return nil
            }
            return code.map { Int(Int8(bitPattern: $0)) }
        }
        let t2s: @convention(block) (Any?) -> String = { value in
            guard let value, !(value is NSNull) else { return "" }
            let text = Self.stringify(value)
            guard !text.isEmpty else { return "" }
            let mutable = NSMutableString(string: text)
            if CFStringTransform(mutable, nil, "Traditional-Simplified" as CFString, false) { return mutable as String }
            return text
        }
        let s2t: @convention(block) (Any?) -> String = { value in
            guard let value, !(value is NSNull) else { return "" }
            let text = Self.stringify(value)
            guard !text.isEmpty else { return "" }
            let mutable = NSMutableString(string: text)
            if CFStringTransform(mutable, nil, "Simplified-Traditional" as CFString, false) { return mutable as String }
            return text
        }
        let numberedChapter: @convention(block) (Any?) -> String = { value in
            guard let value, !(value is NSNull) else { return "" }
            return Self.numberedChapter(Self.stringify(value))
        }
        let openURL: @convention(block) (String) -> Void = { value in
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  scheme != "javascript" else { return }
            Task { @MainActor in
                #if canImport(UIKit)
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                #endif
            }
        }
        context.setObject(sleep, forKeyedSubscript: "__legadoSleep" as NSString)
        context.setObject(unescapeEntities, forKeyedSubscript: "__legadoUnescapeEntities" as NSString)
        context.setObject(encodeCharset, forKeyedSubscript: "__legadoEncodeCharset" as NSString)
        context.setObject(decodeCharset, forKeyedSubscript: "__legadoDecodeCharset" as NSString)
        context.setObject(utf8Bytes, forKeyedSubscript: "__legadoUTF8Bytes" as NSString)
        context.setObject(utf8String, forKeyedSubscript: "__legadoUTF8String" as NSString)
        context.setObject(aes, forKeyedSubscript: "__legadoAES" as NSString)
        context.setObject(cipher, forKeyedSubscript: "__legadoCipher" as NSString)
        context.setObject(hmac, forKeyedSubscript: "__legadoHmac" as NSString)
        context.setObject(t2s, forKeyedSubscript: "__legadoT2S" as NSString)
        context.setObject(s2t, forKeyedSubscript: "__legadoS2T" as NSString)
        context.setObject(numberedChapter, forKeyedSubscript: "__legadoToNumChapter" as NSString)
        context.setObject(openURL, forKeyedSubscript: "__legadoOpenURL" as NSString)
        context.setObject(base64EncodeBytes, forKeyedSubscript: "__legadoBase64EncodeBytes" as NSString)
        context.setObject(base64DecodeBytes, forKeyedSubscript: "__legadoBase64DecodeBytes" as NSString)
        context.setObject(hexEncodeBytes, forKeyedSubscript: "__legadoHexEncodeBytes" as NSString)
        context.setObject(hmacSHA1, forKeyedSubscript: "__legadoHmacSHA1" as NSString)
        context.setObject(formURLEncode, forKeyedSubscript: "__legadoFormURLEncode" as NSString)
        context.setObject(digest, forKeyedSubscript: "__legadoDigest" as NSString)
        context.setObject(randomBytes, forKeyedSubscript: "__legadoRandomBytes" as NSString)
        context.evaluateScript(Self.javaImporterBootstrap)
    }

    private func installJavaBlocks(
        in context: JSContext,
        get: @escaping (String) -> String,
        put: @escaping (String, String) -> String,
        result: JSONValue,
        executionContext: RuleExecutionContext,
        currentContext: @escaping () throws -> RuleExecutionContext,
        applyState: @escaping ([String: String], RssArticle?) -> Void
    ) {
        let java = JSValue(newObjectIn: context)
        let getBlock: @convention(block) (String) -> String = { key in get(key) }
        let putBlock: @convention(block) (String, Any?) -> String = { key, value in
            put(key, Self.stringify(value))
        }
        let putVolumeBlock: @convention(block) (Any?) -> String = { value in
            let title = Self.stringify(value)
            var volumes = (try? JSONDecoder().decode([String].self, from: Data(get("__legadoVolumes").utf8))) ?? []
            volumes.append(title)
            if let data = try? JSONEncoder().encode(volumes) {
                _ = put("__legadoVolumes", String(decoding: data, as: UTF8.self))
            }
            return title
        }
        let getRuleBlock: @convention(block) (String, Any?, String, Bool, Bool, Bool) -> [String: Any] = { rule, content, mode, isURL, isFragment, unescape in
            do {
                var current = try currentContext()
                current.isHTMLFragment = isFragment || current.isHTMLFragment
                let input = content.map(JSONValue.bridge) ?? current.content ?? result
                let evaluation = try self.evaluateNestedRule(rule, content: input, mode: mode, executionContext: current)
                let value = self.nestedRuleValue(evaluation, rule: rule, mode: mode, isURL: isURL, unescape: unescape, context: current)
                applyState(evaluation.variables, evaluation.rssArticle)
                return ["value": value.foundationObject]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
        let dom = HTMLRuleEvaluator.ScriptDOM(baseURL: executionContext.baseURL, outputLimit: maximumResultLength)
        let readElements: @convention(block) (String, Any?, String) -> [String: Any] = { method, input, argument in
            guard let markup = input as? [String] else { return ["error": "HTML 元素类型不正确"] }
            do {
                try executionContext.checkCancellation()
                let value = try dom.read(method, from: markup, argument: argument)
                try executionContext.checkCancellation()
                return ["value": value]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
        let md5Block: @convention(block) (String) -> String = { value in
            Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let base64Encode: @convention(block) (String) -> String = { Data($0.utf8).base64EncodedString() }
        let base64Decode: @convention(block) (String) -> String = {
            Data(base64Encoded: $0).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let base64DecodeToByteArray: @convention(block) (String) -> [Int] = {
            guard let data = Data(base64Encoded: $0) else { return [] }
            return data.map { Int(Int8(bitPattern: $0)) }
        }
        let strToBytes: @convention(block) (String) -> [Int] = {
            Array($0.utf8).map { Int(Int8(bitPattern: $0)) }
        }
        let bytesToStr: @convention(block) (Any?) -> String = { value in
            guard let values = value as? [Any] else { return "" }
            let bytes = values.compactMap { item -> UInt8? in
                if let number = item as? NSNumber { return UInt8(truncatingIfNeeded: number.intValue) }
                if let number = Int(Self.stringify(item)) { return UInt8(truncatingIfNeeded: number) }
                return nil
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        let hexDecodeToByteArray: @convention(block) (String) -> [Int] = { value in
            Self.hexBytes(value).map { Int(Int8(bitPattern: $0)) }
        }
        let hexDecodeToString: @convention(block) (String) -> String = { value in
            String(decoding: Self.hexBytes(value), as: UTF8.self)
        }
        let hexEncodeToString: @convention(block) (String) -> String = { value in
            Data(value.utf8).map { String(format: "%02x", $0) }.joined()
        }
        let timeFormatUTC: @convention(block) (Double, String, Int) -> String = { milliseconds, format, offset in
            let formatter = DateFormatter()
            formatter.locale = Locale.current
            formatter.timeZone = TimeZone(secondsFromGMT: offset / 1_000)
            formatter.dateFormat = format
            return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1_000))
        }
        let timeFormat: @convention(block) (Double) -> String = { milliseconds in
            let formatter = DateFormatter()
            formatter.locale = Locale.current
            formatter.dateFormat = "yyyy/MM/dd HH:mm"
            return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1_000))
        }
        let randomUUID: @convention(block) () -> String = { UUID().uuidString }
        let deviceID: @convention(block) () -> String = {
            let key = "ios.installation.identifier"
            let stored = BookSourceRuntimeStore.shared.get(sourceID: "__app__", key: key)
            if !stored.isEmpty { return stored }
            let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            BookSourceRuntimeStore.shared.put(sourceID: "__app__", key: key, value: value)
            return value
        }
        let getTag: @convention(block) () -> String = { executionContext.source?.id ?? "" }
        let logValue: @convention(block) (Any?) -> Any? = { value in
            DiagnosticLog.shared.record(category: "JS", message: String(describing: value ?? "null"))
            return value
        }
        context.setObject(logValue, forKeyedSubscript: "__legadoLog" as NSString)
        context.evaluateScript("var console = { log: function() { __legadoLog(Array.prototype.join.call(arguments, ' ')); }, warn: function() { __legadoLog(Array.prototype.join.call(arguments, ' ')); }, error: function() { __legadoLog(Array.prototype.join.call(arguments, ' ')); } };")
        let urlEncode: @convention(block) (String) -> String = {
            Self.formURLEncode($0)
        }
        let getCookieHeader: @convention(block) (String) -> String = {
            LegadoCookieStore.shared.cookieHeader(for: $0)
        }
        let getCookieValue: @convention(block) (String, String) -> String = {
            LegadoCookieStore.shared.cookie(for: $0, key: $1)
        }
        let setCookie: @convention(block) (String, String) -> Void = { url, value in
            LegadoCookieStore.shared.setScriptCookies(value, for: url)
            if let source = executionContext.source, source.enabledCookieJar == true,
               let parsed = URL(string: url)?.scheme != nil ? URL(string: url) : URL(string: "https://\(url)") {
                SourceNetworkPolicy.shared.enqueueScriptCookies(value, sourceID: source.id, url: parsed, isSetCookie: true)
            }
        }
        let ajax: @convention(block) (Any?, Any?) -> String = { value, timeoutValue in
            let rawURL = Self.firstURL(value)
            do {
                let response = try self.loadJavaScriptRequest(
                    rawURL,
                    extraHeaders: [:],
                    timeoutValue: timeoutValue,
                    executionContext: try currentContext()
                )
                applyState(response.requestVariables, response.rssArticle)
                return response.decodedText
            } catch {
                return error.localizedDescription
            }
        }
        let ajaxAll: @convention(block) (Any?, Any?) -> [[String: Any]] = { value, _ in
            let urls: [String]
            if let values = value as? [Any] {
                urls = values.map(Self.stringify)
            } else {
                urls = [Self.stringify(value)]
            }
            return urls.map { rawURL in
                do {
                    let response = try self.loadJavaScriptRequest(
                        rawURL,
                        extraHeaders: [:],
                        timeoutValue: nil,
                        executionContext: try currentContext()
                    )
                    applyState(response.requestVariables, response.rssArticle)
                    return [
                        "url": response.finalURL.absoluteString,
                        "body": response.decodedText,
                        "code": response.statusCode,
                        "headers": response.headers
                    ]
                } catch {
                    return [
                        "url": rawURL,
                        "body": error.localizedDescription,
                        "code": 0,
                        "headers": [:]
                    ]
                }
            }
        }
        let directRequest: @convention(block) (String, String, Any?, Any?, Any?) -> [String: Any] = {
            method, rawURL, body, headers, timeout in
            do {
                let response = try self.loadDirectJavaScriptRequest(
                    method: method,
                    rawURL: rawURL,
                    body: body.map { Self.stringify($0) },
                    headers: Self.headerMap(headers),
                    timeoutValue: timeout,
                    executionContext: try currentContext()
                )
                return [
                    "urlText": response.finalURL.absoluteString,
                    "bodyText": response.decodedText,
                    "code": response.statusCode,
                    "headers": response.headers
                ]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
        let connect: @convention(block) (Any?, Any?, Any?) -> [String: Any] = { value, headerValue, timeoutValue in
            let rawURL = Self.firstURL(value)
            do {
                let response = try self.loadJavaScriptRequest(
                    rawURL,
                    extraHeaders: Self.headerMap(headerValue),
                    timeoutValue: timeoutValue,
                    executionContext: try currentContext()
                )
                applyState(response.requestVariables, response.rssArticle)
                return [
                    "url": response.finalURL.absoluteString,
                    "body": response.decodedText,
                    "code": response.statusCode,
                    "message": HTTPURLResponse.localizedString(forStatusCode: response.statusCode),
                    "headers": response.headers,
                    "successful": (200 ... 299).contains(response.statusCode),
                    "callTime": 0
                ]
            } catch {
                return [
                    "url": rawURL,
                    "body": error.localizedDescription,
                    "code": 0,
                    "message": error.localizedDescription,
                    "headers": [:],
                    "successful": false,
                    "callTime": 0
                ]
            }
        }
        java?.setObject(getBlock, forKeyedSubscript: "get" as NSString)
        java?.setObject(putBlock, forKeyedSubscript: "put" as NSString)
        java?.setObject(putVolumeBlock, forKeyedSubscript: "putVolume" as NSString)
        java?.setObject(getRuleBlock, forKeyedSubscript: "__getRule" as NSString)
        java?.setObject(readElements, forKeyedSubscript: "__readElements" as NSString)
        java?.setObject(md5Block, forKeyedSubscript: "md5Encode" as NSString)
        java?.setObject(base64Encode, forKeyedSubscript: "base64Encode" as NSString)
        java?.setObject(base64Decode, forKeyedSubscript: "base64Decode" as NSString)
        java?.setObject(base64DecodeToByteArray, forKeyedSubscript: "base64DecodeToByteArray" as NSString)
        java?.setObject(strToBytes, forKeyedSubscript: "strToBytes" as NSString)
        java?.setObject(bytesToStr, forKeyedSubscript: "bytesToStr" as NSString)
        java?.setObject(hexDecodeToByteArray, forKeyedSubscript: "hexDecodeToByteArray" as NSString)
        java?.setObject(hexDecodeToString, forKeyedSubscript: "hexDecodeToString" as NSString)
        java?.setObject(hexEncodeToString, forKeyedSubscript: "hexEncodeToString" as NSString)
        java?.setObject(timeFormatUTC, forKeyedSubscript: "timeFormatUTC" as NSString)
        java?.setObject(timeFormat, forKeyedSubscript: "timeFormat" as NSString)
        java?.setObject(randomUUID, forKeyedSubscript: "randomUUID" as NSString)
        java?.setObject(deviceID, forKeyedSubscript: "androidId" as NSString)
        java?.setObject(getTag, forKeyedSubscript: "getTag" as NSString)
        java?.setObject(logValue, forKeyedSubscript: "log" as NSString)
        java?.setObject(logValue, forKeyedSubscript: "logType" as NSString)
        java?.setObject(logValue, forKeyedSubscript: "toast" as NSString)
        java?.setObject(logValue, forKeyedSubscript: "longToast" as NSString)
        java?.setObject(urlEncode, forKeyedSubscript: "encodeURI" as NSString)
        // Android exposes `java.htmlFormat` to pretty-print HTML. Rules mostly use
        // it to coerce `result` into a string; keep the text unchanged so regexes
        // written against the raw markup keep matching.
        let htmlFormat: @convention(block) (Any?) -> String = { value in
            guard let value, !(value is NSNull) else { return "" }
            return Self.stringify(value)
        }
        java?.setObject(htmlFormat, forKeyedSubscript: "htmlFormat" as NSString)
        java?.setObject(getCookieHeader, forKeyedSubscript: "getCookieHeader" as NSString)
        java?.setObject(getCookieValue, forKeyedSubscript: "__getCookieValue" as NSString)
        java?.setObject(setCookie, forKeyedSubscript: "setCookie" as NSString)
        java?.setObject(ajax, forKeyedSubscript: "ajax" as NSString)
        java?.setObject(ajaxAll, forKeyedSubscript: "ajaxAll" as NSString)
        java?.setObject(connect, forKeyedSubscript: "connect" as NSString)
        java?.setObject(directRequest, forKeyedSubscript: "__directRequest" as NSString)
        let webViewBlock: @convention(block) (Any?, Any?, Any?, Any?) -> String = { htmlValue, urlValue, jsValue, regexValue in
            do {
                let current = try currentContext()
                let htmlText = (htmlValue == nil || htmlValue is NSNull) ? nil : Self.stringify(htmlValue)
                let urlText = (urlValue == nil || urlValue is NSNull) ? "" : Self.stringify(urlValue)
                let jsText = (jsValue == nil || jsValue is NSNull) ? nil : Self.stringify(jsValue)
                let regexText = (regexValue == nil || regexValue is NSNull) ? nil : Self.stringify(regexValue)
                return try self.loadJavaScriptWebViewScript(
                    html: htmlText,
                    rawURL: urlText,
                    js: jsText,
                    sourceRegex: regexText,
                    executionContext: current
                )
            } catch {
                return error.localizedDescription
            }
        }
        java?.setObject(webViewBlock, forKeyedSubscript: "__webView" as NSString)
        if let explore = executionContext.explore, explore.mode == .action {
            let message: @convention(block) (String) -> Void = { explore.showMessage($0) }
            let refresh: @convention(block) () -> Void = { explore.refresh() }
            java?.setObject(message, forKeyedSubscript: "toast" as NSString)
            java?.setObject(message, forKeyedSubscript: "longToast" as NSString)
            java?.setObject(refresh, forKeyedSubscript: "refreshExplore" as NSString)
        } else if let interaction {
            let browse: @convention(block) (String, String, Bool) -> [String: String] = { address, title, waits in
                interaction.browse(address, title: title, waitsForDismissal: waits)
            }
            let verifyCode: @convention(block) (String) -> String = { imageURL in
                interaction.requestVerificationCode(imageURL)
            }
            let message: @convention(block) (String) -> Void = { interaction.showMessage($0) }
            let refresh: @convention(block) () -> Void = { interaction.refreshDiscovery() }
            java?.setObject(browse, forKeyedSubscript: "__browse" as NSString)
            java?.setObject(verifyCode, forKeyedSubscript: "__verifyCode" as NSString)
            java?.setObject(message, forKeyedSubscript: "toast" as NSString)
            java?.setObject(message, forKeyedSubscript: "longToast" as NSString)
            java?.setObject(refresh, forKeyedSubscript: "refreshExplore" as NSString)
        }
        context.setObject(java, forKeyedSubscript: "java" as NSString)
        context.evaluateScript("""
            (function () {
              var getVariable = java.get;
              function responseOf(raw) {
                if (raw.error) throw new Error(raw.error);
                return {
                  statusCode: function () { return raw.code; },
                  body: function () { return raw.bodyText; },
                  header: function (name) {
                    var wanted = String(name).toLowerCase();
                    for (var key in raw.headers) if (key.toLowerCase() === wanted) return raw.headers[key];
                    return null;
                  },
                  headers: function () { return raw.headers; },
                  url: function () { return { toString: function () { return raw.urlText; } }; }
                };
              }
              function headerValuesOf(rawHeaders, name) {
                var wanted = String(name).toLowerCase(), values = [];
                for (var key in rawHeaders) {
                  if (String(key).toLowerCase() !== wanted) continue;
                  var value = rawHeaders[key];
                  if (Array.isArray(value)) {
                    for (var i = 0; i < value.length; i++) values.push(String(value[i]));
                  } else if (value != null) {
                    values.push(String(value));
                  }
                }
                return values;
              }
              function ajaxResponseOf(raw, detailed) {
                raw = raw || {};
                var response = {
                  statusCode: function () { return Number(raw.code) || 0; },
                  code: function () { return Number(raw.code) || 0; },
                  message: function () { return String(raw.message == null ? '' : raw.message); },
                  body: function () { return String(raw.body == null ? '' : raw.body); },
                  text: function () { return String(raw.body == null ? '' : raw.body); },
                  url: function () {
                    var value = raw.urlText == null ? raw.url : raw.urlText;
                    return String(value == null ? '' : value);
                  },
                  header: function (name) {
                    var values = headerValuesOf(raw.headers, name);
                    return values.length ? values[0] : null;
                  },
                  headers: function (name) {
                    if (name == null) return raw.headers || {};
                    return headerValuesOf(raw.headers, name);
                  },
                  successful: function () {
                    var status = Number(raw.code) || 0;
                    return status >= 200 && status < 300;
                  },
                  callTime: function () { return Number(raw.callTime) || 0; }
                };
                if (detailed) {
                  response.raw = function () {
                    return {
                      code: function () { return Number(raw.code) || 0; },
                      message: function () { return String(raw.message == null ? '' : raw.message); },
                      header: function (name) { return response.header(name); },
                      headers: function (name) {
                        return name == null ? (raw.headers || {}) : headerValuesOf(raw.headers, name);
                      },
                      request: function () {
                        return { url: function () { return response.url(); } };
                      },
                      body: function () {
                        return {
                          string: function () { return response.body(); },
                          bytes: function () { return __legadoUTF8Bytes(response.body()); },
                          close: function () {}
                        };
                      },
                      close: function () {}
                    };
                  };
                }
                return response;
              }
              if (typeof java.connect === 'function') {
                var legadoNativeConnect = java.connect;
                java.connect = function (url, headers, timeout) {
                  return ajaxResponseOf(legadoNativeConnect(url, headers, timeout), true);
                };
              }
              if (typeof java.ajaxAll === 'function') {
                var legadoNativeAjaxAll = java.ajaxAll;
                java.ajaxAll = function (urls, timeout) {
                  var list = legadoNativeAjaxAll(urls, timeout);
                  if (!Array.isArray(list)) return list;
                  return list.map(function (raw) { return ajaxResponseOf(raw, false); });
                };
              }
              if (typeof globalThis !== 'undefined' && typeof globalThis.XMLHttpRequest === 'undefined') {
                globalThis.XMLHttpRequest = function XMLHttpRequest() {
                  var xhr = this;
                  var method = 'GET', address = '', headers = {}, responseHeaders = {};
                  xhr.readyState = 0;
                  xhr.status = 0;
                  xhr.statusText = '';
                  xhr.responseText = '';
                  xhr.response = '';
                  xhr.onreadystatechange = null;
                  xhr.onload = null;
                  xhr.onerror = null;
                  xhr.open = function (verb, url) {
                    method = String(verb || 'GET').toUpperCase();
                    address = String(url || '');
                    xhr.readyState = 1;
                  };
                  xhr.setRequestHeader = function (name, value) { headers[String(name)] = String(value); };
                  xhr.getResponseHeader = function (name) {
                    var values = headerValuesOf(responseHeaders, name);
                    return values.length ? values[0] : null;
                  };
                  xhr.getAllResponseHeaders = function () {
                    var lines = [];
                    for (var key in responseHeaders) lines.push(key + ': ' + responseHeaders[key]);
                    return lines.join('\\r\\n');
                  };
                  xhr.send = function (body) {
                    var raw = java.__directRequest(method, address, body == null ? null : String(body), headers, 30000) || {};
                    if (raw.error) {
                      xhr.readyState = 4;
                      xhr.status = 0;
                      if (typeof xhr.onerror === 'function') xhr.onerror();
                      throw new Error(String(raw.error));
                    }
                    xhr.status = Number(raw.code) || 0;
                    xhr.statusText = xhr.status === 200 ? 'OK' : '';
                    xhr.responseText = String(raw.bodyText == null ? '' : raw.bodyText);
                    xhr.response = xhr.responseText;
                    responseHeaders = raw.headers || {};
                    xhr.readyState = 4;
                    if (typeof xhr.onreadystatechange === 'function') xhr.onreadystatechange();
                    if (typeof xhr.onload === 'function') xhr.onload();
                  };
                  xhr.abort = function () {};
                };
              }
              if (java.__browse) {
                java.startBrowser = function (url, title) { java.__browse(String(url), String(title || ''), false); };
                java.startBrowserAwait = function (url, title) {
                  var page = java.__browse(String(url), String(title || ''), true);
                  return responseOf({code: Number(page.status || 0), bodyText: page.body || '',
                                     urlText: page.url || '', headers: JSON.parse(page.headers || '{}')});
                };
              }
              if (java.__verifyCode) {
                java.getVerificationCode = function (imageUrl) {
                  return String(java.__verifyCode(String(imageUrl == null ? '' : imageUrl)) || '');
                };
              }
              java.webView = function (html, url, js) {
                return java.__webView(html == null ? null : String(html), url == null ? '' : String(url), js == null ? null : String(js), null);
              };
              java.webViewGetSource = function (html, url, js, sourceRegex) {
                return java.__webView(html == null ? null : String(html), url == null ? '' : String(url), js == null ? null : String(js), sourceRegex == null ? null : String(sourceRegex));
              };
              java.webViewGetOverrideUrl = function (html, url, js, overrideUrlRegex) {
                return java.__webView(html == null ? null : String(html), url == null ? '' : String(url), js == null ? null : String(js), overrideUrlRegex == null ? null : String(overrideUrlRegex));
              };
              java.deviceID = java.androidId;
              java.get = function (url, headers, timeout) {
                var target = String(url);
                var networkURL = /^(https?:|data:)/i.test(target) || target[0] === '/' ||
                  target.indexOf('./') === 0 || target.indexOf('../') === 0;
                if (arguments.length === 1 && !networkURL) {
                  return getVariable(target);
                }
                return responseOf(java.__directRequest('GET', target, null, headers || {}, timeout));
              };
              var nestedContent;
              java.setContent = function (value) { nestedContent = value; };
              function extractRule(rule, content, mode, isUrl, unescape) {
                var input = content == null ? (nestedContent === undefined ? src : nestedContent) : content;
                var fragment = (content != null || nestedContent !== undefined) && isMarkup(input);
                var response = java.__getRule(String(rule == null ? '' : rule), input,
                  mode, Boolean(isUrl), Boolean(fragment), unescape !== false);
                if (response.error) throw new Error(response.error);
                return response.value;
              }
              function listOf(values) {
                if (!Array.isArray(values)) return values;
                if (values.__legadoList) return values;
                Object.defineProperties(values, {
                  __legadoList: {value: true},
                  get: {value: function (index) { return this[index]; }},
                  size: {value: function () { return this.length; }},
                  first: {value: function () { return this.length ? this[0] : null; }},
                  last: {value: function () { return this.length ? this[this.length - 1] : null; }},
                  isEmpty: {value: function () { return this.length === 0; }},
                  toArray: {value: function () { return this.slice(); }}
                });
                return values;
              }
              \(Self.scriptDOMBootstrap)
              java.getString = function (rule, content, isUrl) {
                if (arguments.length === 2 && typeof content === 'boolean') return extractRule(rule, null, 'string', false, content);
                return extractRule(rule, content, 'string', isUrl);
              };
              java.getStringList = function (rule, content, isUrl) { return listOf(extractRule(rule, content, 'strings', isUrl)); };
              java.getElement = function (rule, content) { return elementOf(extractRule(rule, content, 'element', false)); };
              java.getElements = function (rule, content) { return elementOf(extractRule(rule, content, 'elements', false)); };
              java.head = function (url, headers, timeout) {
                return responseOf(java.__directRequest('HEAD', String(url), null, headers || {}, timeout));
              };
              java.post = function (url, body, headers, timeout) {
                return responseOf(java.__directRequest('POST', String(url), body, headers || {}, timeout));
              };
              java.getCookie = function (tag, key) {
                return arguments.length < 2 || key == null
                  ? java.getCookieHeader(String(tag))
                  : java.__getCookieValue(String(tag), String(key));
              };
              java.getSource = function () { return typeof source === 'undefined' ? null : source; };
              java.getWebViewUA = function () { return '\(LegadoURLBuilder.defaultUserAgent)'; };
              java.getHeaderMap = function () {
                var map = typeof source === 'undefined' ? {} : source.getHeaderMap(true);
                map.put = function (key, value) { map[String(key)] = String(value); return value; };
                map.putAll = function (other) { for (var key in other) if (typeof other[key] !== 'function') map[key] = other[key]; };
                return map;
              };
              java.ajaxTestAll = function (urls, timeout) {
                return java.ajaxAll(urls, timeout).map(function (response) {
                  var status = typeof response.statusCode === 'function' ? response.statusCode() : 0;
                  response.callTime = function () { return status >= 200 && status < 300 ? 0 : -1; };
                  return response;
                });
              };
              java.clearTtsCache = function () { return true; };
            })();
            """)
    }

    private func loadDirectJavaScriptRequest(
        method: String,
        rawURL: String,
        body: String?,
        headers: [String: String],
        timeoutValue: Any?,
        executionContext: RuleExecutionContext
    ) throws -> HTTPResponse {
        let baseText = executionContext.baseURL.isEmpty
            ? executionContext.source?.bookSourceUrl ?? ""
            : executionContext.baseURL
        let baseURL = URL(string: baseText)
        guard let url = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw RuleEngineError.invalidInput(rule: rawURL, expected: "java.get/head/post URL")
        }
        let baseTimeout = min(max((Self.number(timeoutValue) ?? 30_000) / 1_000, 1), 180)
        let timeout = executionContext.requestTimeout.map { min(baseTimeout, max($0, 1)) } ?? baseTimeout
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method.uppercased()
        request.httpShouldHandleCookies = executionContext.source?.enabledCookieJar == true
        var requestHeaders = try executionContext.source.map {
            try BookSourceHeaderResolver().resolve(
                $0,
                cancellation: executionContext.cancellation,
                requestTimeout: executionContext.requestTimeout,
                maximumResponseBytes: executionContext.maximumResponseBytes,
                explore: executionContext.explore
            )
        } ?? [:]
        requestHeaders.merge(headers) { _, explicit in explicit }
        if !requestHeaders.keys.contains(where: { $0.caseInsensitiveCompare("User-Agent") == .orderedSame }) {
            requestHeaders["User-Agent"] = ApplicationSettingsStore.shared.settings.effectiveUserAgent
        }
        requestHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        if method.caseInsensitiveCompare("POST") == .orderedSame {
            request.httpBody = Data((body ?? "").utf8)
        }
        if executionContext.source?.enabledCookieJar == true {
            let stored = LegadoCookieStore.shared.cookieHeader(for: url.absoluteString)
            let explicit = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let merged = Self.mergeCookieHeaders(stored, explicit)
            if !merged.isEmpty { request.setValue(merged, forHTTPHeaderField: "Cookie") }
        }
        if let maxBytes = executionContext.maximumResponseBytes {
            let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
            URLProtocol.setProperty(maxBytes, forKey: LegadoHTTPRequestProperty.maximumResponseBytes, in: mutable)
            request = mutable as URLRequest
        }
        let response: HTTPResponse
        if let syncLoader = networkLoader as? SynchronousJavaScriptNetworkLoader {
            response = try syncLoader.load(request, followRedirects: false, cancellation: executionContext.cancellation)
        } else if let redirectLoader = networkLoader as? any JavaScriptRedirectNetworkLoading {
            response = try redirectLoader.load(request, followRedirects: false)
        } else {
            response = try networkLoader.load(request)
        }
        if let cookie = response.headers.first(where: { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame })?.value {
            LegadoCookieStore.shared.setCookie(cookie, for: response.finalURL.absoluteString)
            if let sourceID = executionContext.source?.id, executionContext.source?.enabledCookieJar == true {
                SourceNetworkPolicy.shared.enqueueScriptCookies(cookie, sourceID: sourceID, url: response.finalURL, isSetCookie: true)
            }
        }
        return response
    }

    private func loadJavaScriptRequest(
        _ rawURL: String,
        extraHeaders: [String: String],
        timeoutValue: Any?,
        executionContext: RuleExecutionContext
    ) throws -> HTTPResponse {
        try executionContext.checkCancellation()
        guard !rawURL.isEmpty else {
            throw RuleEngineError.invalidInput(rule: rawURL, expected: "java.ajax/connect URL")
        }
        let source = executionContext.source
        var headers = try source.map {
            try BookSourceHeaderResolver().resolve(
                $0,
                cancellation: executionContext.cancellation,
                requestTimeout: executionContext.requestTimeout,
                maximumResponseBytes: executionContext.maximumResponseBytes,
                explore: executionContext.explore
            )
        } ?? [:]
        headers.merge(extraHeaders) { _, extra in extra }
        let base = URL(string: executionContext.baseURL.isEmpty ? source?.bookSourceUrl ?? "" : executionContext.baseURL)
        var requestBuilder = urlBuilder
        requestBuilder.rssVariableStore = rssVariableStore
        var requestContext = URLTemplateContext(
            key: executionContext.key, page: executionContext.page, variables: executionContext.variables,
            source: source, book: executionContext.book, chapter: executionContext.chapter, rssArticle: executionContext.rssArticle
        )
        requestContext.cancellation = executionContext.cancellation
        requestContext.explore = executionContext.explore
        requestContext.nestedRuleDepth = executionContext.nestedRuleDepth
        requestContext.requestTimeout = executionContext.requestTimeout
        requestContext.maximumResponseBytes = executionContext.maximumResponseBytes
        var prepared = try requestBuilder.prepare(rawURL, context: requestContext, baseURL: base, defaultHeaders: headers)
        if let maxBytes = executionContext.maximumResponseBytes {
            prepared.maximumResponseBytes = prepared.maximumResponseBytes.map { min($0, maxBytes) } ?? maxBytes
        }
        let milliseconds = Self.number(timeoutValue)
        let defaultTimeout = executionContext.requestTimeout
            ?? min(max(Double(source?.respondTime ?? 30_000) / 1_000, 5), 180)
        let rawTimeout = milliseconds.map { min(max($0 / 1_000, 1), 180) } ?? defaultTimeout
        let timeout = executionContext.requestTimeout.map { min(rawTimeout, max($0, 1)) } ?? rawTimeout
        if prepared.useWebView {
            var response = try executeWebViewSynchronously(prepared, timeout: timeout, executionContext: executionContext)
            response.requestVariables = prepared.variables
            response.rssArticle = prepared.rssArticle
            return response
        }
        var request = prepared.urlRequest(timeout: timeout, handleCookies: source?.enabledCookieJar == true)
        if source?.enabledCookieJar == true {
            let stored = LegadoCookieStore.shared.cookieHeader(for: prepared.url.absoluteString)
            let explicit = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let merged = Self.mergeCookieHeaders(stored, explicit)
            if !merged.isEmpty { request.setValue(merged, forHTTPHeaderField: "Cookie") }
        }
        let attempts = prepared.retry + 1
        var lastError: Error = HTTPClientError.nonHTTPResponse
        for attempt in 0..<attempts {
            try executionContext.checkCancellation()
            do {
                var response: HTTPResponse
                if let syncLoader = networkLoader as? SynchronousJavaScriptNetworkLoader {
                    response = try syncLoader.load(request, followRedirects: true, cancellation: executionContext.cancellation)
                } else {
                    response = try networkLoader.load(request)
                }
                try executionContext.checkCancellation()
                response.requestedCharset = prepared.charset
                response.requestVariables = prepared.variables
                response.rssArticle = prepared.rssArticle
                if let cookie = response.headers.first(where: { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame })?.value {
                    LegadoCookieStore.shared.setCookie(cookie, for: response.finalURL.absoluteString)
                    if let sourceID = executionContext.source?.id, executionContext.source?.enabledCookieJar == true {
                        SourceNetworkPolicy.shared.enqueueScriptCookies(cookie, sourceID: sourceID, url: response.finalURL, isSetCookie: true)
                    }
                }
                guard (200 ... 299).contains(response.statusCode) else {
                    throw HTTPClientError.statusResponse(response)
                }
                if prepared.responseType != nil {
                    response.data = Data(response.data.map { String(format: "%02x", $0) }.joined().utf8)
                    response.requestedCharset = "utf-8"
                } else if let bodyScript = prepared.bodyJavaScript {
                    var bodyContext = executionContext
                    bodyContext.variables = prepared.variables
                    bodyContext.baseURL = response.finalURL.absoluteString
                    bodyContext.rssArticle = prepared.rssArticle
                    let transformed = try JavaScriptRuleEvaluator(
                        maximumScriptLength: maximumScriptLength,
                        maximumLibraryLength: maximumLibraryLength,
                        maximumResultLength: maximumResultLength,
                        networkLoader: networkLoader,
                        urlBuilder: requestBuilder,
                        rssVariableStore: rssVariableStore
                    ).evaluate(
                        script: bodyScript,
                        result: .string(response.decodedText),
                        executionContext: bodyContext
                    )
                    response.data = Data(transformed.value.stringValue.utf8)
                    response.requestedCharset = "utf-8"
                    response.requestVariables = transformed.variables
                    response.rssArticle = transformed.rssArticle
                }
                return response
            } catch {
                lastError = error
                guard case HTTPClientError.statusResponse = error, attempt + 1 < attempts else {
                    throw error
                }
            }
        }
        throw lastError
    }

    private func loadJavaScriptWebViewScript(
        html: String?,
        rawURL: String,
        js: String?,
        sourceRegex: String?,
        executionContext: RuleExecutionContext
    ) throws -> String {
        try executionContext.checkCancellation()
        let source = executionContext.source
        let baseText = executionContext.baseURL.isEmpty ? (source?.bookSourceUrl ?? "") : executionContext.baseURL
        let baseURL = URL(string: baseText)
        let targetText = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL: URL
        if targetText.isEmpty {
            resolvedURL = baseURL ?? URL(string: "about:blank")!
        } else if let prepared = try? { () -> PreparedRequest in
            let defaultHeaders = try source.map {
                try BookSourceHeaderResolver().resolve(
                    $0,
                    cancellation: executionContext.cancellation,
                    requestTimeout: executionContext.requestTimeout,
                    maximumResponseBytes: executionContext.maximumResponseBytes,
                    explore: executionContext.explore
                )
            } ?? [:]
            var templateContext = URLTemplateContext(
                key: executionContext.key, page: executionContext.page, variables: executionContext.variables,
                source: source, book: executionContext.book, chapter: executionContext.chapter, rssArticle: executionContext.rssArticle
            )
            templateContext.cancellation = executionContext.cancellation
            templateContext.explore = executionContext.explore
            templateContext.nestedRuleDepth = executionContext.nestedRuleDepth
            templateContext.requestTimeout = executionContext.requestTimeout
            templateContext.maximumResponseBytes = executionContext.maximumResponseBytes
            return try urlBuilder.prepare(
                targetText,
                context: templateContext,
                baseURL: baseURL,
                defaultHeaders: defaultHeaders
            )
        }() {
            var req = prepared
            req.useWebView = true
            if let html, !html.isEmpty { req.webViewHTML = html }
            if let js, !js.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { req.webJavaScript = js }
            if let sourceRegex, !sourceRegex.isEmpty { req.sourceRegex = sourceRegex }
            let timeout = executionContext.requestTimeout
                ?? min(max(Double(source?.respondTime ?? 30_000) / 1_000, 5), 180)
            let response = try executeWebViewSynchronously(req, timeout: timeout, executionContext: executionContext)
            return response.decodedText
        } else if let direct = URL(string: targetText, relativeTo: baseURL)?.absoluteURL {
            resolvedURL = direct
        } else {
            throw RuleEngineError.invalidInput(rule: rawURL, expected: "java.webView URL")
        }
        var headers = try source.map {
            try BookSourceHeaderResolver().resolve(
                $0,
                cancellation: executionContext.cancellation,
                requestTimeout: executionContext.requestTimeout,
                maximumResponseBytes: executionContext.maximumResponseBytes,
                explore: executionContext.explore
            )
        } ?? [:]
        if source?.enabledCookieJar == true {
            let stored = LegadoCookieStore.shared.cookieHeader(for: resolvedURL.absoluteString)
            let existing = headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value ?? ""
            let merged = Self.mergeCookieHeaders(stored, existing)
            if !merged.isEmpty { headers["Cookie"] = merged }
        }
        let prepared = PreparedRequest(
            ruleURL: targetText,
            url: resolvedURL,
            method: .get,
            headers: headers,
            body: nil,
            charset: nil,
            retry: 0,
            useWebView: true,
            webJavaScript: js?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? js : nil,
            bodyJavaScript: nil,
            webViewDelayMilliseconds: 0,
            sourceRegex: sourceRegex?.isEmpty == false ? sourceRegex : nil,
            webViewHTML: html
        )
        let timeout = executionContext.requestTimeout
            ?? min(max(Double(source?.respondTime ?? 30_000) / 1_000, 5), 180)
        let response = try executeWebViewSynchronously(prepared, timeout: timeout, executionContext: executionContext)
        return response.decodedText
    }

    private func executeWebViewSynchronously(
        _ prepared: PreparedRequest,
        timeout: TimeInterval,
        executionContext: RuleExecutionContext
    ) throws -> HTTPResponse {
        try executionContext.checkCancellation()
        guard !Thread.isMainThread,
              let executor = SourceWebViewExecutorRegistry.shared.executor() else {
            throw RuleEngineError.unsupportedRule(rule: prepared.ruleURL, feature: "JS 内 WKWebView 请求")
        }
        let source = executionContext.source ?? BookSource(bookSourceUrl: prepared.url.absoluteString, bookSourceName: "")
        let signal = BlockingRequestSignal<HTTPResponse>()
        let task = Task.detached(priority: Task.currentPriority) {
            let result: Result<HTTPResponse, Error>
            do {
                let response = try await SourceNetworkPolicy.shared.execute(
                    prepared,
                    source: source,
                    transport: URLSessionHTTPTransport.shared,
                    timeout: timeout,
                    webViewExecutor: executor
                )
                result = .success(response)
            } catch {
                result = .failure(error)
            }
            signal.complete(result)
        }
        let cancelToken = executionContext.cancellation?.addHandler {
            task.cancel()
            signal.complete(.failure(CancellationError()))
        }
        defer { if let cancelToken { executionContext.cancellation?.removeHandler(cancelToken) } }
        let boundedTimeout = min(max(timeout, 3), 180)
        guard signal.wait(timeout: boundedTimeout + 2) else {
            task.cancel()
            throw URLError(.timedOut)
        }
        return try signal.result().get()
    }

    private func exploreValues(_ input: Any?, script: String) throws -> [String: String] {
        let map = JSONValue.bridge(input)
        guard case .object(let values) = map else {
            throw RuleEngineError.invalidInput(rule: script, expected: "发现 infoMap 必须为对象")
        }
        guard map.stringValue.utf8.count <= maximumResultLength else {
            throw RuleEngineError.resourceLimit(rule: script, detail: "发现控件数据超过长度上限")
        }
        return values.mapValues(\.stringValue)
    }

    private func installExploreInfoMap(_ state: ExploreScriptState, sourceID: String?, in context: JSContext) {
        context.setObject(state.snapshot.infoMap, forKeyedSubscript: "infoMap" as NSString)
        if state.canPersist, let sourceID {
            let save: @convention(block) (Int32, Bool) -> Void = { state.scheduleSave(seconds: $0, need: $1) }
            let saveNow: @convention(block) (Any?) -> Bool = { value in
                guard let map = try? self.exploreValues(value, script: "infoMap.saveNow()") else { return false }
                state.persist(map, sourceID: sourceID, immediately: true)
                return true
            }
            context.setObject(save, forKeyedSubscript: "__scheduleExploreSave" as NSString)
            context.setObject(saveNow, forKeyedSubscript: "__commitExploreSave" as NSString)
        }
        // Prototype methods stay out of for-in, JSON.stringify and the persisted map.
        context.evaluateScript("""
            (function (schedule, commit) {
              class InfoMap {
                get(key) { return arguments.length ? (this.containsKey(key) ? this[key] : null) : this; }
                put(key, value) { const old = this.get(key); this[key] = String(value); return old; }
                remove(key) { const old = this.get(key); delete this[key]; return old; }
                putAll(other) {
                  for (const key of Object.keys(other)) {
                    if (typeof other[key] !== 'function') this.put(key, other[key]);
                  }
                }
                set(other) { this.clear(); this.putAll(other); }
                containsKey(key) { return Object.prototype.hasOwnProperty.call(this, key); }
                containsValue(value) { return Object.values(this).includes(value); }
                isEmpty() { return Object.keys(this).length === 0; }
                size() { return Object.keys(this).length; }
                clear() { for (const key of Object.keys(this)) delete this[key]; }
                save(time = 0, need = true) { if (schedule) schedule(time, need); }
                saveNow() { if (commit && !commit(this)) throw new Error('发现控件数据无效或超过长度上限'); }
              }
              Object.setPrototypeOf(infoMap, InfoMap.prototype);
            })(this.__scheduleExploreSave, this.__commitExploreSave);
            delete this.__scheduleExploreSave;
            delete this.__commitExploreSave;
            """)
    }

    private func installSource(in context: JSContext, source: BookSource?, variables: AnyObject) {
        guard variables is VariableBoxProxy else { return }
        let sourceID = source?.bookSourceUrl ?? ""
        let object = JSValue(newObjectIn: context)
        let get: @convention(block) (String) -> String = { key in
            BookSourceRuntimeStore.shared.get(sourceID: sourceID, key: key)
        }
        let put: @convention(block) (String, Any?) -> String = { key, value in
            let text = Self.stringify(value)
            BookSourceRuntimeStore.shared.put(sourceID: sourceID, key: key, value: text)
            return text
        }
        let getLoginHeader: @convention(block) () -> Any? = {
            let value = BookSourceRuntimeStore.shared.get(sourceID: sourceID, key: "loginHeader")
            return value.isEmpty ? nil : value
        }
        let putLoginHeader: @convention(block) (Any?) -> String = {
            let value = Self.stringify($0)
            BookSourceRuntimeStore.shared.put(sourceID: sourceID, key: "loginHeader", value: value)
            return value
        }
        let removeLoginHeader: @convention(block) () -> Void = {
            BookSourceRuntimeStore.shared.put(sourceID: sourceID, key: "loginHeader", value: "")
        }
        let getLoginHeaderMap: @convention(block) () -> [String: String] = {
            BookSourceRuntimeStore.shared.loginHeaders(sourceID: sourceID)
        }
        let getLoginInfo: @convention(block) () -> [String: Any] = {
            let value = BookSourceRuntimeStore.shared.get(sourceID: sourceID, key: "loginInfo")
            guard let data = value.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return object
        }
        let putLoginInfo: @convention(block) (Any?) -> String = {
            let value = Self.stringify($0)
            BookSourceRuntimeStore.shared.put(sourceID: sourceID, key: "loginInfo", value: value)
            return value
        }
        let removeLoginInfo: @convention(block) () -> Void = {
            BookSourceRuntimeStore.shared.put(sourceID: sourceID, key: "loginInfo", value: "")
        }
        let getHeaderMap: @convention(block) (Bool) -> [String: String] = { includeLogin in
            var headers: [String: String] = [:]
            if let raw = source?.header?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw.hasPrefix("{"),
               let data = raw.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                headers = object.mapValues { Self.stringify($0) }
            }
            if includeLogin {
                headers.merge(BookSourceRuntimeStore.shared.loginHeaders(sourceID: sourceID)) { _, login in login }
            }
            return headers
        }
        object?.setObject(get, forKeyedSubscript: "get" as NSString)
        object?.setObject(put, forKeyedSubscript: "put" as NSString)
        object?.setObject(getLoginHeader, forKeyedSubscript: "getLoginHeader" as NSString)
        object?.setObject(putLoginHeader, forKeyedSubscript: "putLoginHeader" as NSString)
        object?.setObject(removeLoginHeader, forKeyedSubscript: "removeLoginHeader" as NSString)
        object?.setObject(getLoginHeaderMap, forKeyedSubscript: "__getLoginHeaderMap" as NSString)
        object?.setObject(getLoginInfo, forKeyedSubscript: "__getLoginInfoMap" as NSString)
        object?.setObject(putLoginInfo, forKeyedSubscript: "putLoginInfo" as NSString)
        object?.setObject(removeLoginInfo, forKeyedSubscript: "removeLoginInfo" as NSString)
        object?.setObject(getHeaderMap, forKeyedSubscript: "getHeaderMap" as NSString)
        object?.setObject(source?.bookSourceName ?? "", forKeyedSubscript: "bookSourceName" as NSString)
        object?.setObject(source?.bookSourceUrl ?? "", forKeyedSubscript: "bookSourceUrl" as NSString)
        object?.setObject(source?.bookSourceGroup ?? "", forKeyedSubscript: "bookSourceGroup" as NSString)
        object?.setObject(source?.bookSourceType ?? 0, forKeyedSubscript: "bookSourceType" as NSString)
        object?.setObject(source?.bookUrlPattern ?? "", forKeyedSubscript: "bookUrlPattern" as NSString)
        object?.setObject(source?.customOrder ?? 0, forKeyedSubscript: "customOrder" as NSString)
        object?.setObject(source?.enabled ?? false, forKeyedSubscript: "enabled" as NSString)
        object?.setObject(source?.enabledExplore ?? false, forKeyedSubscript: "enabledExplore" as NSString)
        object?.setObject(source?.header ?? "", forKeyedSubscript: "header" as NSString)
        object?.setObject(source?.loginUi ?? "", forKeyedSubscript: "loginUi" as NSString)
        object?.setObject(source?.loginUrl ?? "", forKeyedSubscript: "loginUrl" as NSString)
        object?.setObject(source?.loginScript ?? "", forKeyedSubscript: "__loginScript" as NSString)
        object?.setObject(source?.searchUrl ?? "", forKeyedSubscript: "searchUrl" as NSString)
        object?.setObject(source?.exploreUrl ?? "", forKeyedSubscript: "exploreUrl" as NSString)
        object?.setObject(source?.respondTime ?? 0, forKeyedSubscript: "respondTime" as NSString)
        object?.setObject(source?.weight ?? 0, forKeyedSubscript: "weight" as NSString)
        context.setObject(object, forKeyedSubscript: "source" as NSString)
        context.evaluateScript("""
            (function () {
              source.getLoginInfo = function () { return source.get('loginInfo'); };
              source.getVariable = function () { return source.get('sourceVariable'); };
              source.setVariable = function (value) { return source.put('sourceVariable', value); };
              source.getKey = function () { return source.bookSourceUrl; };
              source.getTag = function () { return source.bookSourceName; };
              source.getLoginHeaderMap = function () {
                var map = source.__getLoginHeaderMap() || {};
                map.get = function (key) { return map[String(key)]; };
                map.put = function (key, value) { map[String(key)] = value; return value; };
                map.putAll = function (other) { for (var key in other) if (typeof other[key] !== 'function') map[key] = other[key]; };
                return map;
              };
              source.getLoginInfoMap = function () {
                var map = source.__getLoginInfoMap() || {};
                map.get = function (key) { return map[String(key)]; };
                map.put = function (key, value) { map[String(key)] = value; return value; };
                map.putAll = function (other) { for (var key in other) if (typeof other[key] !== 'function') map[key] = other[key]; };
                return map;
              };
              source.login = function () {
                var script = source.__loginScript || source.loginUrl;
                if (!script) return null;
                script = String(script).trim();
                if (/^@js:/i.test(script)) script = script.slice(4);
                else if (/^<js>[\\s\\S]*<\\/js>$/i.test(script)) script = script.slice(4, -5);
                (0, eval)(script);
                return typeof login === 'function' ? login() : null;
              };
            })();
            """)
    }

    private func installBook(in context: JSContext, book: Book?) {
        let object = JSValue(newObjectIn: context)
        let config: [String: Any] = book?.readConfig.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        object?.setObject(config, forKeyedSubscript: "readConfig" as NSString)
        object?.setObject(book?.order ?? 0, forKeyedSubscript: "order" as NSString)
        let getName: @convention(block) () -> String = { book?.name ?? "" }
        let getAuthor: @convention(block) () -> String = { book?.author ?? "" }
        let getBookURL: @convention(block) () -> String = { book?.bookUrl ?? "" }
        let getCoverURL: @convention(block) () -> String = { book?.coverUrl ?? "" }
        let getTotal: @convention(block) () -> Int = { book?.totalChapterNum ?? 0 }
        object?.setObject(getName, forKeyedSubscript: "getName" as NSString)
        object?.setObject(getAuthor, forKeyedSubscript: "getAuthor" as NSString)
        object?.setObject(getBookURL, forKeyedSubscript: "getBookUrl" as NSString)
        object?.setObject(getCoverURL, forKeyedSubscript: "getCoverUrl" as NSString)
        object?.setObject(getTotal, forKeyedSubscript: "getTotalChapterNum" as NSString)
        object?.setObject(book?.name ?? "", forKeyedSubscript: "name" as NSString)
        object?.setObject(book?.author ?? "", forKeyedSubscript: "author" as NSString)
        object?.setObject(book?.bookUrl ?? "", forKeyedSubscript: "bookUrl" as NSString)
        object?.setObject(book?.tocUrl ?? "", forKeyedSubscript: "tocUrl" as NSString)
        object?.setObject(book?.origin ?? "", forKeyedSubscript: "origin" as NSString)
        object?.setObject(book?.originName ?? "", forKeyedSubscript: "originName" as NSString)
        object?.setObject(book?.kind ?? "", forKeyedSubscript: "kind" as NSString)
        object?.setObject(book?.coverUrl ?? "", forKeyedSubscript: "coverUrl" as NSString)
        object?.setObject(book?.intro ?? "", forKeyedSubscript: "intro" as NSString)
        object?.setObject(book?.type ?? 0, forKeyedSubscript: "type" as NSString)
        object?.setObject(book?.group ?? 0, forKeyedSubscript: "group" as NSString)
        object?.setObject(book?.latestChapterTitle ?? "", forKeyedSubscript: "latestChapterTitle" as NSString)
        object?.setObject(book?.totalChapterNum ?? 0, forKeyedSubscript: "totalChapterNum" as NSString)
        object?.setObject(book?.durChapterIndex ?? 0, forKeyedSubscript: "durChapterIndex" as NSString)
        object?.setObject(book?.durChapterTitle ?? "", forKeyedSubscript: "durChapterTitle" as NSString)
        object?.setObject(book?.durChapterPos ?? 0, forKeyedSubscript: "durChapterPos" as NSString)
        object?.setObject(book?.wordCount ?? "", forKeyedSubscript: "wordCount" as NSString)
        object?.setObject(book?.variable ?? "", forKeyedSubscript: "variable" as NSString)
        context.setObject(object, forKeyedSubscript: "book" as NSString)
        context.evaluateScript("""
            (function () {
              function fields() { return book.variable ? JSON.parse(book.variable) : {}; }
              book.getVariable = function (name) {
                return arguments.length ? fields()[String(name)] : book.variable;
              };
              book.putVariable = function (name, value) {
                var map = fields(); map[String(name)] = String(value); book.variable = JSON.stringify(map);
              };
              book.setUseReplaceRule = function (enabled) { book.readConfig.useReplaceRule = Boolean(enabled); };
              book.setReverseToc = function (enabled) { book.reverseToc = Boolean(enabled); };
              book.putCustomVariable = function (name, value) {
                if (!book.customVariables || typeof book.customVariables !== 'object') book.customVariables = {};
                book.customVariables[String(name)] = value == null ? '' : String(value);
              };
              book.getCustomVariable = function (name) {
                return book.customVariables && Object.prototype.hasOwnProperty.call(book.customVariables, String(name))
                  ? book.customVariables[String(name)] : null;
              };
            })();
            """)
    }

    private func installUpdatableBook(
        in context: JSContext, book: Book, variables: JSVariableBox, refresher: any BookUpdateJavaScriptRefreshing
    ) throws {
        let data = try JSONEncoder().encode(book)
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RuleEngineError.invalidInput(rule: "preUpdateJs", expected: "书籍字段")
        }
        // Codable omits nil fields; the native Android book still has their
        // getters/setters, so expose those properties as null as well.
        for key in ["kind", "customTag", "coverUrl", "customCoverUrl", "intro", "customIntro", "charset",
                    "latestChapterTitle", "durChapterTitle", "wordCount", "variable", "readConfig"] where fields[key] == nil {
            fields[key] = NSNull()
        }
        context.setObject(fields, forKeyedSubscript: "book" as NSString)
        let object = context.objectForKeyedSubscript("book")
        let get: @convention(block) (String) -> String = { variables.get($0) }
        let put: @convention(block) (String, Any?) -> Bool = { key, value in
            if value == nil || value is NSNull { variables.values.removeValue(forKey: key) }
            else { variables.values[key] = Self.stringify(value) }
            return true
        }
        let snapshot: @convention(block) () -> [String: String] = { variables.values }
        let replace: @convention(block) (String?) -> Void = { raw in
            variables.values = raw.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        }
        let refresh: @convention(block) (String, Bool) -> String? = { [weak context] raw, research in
            do {
                guard raw.utf8.count <= self.maximumResultLength else {
                    throw RuleEngineError.resourceLimit(rule: "preUpdateJs", detail: "书籍字段超过长度上限")
                }
                let current = try JSONDecoder().decode(Book.self, from: Data(raw.utf8))
                let updated = try refresher.refreshBook(current, research: research)
                variables.values = updated.variable.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
                return String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
            } catch {
                context?.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
                return nil
            }
        }
        object?.setObject(get, forKeyedSubscript: "__getVariable" as NSString)
        object?.setObject(put, forKeyedSubscript: "putVariable" as NSString)
        object?.setObject(snapshot, forKeyedSubscript: "__variables" as NSString)
        object?.setObject(replace, forKeyedSubscript: "__replaceVariables" as NSString)
        context.setObject(refresh, forKeyedSubscript: "__legadoRefreshBook" as NSString)
        context.evaluateScript("""
            (function (current) {
              Object.keys(current).forEach(function (key) {
                if (typeof current[key] === 'function') return;
                var suffix = key.charAt(0).toUpperCase() + key.slice(1);
                current['get' + suffix] = function () { return current[key]; };
                current['set' + suffix] = function (value) { current[key] = value; };
              });
              Object.defineProperty(current, 'variable', {
                enumerable: true, configurable: true,
                get: function () { return JSON.stringify(current.__variables()); },
                set: function (value) { current.__replaceVariables(value); }
              });
              current.getVariable = function (key) { return arguments.length ? current.__getVariable(String(key)) : current.variable; };
              current.setVariable = function (value) { current.variable = value; };
              var methods = {
                get: function (key) { var values = current.__variables(); return Object.prototype.hasOwnProperty.call(values, key) ? values[key] : null; },
                put: function (key, value) { var old = methods.get(key); current.putVariable(String(key), value); return old; },
                remove: function (key) { var old = methods.get(key); current.putVariable(String(key), null); return old; },
                containsKey: function (key) { return Object.prototype.hasOwnProperty.call(current.__variables(), key); },
                size: function () { return Object.keys(current.__variables()).length; },
                isEmpty: function () { return methods.size() === 0; },
                clear: function () { current.variable = '{}'; },
                keySet: function () { return Object.keys(current.__variables()); },
                values: function () { var values = current.__variables(); return Object.keys(values).map(function (key) { return values[key]; }); },
                putAll: function (other) { Object.keys(other).forEach(function (key) { current.putVariable(key, other[key]); }); }
              };
              var map = new Proxy({}, {
                get: function (_, key) { return Object.prototype.hasOwnProperty.call(methods, key) ? methods[key] : methods.get(key); },
                set: function (_, key, value) { current.putVariable(String(key), value); return true; },
                deleteProperty: function (_, key) { current.putVariable(String(key), null); return true; },
                ownKeys: function () { return Object.keys(current.__variables()); },
                getOwnPropertyDescriptor: function () { return {enumerable: true, configurable: true}; }
              });
              Object.defineProperty(current, 'variableMap', { get: function () { return map; } });
              current.getVariableMap = function () { return map; };
              function refresh(research) {
                var updated = JSON.parse(__legadoRefreshBook(JSON.stringify(current), research));
                Object.keys(current).forEach(function (key) {
                  if (typeof current[key] !== 'function' && !Object.prototype.hasOwnProperty.call(updated, key)) current[key] = null;
                });
                Object.keys(updated).forEach(function (key) { current[key] = updated[key]; });
              }
              java.refreshTocUrl = function () { refresh(false); };
              java.reGetBook = function () { refresh(true); };
            })(book);
            """)
    }

    private func installRSSArticle(in context: JSContext, article: RssArticle?, variables: JSVariableBox) -> JSValue? {
        guard let article else {
            context.setObject(NSNull(), forKeyedSubscript: "rssArticle" as NSString)
            return nil
        }
        let object = JSValue(newObjectIn: context)
        if let object { setRSSArticleFields(article, on: object) }
        let get: @convention(block) (String) -> String = { variables.get($0) }
        let put: @convention(block) (String, Any?) -> Bool = { key, value in
            variables.putVariable(key, value == nil || value is NSNull ? nil : Self.stringify(value))
            return true
        }
        let getBig: @convention(block) (String) -> String? = { variables.getBig($0) }
        let putBig: @convention(block) (String, Any?) -> Void = { key, value in
            variables.rssState?.put(key, value == nil || value is NSNull ? nil : Self.stringify(value))
        }
        let putMap: @convention(block) (String, Any?) -> Void = { key, value in
            variables.values[key] = value == nil || value is NSNull ? nil : Self.stringify(value)
        }
        let snapshot: @convention(block) () -> [String: String] = { variables.values }
        let replace: @convention(block) (Any?) -> Void = { value in
            let raw = Self.stringify(value)
            var updated = RssArticle()
            updated.variable = raw
            variables.values = updated.variableMap
        }
        object?.setObject(get, forKeyedSubscript: "__getVariable" as NSString)
        object?.setObject(put, forKeyedSubscript: "putVariable" as NSString)
        object?.setObject(getBig, forKeyedSubscript: "__getBigVariable" as NSString)
        object?.setObject(putBig, forKeyedSubscript: "putBigVariable" as NSString)
        object?.setObject(putMap, forKeyedSubscript: "__putMap" as NSString)
        object?.setObject(snapshot, forKeyedSubscript: "__variables" as NSString)
        object?.setObject(replace, forKeyedSubscript: "__replaceVariables" as NSString)
        context.setObject(object, forKeyedSubscript: "rssArticle" as NSString)
        context.evaluateScript(rssArticleBridgeScript)
        return object
    }

    private func setRSSArticleFields(_ article: RssArticle, on object: JSValue) {
        let fields: [String: Any] = [
            "origin": article.origin, "sort": article.sort, "title": article.title,
            "order": article.order, "link": article.link, "pubDate": article.pubDate as Any? ?? NSNull(),
            "description": article.description as Any? ?? NSNull(), "content": article.content as Any? ?? NSNull(),
            "image": article.image as Any? ?? NSNull(), "group": article.group,
            "read": article.read, "type": article.type, "durPos": article.durPos
        ]
        for (key, value) in fields { object.setObject(value, forKeyedSubscript: key as NSString) }
    }

    private var rssArticleBridgeScript: String {
        """
            (function (article) {
              Object.keys(article).forEach(function (key) {
                if (typeof article[key] === 'function') return;
                var suffix = key.charAt(0).toUpperCase() + key.slice(1);
                article['get' + suffix] = function () { return article[key]; };
                article['set' + suffix] = function (value) { article[key] = value; };
              });
              Object.defineProperty(article, 'variable', {
                enumerable: true,
                get: function () { return JSON.stringify(article.__variables()); },
                set: function (value) { article.__replaceVariables(value); }
              });
              article.getVariable = function (key) {
                return arguments.length ? article.__getVariable(String(key)) : article.variable;
              };
              article.getBigVariable = function (key) {
                // JSC bridges a nil String? block result as undefined; Kotlin
                // exposes null, which scripts commonly compare strictly.
                var value = article.__getBigVariable(String(key));
                return value == null ? null : value;
              };
              article.setVariable = function (value) { article.variable = value; };
              var methods = {
                get: function (key) { var values = article.__variables(); return Object.prototype.hasOwnProperty.call(values, key) ? values[key] : null; },
                put: function (key, value) { var old = methods.get(key); article.__putMap(String(key), value); return old; },
                remove: function (key) { var old = methods.get(key); article.__putMap(String(key), null); return old; },
                containsKey: function (key) { return Object.prototype.hasOwnProperty.call(article.__variables(), key); },
                size: function () { return Object.keys(article.__variables()).length; },
                isEmpty: function () { return methods.size() === 0; },
                clear: function () { article.__replaceVariables('{}'); },
                putAll: function (other) { Object.keys(other).forEach(function (key) { article.__putMap(key, other[key]); }); },
                keySet: function () { return Object.keys(article.__variables()); },
                values: function () { var values = article.__variables(); return Object.keys(values).map(function (key) { return values[key]; }); }
              };
              var map = new Proxy({}, {
                get: function (_, key) { return Object.prototype.hasOwnProperty.call(methods, key) ? methods[key] : methods.get(key); },
                set: function (_, key, value) { article.__putMap(String(key), value); return true; },
                deleteProperty: function (_, key) { article.__putMap(String(key), null); return true; },
                ownKeys: function () { return Object.keys(article.__variables()); },
                getOwnPropertyDescriptor: function () { return {enumerable: true, configurable: true}; }
              });
              Object.defineProperty(article, 'variableMap', { get: function () { return map; } });
              article.getVariableMap = function () { return map; };
            })(rssArticle);
            """
    }

    private func updatedRSSArticle(_ object: JSValue?, original: RssArticle?, variables: [String: String], variableState: RSSVariableState?) throws -> RssArticle? {
        guard let object, let original else { return nil }
        let fields = ["origin", "sort", "title", "order", "link", "pubDate", "description", "content", "image", "group", "read", "type", "durPos"]
        var values: [String: JSONValue] = [:]
        for field in fields { values[field] = JSONValue.bridge(object.forProperty(field)?.toObject()) }
        var article = try JSONDecoder().decode(RssArticle.self, from: JSONEncoder().encode(JSONValue.object(values)))
        article.variable = variables.isEmpty && original.variable == nil
            ? nil : String(decoding: try JSONEncoder().encode(variables), as: UTF8.self)
        article.ruleVariableState = variableState
        return article
    }

    private func installChapter(in context: JSContext, chapter: BookChapter?) {
        let object = JSValue(newObjectIn: context)
        let getTitle: @convention(block) () -> String = { chapter?.title ?? "" }
        let getIndex: @convention(block) () -> Int = { chapter?.index ?? 0 }
        let getURL: @convention(block) () -> String = { chapter?.url ?? "" }
        object?.setObject(getTitle, forKeyedSubscript: "getTitle" as NSString)
        object?.setObject(getIndex, forKeyedSubscript: "getIndex" as NSString)
        object?.setObject(getURL, forKeyedSubscript: "getUrl" as NSString)
        object?.setObject(chapter?.title ?? "", forKeyedSubscript: "title" as NSString)
        object?.setObject(chapter?.index ?? 0, forKeyedSubscript: "index" as NSString)
        object?.setObject(chapter?.url ?? "", forKeyedSubscript: "url" as NSString)
        object?.setObject(chapter?.baseUrl ?? "", forKeyedSubscript: "baseUrl" as NSString)
        object?.setObject(chapter?.bookUrl ?? "", forKeyedSubscript: "bookUrl" as NSString)
        object?.setObject(chapter?.isVolume ?? false, forKeyedSubscript: "isVolume" as NSString)
        object?.setObject(chapter?.isVip ?? false, forKeyedSubscript: "isVip" as NSString)
        object?.setObject(chapter?.isPay ?? false, forKeyedSubscript: "isPay" as NSString)
        object?.setObject(chapter?.resourceUrl ?? "", forKeyedSubscript: "resourceUrl" as NSString)
        object?.setObject(chapter?.tag ?? "", forKeyedSubscript: "tag" as NSString)
        object?.setObject(chapter?.wordCount ?? "", forKeyedSubscript: "wordCount" as NSString)
        object?.setObject(chapter?.variable ?? "", forKeyedSubscript: "variable" as NSString)
        context.setObject(object, forKeyedSubscript: "chapter" as NSString)
        context.setObject(chapter?.title ?? "", forKeyedSubscript: "title" as NSString)
    }

    private func evaluateNestedRule(
        _ rule: String, content: JSONValue, mode: String, executionContext: RuleExecutionContext
    ) throws -> RuleEvaluation {
        try RuleExecutionWorker.nestedRule {
            try evaluateNestedRuleOnWorker(rule, content: content, mode: mode, executionContext: executionContext)
        }
    }

    private func evaluateNestedRuleOnWorker(
        _ rule: String, content: JSONValue, mode: String, executionContext: RuleExecutionContext
    ) throws -> RuleEvaluation {
        try executionContext.checkCancellation()
        guard executionContext.nestedRuleDepth < 16 else {
            throw RuleEngineError.resourceLimit(rule: rule, detail: "嵌套规则超过深度上限")
        }
        var execution = executionContext
        execution.nestedRuleDepth += 1
        execution.replacesEachListItem = mode == "strings"
        let wasDeferred = execution.rssArticle?.ruleVariableState?.defersCommit ?? false
        execution.rssArticle?.ruleVariableState?.defersCommit = true
        let listMode = mode == "element" || mode == "elements"
        let evaluation: RuleEvaluation
        if rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            evaluation = .init(variables: execution.variables, rssArticle: execution.rssArticle)
        } else if case .object(let object) = content, let direct = object[rule] {
            evaluation = .init(values: [direct], variables: execution.variables, rssArticle: execution.rssArticle)
        } else {
            let engine = RuleEngine(javaScript: self)
            if case .string(let text) = content {
                evaluation = engine.evaluateSynchronously(rule, inText: text, baseURL: execution.baseURL, listMode: listMode, context: execution)
            } else {
                evaluation = engine.evaluateSynchronously(rule, in: content, listMode: listMode, context: execution)
            }
        }
        if let error = evaluation.diagnostics.first(where: { $0.severity == .error }) {
            throw RuleEngineError.malformedRule(rule: rule, detail: error.message)
        }
        var completed = evaluation
        completed.rssArticle?.ruleVariableState?.defersCommit = wasDeferred
        return completed
    }

    private func nestedRuleValue(
        _ evaluation: RuleEvaluation, rule: String, mode: String, isURL: Bool, unescape: Bool, context: RuleExecutionContext
    ) -> JSONValue {
        switch mode {
        case "strings":
            guard !rule.isEmpty else { return .null }
            if evaluation.values == [.null] { return .null }
            let strings: [String]
            if evaluation.values.count == 1, case .string(let value) = evaluation.values[0] {
                strings = value.components(separatedBy: "\n")
            } else { strings = evaluation.strings }
            if !isURL { return .array(strings.map(JSONValue.string)) }
            var seen = Set<String>()
            return .array(strings.compactMap {
                let url = resolveJavaScriptRuleURL($0, enabled: true, context: context)
                return !url.isEmpty && seen.insert(url).inserted ? .string(url) : nil
            })
        case "element":
            guard let first = evaluation.values.first else { return .null }
            if case .string(let value) = first, value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                return .array(evaluation.listItems(rule: rule))
            }
            return first
        case "elements": return .array(evaluation.listItems(rule: rule))
        default:
            guard !rule.isEmpty else { return .string("") }
            var value = evaluation.strings.joined(separator: "\n")
            if unescape, value.contains("&") { value = (try? Parser.unescapeEntities(value, false)) ?? value }
            if isURL, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .string(context.baseURL) }
            return .string(resolveJavaScriptRuleURL(value, enabled: isURL, context: context))
        }
    }

    private func resolveJavaScriptRuleURL(
        _ value: String,
        enabled: Bool,
        context: RuleExecutionContext
    ) -> String {
        guard enabled else { return value }
        let baseText = context.baseURL.isEmpty ? context.source?.bookSourceUrl ?? "" : context.baseURL
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return baseText }
        guard let baseURL = URL(string: baseText),
              let absolute = URL(string: value, relativeTo: baseURL)?.absoluteURL else { return value }
        return absolute.absoluteString
    }

    private func rejectUnboundedExecution(_ script: String) throws {
        let compact = script.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression).lowercased()
        // 书源脚本常用 eval 解析页面/接口返回的数据声明（如 var originalOrder = [...]、
        // eval(tokenHtml)），在 JSContext 沙箱内不额外增加能力；仅保留明显死循环构造的拦截。
        let rejected = ["while(true)", "while(1)", "for(;;)", "functionconstructor("]
        if let token = rejected.first(where: compact.contains) {
            throw RuleEngineError.resourceLimit(rule: script, detail: "JavaScript 包含未受控执行结构：\(token)")
        }
    }

    private static func stringify(_ value: Any?) -> String {
        guard let value else { return "" }
        if let value = value as? String { return value }
        if value is NSDictionary || value is NSArray {
            if isAcyclicContainer(value),
               JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value),
               let string = String(data: data, encoding: .utf8) {
                return string
            }
            return JSONValue.bridge(value).stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let string = String(data: data, encoding: .utf8) { return string }
        return String(describing: value)
    }

    private static func isAcyclicContainer(_ value: Any) -> Bool {
        var visited = Set<ObjectIdentifier>()
        var remaining = 10_000
        func walk(_ node: Any, depth: Int) -> Bool {
            guard depth < 64, remaining > 0 else { return false }
            remaining -= 1
            if let dict = node as? NSDictionary {
                let id = ObjectIdentifier(dict)
                guard visited.insert(id).inserted else { return false }
                defer { visited.remove(id) }
                for (_, item) in dict {
                    if !walk(item, depth: depth + 1) { return false }
                }
            } else if let array = node as? NSArray {
                let id = ObjectIdentifier(array)
                guard visited.insert(id).inserted else { return false }
                defer { visited.remove(id) }
                for item in array {
                    if !walk(item, depth: depth + 1) { return false }
                }
            }
            return true
        }
        return walk(value, depth: 0)
    }

    private static func firstURL(_ value: Any?) -> String {
        if let values = value as? [Any], let first = values.first { return stringify(first) }
        return stringify(value)
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        return Double(stringify(value))
    }

    private static func hexBytes(_ value: String) -> [UInt8] {
        let characters = Array(value.trimmingCharacters(in: .whitespacesAndNewlines))
        guard characters.count.isMultiple(of: 2) else { return [] }
        return stride(from: 0, to: characters.count, by: 2).compactMap { index in
            UInt8(String(characters[index ... index + 1]), radix: 16)
        }
    }

    private static func byteData(from value: Any?) -> Data {
        let values: [Any]
        if let value = value as? [Any] {
            values = value
        } else if let value = value as? NSArray {
            values = value.map { $0 }
        } else {
            return Data()
        }
        return Data(values.compactMap { item in
            if let number = item as? NSNumber { return UInt8(truncatingIfNeeded: number.intValue) }
            if let number = Int(stringify(item)) { return UInt8(truncatingIfNeeded: number) }
            return nil
        })
    }

    // Each evaluation creates a new JSContext. Return primitive strings across
    // the bridge so strict equality, JSON output and chained rule inputs agree.
    private static let scriptDOMBootstrap = #"""
        const readElements = java.__readElements;
        delete java.__readElements;
        const collectionMethods = {};
        function isMarkup(value) {
          if (value != null && typeof value === 'object' && Object.prototype.toString.call(value) === '[object String]') {
            value = String(value);
          }
          return typeof value === 'string' && /^\s*<(?:[a-z]|!|\?)/i.test(value);
        }
        function elementOf(value) {
          if (!Array.isArray(value)) return value;
          listOf(value);
          if (value.__legadoElements) return value;
          if (value.every(isMarkup)) {
            Object.defineProperties(value, collectionMethods);
            Object.defineProperty(value, '__legadoElements', { value: true });
          } else {
            value.forEach(function (item) { if (Array.isArray(item)) elementOf(item); });
          }
          return value;
        }
        function expose(method, apply) {
          collectionMethods[method] = { value: apply };
          // Never change Array.prototype. Primitive HTML can only expose an
          // accessor via this realm's string prototype. Other strings see
          // their usual properties, including the native string methods.
          if (method in String.prototype) return;
          Object.defineProperty(String.prototype, method, {
            configurable: true,
            get() {
              'use strict';
              return isMarkup(this) ? apply : undefined;
            }
          });
        }
        const nodes = ['select', 'children', 'getElementsByClass', 'getElementsByTag', 'not'];
        const single = ['getElementById', 'selectFirst', 'parent', 'previousElementSibling', 'nextElementSibling'];
        const values = ['eachText', 'eachAttr'];
        const scalar = ['text', 'ownText', 'attr', 'hasAttr', 'absUrl', 'hasClass', 'html', 'outerHtml', 'tagName',
          'className', 'elementSiblingIndex'];
        nodes.concat(single, values, scalar).forEach(function (method) {
          expose(method, function (arg) {
            'use strict';
            const markup = Array.isArray(this) ? this : [String(this)];
            const response = readElements(method, markup, arg == null ? '' : String(arg));
            if (response.error) throw new Error(response.error);
            const data = response.value;
            if (nodes.includes(method)) return elementOf(data);
            if (single.includes(method)) return data.length ? data[0] : null;
            if (values.includes(method)) return listOf(data);
            return data;
          });
        });
        (function (global) {
          function adopt(name) {
            var input = global[name];
            if (input == null || typeof input === 'string') return;
            if (Array.isArray(input)) {
              var markup = input.length > 0;
              for (var i = 0; i < input.length; i++) {
                if (!isMarkup(input[i])) { markup = false; break; }
              }
              if (markup) {
                var needsCopy = false;
                for (var k = 0; k < input.length; k++) {
                  if (typeof input[k] !== 'string') { needsCopy = true; break; }
                }
                if (needsCopy) {
                  var normalized = [];
                  for (var m = 0; m < input.length; m++) normalized.push(String(input[m]));
                  global[name] = normalized;
                  input = normalized;
                }
              }
              elementOf(input);
              return;
            }
            if (typeof input === 'object' && typeof input.length === 'number') {
              var copy = [];
              for (var j = 0; j < input.length; j++) copy.push(input[j]);
              global[name] = copy;
              elementOf(copy);
            }
          }
          adopt('result');
          adopt('$');
          adopt('src');
        })(typeof globalThis !== 'undefined' ? globalThis : this);
        java.__parseDocument = function (html) {
          const markup = String(html == null ? '' : html);
          const doc = elementOf([isMarkup(markup) ? markup : '<body>' + markup + '</body>']);
          Object.defineProperty(doc, 'title', {value: function () { return this.select('title').text(); }});
          return doc;
        };
        """#

    private static let javaImporterBootstrap = #"""
        (function (global) {
          'use strict';
          var NativeString = global.String;
          global.__legadoUnboxString = function (value) {
            return Object.prototype.toString.call(value) === '[object String]' ? NativeString(value) : value;
          };
          function javaClass(name, value) {
            Object.defineProperty(value, '__javaSimpleName', { value: name });
            return Object.freeze(value);
          }
          function checkedBytes(value) {
            if (!Array.isArray(value)) throw new TypeError('Java byte[] required');
            return value;
          }
          function normalizeCharset(charset) {
            if (charset == null) return 'UTF-8';
            var name = typeof charset === 'string' ? charset
              : (charset && typeof charset.name === 'function' ? charset.name() : NativeString(charset));
            var upper = NativeString(name).toUpperCase().replace(/_/g, '-');
            if (upper === 'UTF-8' || upper === 'UTF8') return 'UTF-8';
            if (upper === 'ISO-8859-1' || upper === 'ISO8859-1' || upper === 'ISO-88591' ||
                upper === 'LATIN1' || upper === 'US-ASCII' || upper === 'ASCII') return 'ISO-8859-1';
            if (upper === 'GBK' || upper === 'GB2312' || upper === 'GB18030' ||
                upper === 'GB-2312' || upper === 'GB-18030' || upper === 'CP936') return 'GB18030';
            if (upper === 'BIG5' || upper === 'BIG-5') return 'BIG5';
            if (upper === 'SHIFT-JIS' || upper === 'SHIFTJIS' || upper === 'SJIS' || upper === 'WINDOWS-31J') return 'SHIFT-JIS';
            if (upper === 'WINDOWS-1252' || upper === 'CP1252') return 'WINDOWS-1252';
            throw new Error('Unsupported charset: ' + name);
          }
          function encodeString(value, charset) {
            var name = normalizeCharset(charset);
            var text = NativeString(value);
            if (name === 'UTF-8') return __legadoUTF8Bytes(text);
            if (name !== 'ISO-8859-1') {
              var encoded = __legadoEncodeCharset(text, name);
              if (encoded != null) return encoded;
            }
            var out = [];
            for (var i = 0; i < text.length; i++) {
              var code = text.charCodeAt(i) & 0xff;
              out.push(code > 127 ? code - 256 : code);
            }
            return out;
          }
          function decodeBytes(bytes, charset) {
            var name = normalizeCharset(charset);
            if (name === 'UTF-8') return __legadoUTF8String(bytes);
            if (name !== 'ISO-8859-1') {
              var decoded = __legadoDecodeCharset(bytes, name);
              if (decoded != null) return decoded;
            }
            var text = '';
            for (var i = 0; i < bytes.length; i++) text += NativeString.fromCharCode(bytes[i] & 0xff);
            return text;
          }
          function JavaString(value, charset) {
            var text = new NativeString(Array.isArray(value) ? decodeBytes(value, charset) : (value == null ? '' : value));
            Object.defineProperty(text, 'getBytes', {
              value: function (charset) { return encodeString(NativeString(this), charset); }
            });
            return text;
          }
          function SecretKeySpec(bytes, algorithm) {
            if (!(this instanceof SecretKeySpec)) return new SecretKeySpec(bytes, algorithm);
            this.key = checkedBytes(bytes).slice();
            this.algorithm = NativeString(algorithm || '');
            Object.freeze(this.key);
            Object.freeze(this);
          }
          function IvParameterSpec(bytes) {
            if (!(this instanceof IvParameterSpec)) return new IvParameterSpec(bytes);
            this.bytes = checkedBytes(bytes).slice();
            if (this.bytes.length !== 8 && this.bytes.length !== 16) throw new Error('Cipher IV must contain 8 or 16 bytes');
            Object.freeze(this.bytes);
            Object.freeze(this);
          }
          function normalizeTransformation(name) {
            var text = NativeString(name == null || name === '' ? 'AES' : name).toUpperCase().replace(/\s+/g, '');
            var parts = text.split('/');
            var algorithm = parts[0];
            if (algorithm === 'TRIPLEDES' || algorithm === '3DES') algorithm = 'DESEDE';
            if (algorithm !== 'AES' && algorithm !== 'DES' && algorithm !== 'DESEDE') {
              throw new Error('Unsupported transformation: ' + name);
            }
            var mode = parts.length > 1 ? parts[1] : 'ECB';
            var padding = parts.length > 2 ? parts[2] : 'PKCS5PADDING';
            if (mode !== 'ECB' && mode !== 'CBC') throw new Error('Unsupported cipher mode: ' + name);
            if (padding !== 'PKCS5PADDING' && padding !== 'PKCS7PADDING' && padding !== 'NOPADDING') {
              throw new Error('Unsupported cipher padding: ' + name);
            }
            return {name: algorithm + '/' + mode + '/' + padding, algorithm: algorithm, mode: mode};
          }
          function runCipher(transformation, operation, keyBytes, ivBytes, input) {
            var result = __legadoCipher(transformation.name, operation, checkedBytes(keyBytes),
              transformation.mode === 'CBC' ? (ivBytes || []) : null, input);
            if (!Array.isArray(result)) throw new Error('Cipher operation failed: ' + transformation.name);
            return result;
          }
          function hexToBytes(value) {
            var text = NativeString(value).replace(/\s+/g, '');
            if (text.length % 2 !== 0) return null;
            var out = [];
            for (var i = 0; i < text.length; i += 2) {
              var byte = parseInt(text.substr(i, 2), 16);
              if (isNaN(byte)) return null;
              out.push(byte > 127 ? byte - 256 : byte);
            }
            return out;
          }
          function bytesToHex(value, upper) {
            var text = '';
            for (var i = 0; i < value.length; i++) {
              var byte = value[i] & 0xff;
              text += (byte < 16 ? '0' : '') + byte.toString(16);
            }
            return upper ? text.toUpperCase() : text;
          }
          function decodeWithEncoding(value, encoding) {
            if (value == null) return [];
            var spec = encoding == null ? '' : NativeString(encoding).toLowerCase();
            var text = NativeString(value);
            if (spec === 'hex') {
              var bytes = hexToBytes(text);
              if (!bytes) throw new Error('Invalid hex input');
              return bytes;
            }
            if (spec === 'base64' || spec === 'base64url') {
              var clean = text.replace(/-/g, '+').replace(/_/g, '/');
              return __legadoBase64DecodeBytes(clean);
            }
            return __legadoUTF8Bytes(text);
          }
          function encodeWithEncoding(bytes, encoding) {
            var spec = encoding == null ? '' : NativeString(encoding).toLowerCase();
            if (spec === 'hex') return bytesToHex(bytes, false);
            if (spec === 'base64') return __legadoBase64EncodeBytes(bytes);
            return __legadoUTF8String(bytes);
          }
          function cryptoBytes(value) {
            return typeof value === 'string' ? __legadoUTF8Bytes(value) : checkedBytes(value);
          }
          function symmetricSpec(transformation, key, iv, keyEncoding) {
            var parsed = normalizeTransformation(transformation == null || transformation === '' ? 'AES' : transformation);
            var secret = keyEncoding ? decodeWithEncoding(key, keyEncoding) : cryptoBytes(key);
            var vector = (iv == null || iv === '') ? null : cryptoBytes(iv);
            if (parsed.mode === 'CBC' && (!vector || vector.length === 0)) {
              throw new Error('CBC IV required: ' + transformation);
            }
            return {transformation: parsed, key: secret, iv: vector};
          }
          function decryptBase64OrHex(data) {
            if (typeof data !== 'string') return checkedBytes(data);
            if (/^[0-9a-fA-F]+$/.test(data) && data.length % 2 === 0) {
              var hex = hexToBytes(data);
              if (hex) return hex;
            }
            return __legadoBase64DecodeBytes(data);
          }
          function decodeCipherString(data, transformation, key, iv, keyEncoding, outputEncoding) {
            var spec = symmetricSpec(transformation, key, iv, keyEncoding);
            var result = runCipher(spec.transformation, 2, spec.key, spec.iv, decryptBase64OrHex(data));
            return encodeWithEncoding(result, outputEncoding);
          }
          function encodeCipherBase64(data, transformation, key, iv, keyIsBase64) {
            var keyBytes = keyIsBase64 ? __legadoBase64DecodeBytes(NativeString(key)) : cryptoBytes(key);
            var spec = symmetricSpec(transformation, keyBytes, iv);
            var input = typeof data === 'string' ? __legadoUTF8Bytes(data) : checkedBytes(data);
            return __legadoBase64EncodeBytes(runCipher(spec.transformation, 1, spec.key, spec.iv, input));
          }
          var Cipher = javaClass('Cipher', {
            ENCRYPT_MODE: 1,
            DECRYPT_MODE: 2,
            getInstance: function (algorithm) {
              var transformation = normalizeTransformation(algorithm);
              var key = null, iv = null, operation = null;
              return {
                init: function (mode, spec, parameters) {
                  if ((mode !== 1 && mode !== 2) || !(spec instanceof SecretKeySpec)) {
                    throw new TypeError('Cipher key and mode required');
                  }
                  var declared = spec.algorithm.toUpperCase().replace(/-/g, '');
                  if (declared !== transformation.algorithm) {
                    throw new TypeError('Cipher key algorithm mismatch');
                  }
                  if (transformation.mode === 'CBC') {
                    if (!(parameters instanceof IvParameterSpec)) throw new TypeError('Cipher IV required');
                    iv = parameters.bytes;
                  } else {
                    iv = null;
                  }
                  operation = mode; key = spec.key;
                },
                doFinal: function (bytes) {
                  if (key === null) throw new Error('Cipher not initialized');
                  return runCipher(transformation, operation, key, iv, checkedBytes(bytes));
                }
              };
            }
          });
          java.createSymmetricCrypto = function (name, key, iv) {
            var spec = symmetricSpec(name, key, iv);
            function encrypt(value) { return runCipher(spec.transformation, 1, spec.key, spec.iv, cryptoBytes(value)); }
            function decrypt(value) { return runCipher(spec.transformation, 2, spec.key, spec.iv, decryptBase64OrHex(value)); }
            return {encrypt: encrypt, decrypt: decrypt,
                    encryptBase64: function (v) { return __legadoBase64EncodeBytes(encrypt(v)); },
                    decryptStr: function (v) { return __legadoUTF8String(decrypt(v)); }};
          };
          java.aesBase64DecodeToString = function (str, key, transformation, iv, keyEncoding, outputEncoding) {
            return decodeCipherString(str, transformation == null || transformation === '' ? 'AES/CBC/PKCS5Padding' : transformation,
              key, iv, keyEncoding, outputEncoding);
          };
          java.aesBase64DecodeToByteArray = function (str, key, transformation, iv) {
            var spec = symmetricSpec(transformation == null || transformation === '' ? 'AES/CBC/PKCS5Padding' : transformation, key, iv);
            return runCipher(spec.transformation, 2, spec.key, spec.iv, __legadoBase64DecodeBytes(NativeString(str)));
          };
          java.aesDecodeToString = function (str, key, transformation, iv) {
            return decodeCipherString(str, transformation == null || transformation === '' ? 'AES/CBC/PKCS5Padding' : transformation, key, iv);
          };
          java.aesDecodeArgsBase64Str = function (data, key, mode, padding, iv) {
            return decodeCipherString(data, 'AES/' + NativeString(mode) + '/' + NativeString(padding),
              __legadoBase64DecodeBytes(NativeString(key)), iv);
          };
          java.aesEncodeToString = java.aesDecodeToString;
          java.aesEncodeToBase64String = function (data, key, transformation, iv) {
            return encodeCipherBase64(data, transformation == null || transformation === '' ? 'AES/CBC/PKCS5Padding' : transformation, key, iv, false);
          };
          java.aesEncodeArgsBase64Str = function (data, key, mode, padding, iv) {
            return encodeCipherBase64(data, 'AES/' + NativeString(mode) + '/' + NativeString(padding), key, iv, true);
          };
          java.aesEncodeToByteArray = function (data, key, transformation, iv) {
            var spec = symmetricSpec(transformation == null || transformation === '' ? 'AES/CBC/PKCS5Padding' : transformation, key, iv);
            return runCipher(spec.transformation, 1, spec.key, spec.iv, __legadoUTF8Bytes(NativeString(data)));
          };
          java.aesEncodeToBase64ByteArray = function (data, key, transformation, iv) {
            return __legadoUTF8Bytes(java.aesEncodeToBase64String(data, key, transformation, iv));
          };
          java.desBase64DecodeToString = function (data, key, transformation, iv) {
            return decodeCipherString(data, transformation == null || transformation === '' ? 'DES/CBC/PKCS5Padding' : transformation, key, iv);
          };
          java.desDecodeToString = java.desBase64DecodeToString;
          java.desEncodeToString = function (data, key, transformation, iv) {
            var spec = symmetricSpec(transformation == null || transformation === '' ? 'DES/CBC/PKCS5Padding' : transformation, key, iv);
            return __legadoUTF8String(runCipher(spec.transformation, 1, spec.key, spec.iv, __legadoUTF8Bytes(NativeString(data))));
          };
          java.desEncodeToBase64String = function (data, key, transformation, iv) {
            return encodeCipherBase64(data, transformation == null || transformation === '' ? 'DES/CBC/PKCS5Padding' : transformation, key, iv, false);
          };
          java.tripleDESEncodeBase64Str = function (data, key, mode, padding, iv) {
            return encodeCipherBase64(data, 'DESede/' + NativeString(mode) + '/' + NativeString(padding), key, iv, false);
          };
          java.tripleDESDecodeStr = function (data, key, mode, padding, iv) {
            return decodeCipherString(data, 'DESede/' + NativeString(mode) + '/' + NativeString(padding), key, iv);
          };
          java.tripleDESEncodeArgsBase64Str = function (data, key, mode, padding, iv) {
            return encodeCipherBase64(data, 'DESede/' + NativeString(mode) + '/' + NativeString(padding), key, iv, true);
          };
          java.tripleDESDecodeArgsBase64Str = function (data, key, mode, padding, iv) {
            return decodeCipherString(data, 'DESede/' + NativeString(mode) + '/' + NativeString(padding),
              __legadoBase64DecodeBytes(NativeString(key)), iv);
          };
          function normalizeHmacName(algorithm) {
            return NativeString(algorithm).toUpperCase().replace(/[^A-Z0-9]/g, '');
          }
          java.digestHex = function (data, algorithm) {
            var bytes = __legadoDigest(NativeString(algorithm), __legadoUTF8Bytes(NativeString(data)));
            if (!Array.isArray(bytes) || !bytes.length) throw new Error('Unsupported digest algorithm: ' + algorithm);
            return bytesToHex(bytes, false);
          };
          java.digestBase64Str = function (data, algorithm) {
            var bytes = __legadoDigest(NativeString(algorithm), __legadoUTF8Bytes(NativeString(data)));
            if (!Array.isArray(bytes) || !bytes.length) throw new Error('Unsupported digest algorithm: ' + algorithm);
            return __legadoBase64EncodeBytes(bytes);
          };
          java.HMacHex = function (data, algorithm, key) {
            var bytes = __legadoHmac(normalizeHmacName(algorithm), __legadoUTF8Bytes(NativeString(key)),
              __legadoUTF8Bytes(NativeString(data)));
            if (!Array.isArray(bytes)) throw new Error('Unsupported HMAC algorithm: ' + algorithm);
            return bytesToHex(bytes, false);
          };
          java.HMacBase64 = function (data, algorithm, key) {
            var bytes = __legadoHmac(normalizeHmacName(algorithm), __legadoUTF8Bytes(NativeString(key)),
              __legadoUTF8Bytes(NativeString(data)));
            if (!Array.isArray(bytes)) throw new Error('Unsupported HMAC algorithm: ' + algorithm);
            return __legadoBase64EncodeBytes(bytes);
          };
          var Mac = javaClass('Mac', {
            getInstance: function (algorithm) {
              var normalized = normalizeHmacName(algorithm);
              if (normalized.indexOf('HMAC') !== 0) {
                throw new Error('Unsupported Mac algorithm: ' + algorithm);
              }
              var key = null;
              return {
                init: function (spec) {
                  if (!(spec instanceof SecretKeySpec)) {
                    throw new TypeError('Hmac SecretKeySpec required');
                  }
                  key = spec.key;
                },
                doFinal: function (bytes) {
                  if (key === null) throw new Error('Mac not initialized');
                  var result = __legadoHmac(normalized, key, checkedBytes(bytes));
                  if (!Array.isArray(result)) throw new Error('Unsupported Mac algorithm: ' + algorithm);
                  return result;
                }
              };
            }
          });
          javaClass('SecretKeySpec', SecretKeySpec);
          javaClass('IvParameterSpec', IvParameterSpec);
          javaClass('String', JavaString);
          var Base64 = javaClass('Base64', {
            DEFAULT: 0,
            NO_WRAP: 2,
            encodeToString: function (bytes) { return __legadoBase64EncodeBytes(checkedBytes(bytes)); },
            decode: function (value) { return __legadoBase64DecodeBytes(NativeString(value)); },
            getDecoder: function () { return Object.freeze({ decode: this.decode }); },
            getEncoder: function () { return Object.freeze({ encodeToString: this.encodeToString }); }
          });
          var Arrays = javaClass('Arrays', {
            copyOf: function (bytes, length) {
              checkedBytes(bytes);
              var count = Math.max(0, Math.min(Number(length) || 0, 2097152));
              var copied = bytes.slice(0, count);
              while (copied.length < count) copied.push(0);
              return copied;
            },
            copyOfRange: function (bytes, from, to) {
              checkedBytes(bytes);
              if (!Number.isInteger(from) || !Number.isInteger(to) || from < 0 || from > bytes.length || to < from || to - from > 2097152) {
                throw new RangeError('Invalid byte array range');
              }
              var copied = bytes.slice(from, to);
              while (copied.length < to - from) copied.push(0);
              return copied;
            }
          });
          var URLEncoder = javaClass('URLEncoder', {
            encode: function (value, charset) {
              if (charset && !/^utf-?8$/i.test(NativeString(charset))) {
                throw new Error('Unsupported charset: ' + charset);
              }
              return __legadoFormURLEncode(NativeString(value));
            }
          });
          var DatatypeConverter = javaClass('DatatypeConverter', {
            printBase64Binary: function (bytes) { return __legadoBase64EncodeBytes(checkedBytes(bytes)); },
            parseBase64Binary: function (value) { return __legadoBase64DecodeBytes(NativeString(value)); },
            printHexBinary: function (bytes) { return __legadoHexEncodeBytes(checkedBytes(bytes)); }
          });
          // ---- JDK-lite compatibility shims: collections, strings, bytes, digests ----
          function attachListMethods(array) {
            function define(name, value) {
              Object.defineProperty(array, name, { value: value, configurable: true, writable: true });
            }
            define('add', function (first, second) {
              if (arguments.length >= 2 && typeof first === 'number') this.splice(first, 0, second);
              else this.push(first);
              return true;
            });
            define('addAll', function (other) {
              var source = Array.isArray(other) ? other : (other && typeof other.toArray === 'function' ? other.toArray() : []);
              for (var i = 0; i < source.length; i++) this.push(source[i]);
              return true;
            });
            define('get', function (index) { return this[index]; });
            define('set', function (index, value) { var previous = this[index]; this[index] = value; return previous; });
            define('remove', function (index) { return typeof index === 'number' ? this.splice(index, 1)[0] : false; });
            define('size', function () { return this.length; });
            define('isEmpty', function () { return this.length === 0; });
            define('clear', function () { this.length = 0; });
            define('contains', function (value) { return this.indexOf(value) >= 0; });
            define('toArray', function () { return Array.prototype.slice.call(this); });
            define('subList', function (from, to) {
              var length = this.length;
              var start = Math.max(0, Math.min(Number(from) || 0, length));
              var end = Math.max(start, Math.min(Number(to) || 0, length));
              var parent = this;
              var view = this.slice(start, end);
              attachListMethods(view);
              Object.defineProperty(view, 'clear', {
                configurable: true, writable: true,
                value: function () {
                  if (start < end) { parent.splice(start, end - start); end = start; }
                  view.length = 0;
                }
              });
              return view;
            });
            define('iterator', function () {
              var items = this, cursor = 0;
              return {
                hasNext: function () { return cursor < items.length; },
                next: function () { return items[cursor++]; }
              };
            });
            return array;
          }
          function ArrayList(initial) {
            return attachListMethods(Array.isArray(initial) ? initial.slice() : []);
          }
          function attachMapMethods(object) {
            function define(name, value) {
              Object.defineProperty(object, name, { value: value, configurable: true, writable: true });
            }
            define('put', function (key, value) {
              var name = NativeString(key), previous = Object.prototype.hasOwnProperty.call(this, name) ? this[name] : null;
              this[name] = value;
              return previous;
            });
            define('get', function (key) {
              var name = NativeString(key);
              return Object.prototype.hasOwnProperty.call(this, name) ? this[name] : null;
            });
            define('getOrDefault', function (key, fallback) {
              var name = NativeString(key);
              return Object.prototype.hasOwnProperty.call(this, name) ? this[name] : fallback;
            });
            define('containsKey', function (key) { return Object.prototype.hasOwnProperty.call(this, NativeString(key)); });
            define('remove', function (key) {
              var name = NativeString(key), previous = this[name];
              delete this[name];
              return previous;
            });
            define('size', function () { return Object.keys(this).length; });
            define('isEmpty', function () { return Object.keys(this).length === 0; });
            define('clear', function () {
              var self = this;
              Object.keys(self).forEach(function (name) { delete self[name]; });
            });
            define('keySet', function () { return Object.keys(this); });
            define('values', function () {
              var self = this;
              return Object.keys(self).map(function (name) { return self[name]; });
            });
            define('entrySet', function () {
              var self = this;
              return Object.keys(self).map(function (name) {
                return {
                  key: name, value: self[name],
                  getKey: function () { return name; },
                  getValue: function () { return self[name]; }
                };
              });
            });
            return object;
          }
          function HashMap(initial) {
            return attachMapMethods(initial && typeof initial === 'object' && !Array.isArray(initial) ? initial : {});
          }
          function LinkedHashMap(initial) { return HashMap(initial); }
          function StringBuilder(initial) {
            if (!(this instanceof StringBuilder)) return new StringBuilder(initial);
            var buffer = initial == null ? '' : NativeString(initial);
            var self = this;
            function text(value) { return value == null ? 'null' : NativeString(value); }
            self.append = function (value) { buffer += text(value); return self; };
            self.appendCodePoint = function (code) { buffer += NativeString.fromCodePoint(code); return self; };
            self.toString = function () { return buffer; };
            self.length = function () { return buffer.length; };
            self.reverse = function () {
              buffer = buffer.split('').reverse().join('');
              return self;
            };
            self.charAt = function (index) { return buffer.charAt(index); };
            self.indexOf = function (value) { return buffer.indexOf(NativeString(value)); };
            self.substring = function (start, end) {
              return end == null ? buffer.substring(start) : buffer.substring(start, end);
            };
            self.insert = function (index, value) {
              var at = Math.max(0, Math.min(index, buffer.length));
              buffer = buffer.slice(0, at) + text(value) + buffer.slice(at);
              return self;
            };
            self.delete = function (start, end) {
              buffer = buffer.slice(0, start) + buffer.slice(end);
              return self;
            };
            self.setLength = function (length) { buffer = buffer.slice(0, Math.max(0, length)); };
            self.clear = function () { buffer = ''; return self; };
            return self;
          }
          function ByteArrayOutputStream() {
            if (!(this instanceof ByteArrayOutputStream)) return new ByteArrayOutputStream();
            var buffer = [];
            var self = this;
            self.write = function (value, offset, length) {
              if (Array.isArray(value)) {
                var start = offset == null ? 0 : offset;
                var count = length == null ? value.length - start : length;
                for (var i = 0; i < count; i++) buffer.push(value[start + i]);
              } else if (typeof value === 'string') {
                var encoded = encodeString(value, 'UTF-8');
                for (var j = 0; j < encoded.length; j++) buffer.push(encoded[j]);
              } else {
                var byte = value & 0xff;
                buffer.push(byte > 127 ? byte - 256 : byte);
              }
            };
            self.writeBytes = self.write;
            self.toByteArray = function () { return buffer.slice(); };
            self.toString = function (charset) { return decodeBytes(buffer, charset); };
            self.size = function () { return buffer.length; };
            self.reset = function () { buffer.length = 0; };
            self.close = function () {};
            return self;
          }
          function ByteArrayInputStream(bytes) {
            if (!(this instanceof ByteArrayInputStream)) return new ByteArrayInputStream(bytes);
            var data = checkedBytes(bytes).slice(), position = 0;
            var self = this;
            self.read = function (target, offset, length) {
              if (!Array.isArray(target)) return position < data.length ? (data[position++] & 0xff) : -1;
              var start = offset == null ? 0 : offset;
              var count = length == null ? target.length - start : length;
              if (position >= data.length) return -1;
              var available = Math.min(count, data.length - position);
              for (var i = 0; i < available; i++) target[start + i] = data[position++];
              return available;
            };
            self.available = function () { return data.length - position; };
            self.skip = function (count) {
              var next = Math.min(data.length, position + Math.max(0, count));
              var skipped = next - position;
              position = next;
              return skipped;
            };
            self.close = function () {};
            self.toString = function (charset) { return decodeBytes(data.slice(position), charset); };
            return self;
          }
          function MessageDigest(algorithm) { this.algorithm = algorithm; this.chunks = []; }
          MessageDigest.getInstance = function (algorithm) {
            var name = NativeString(algorithm).toUpperCase().replace(/[^A-Z0-9]/g, '');
            if (['MD5', 'SHA1', 'SHA256', 'SHA384', 'SHA512'].indexOf(name) < 0) {
              throw new Error('Unsupported MessageDigest algorithm: ' + algorithm);
            }
            var digest = new MessageDigest(name);
            digest.update = function (bytes) {
              digest.chunks = digest.chunks.concat(checkedBytes(bytes));
              return digest;
            };
            digest.digest = function (bytes) {
              var all = digest.chunks;
              if (bytes !== undefined && bytes !== null) {
                all = all.concat(typeof bytes === 'string' ? __legadoUTF8Bytes(bytes) : checkedBytes(bytes));
              }
              digest.chunks = [];
              return __legadoDigest(digest.algorithm, all);
            };
            digest.reset = function () { digest.chunks = []; };
            return digest;
          };
          function SecureRandom() {
            if (!(this instanceof SecureRandom)) return new SecureRandom();
            var self = this;
            self.nextBytes = function (target) {
              var random = __legadoRandomBytes(target.length);
              for (var i = 0; i < target.length; i++) target[i] = random[i];
            };
            self.nextInt = function (bound) {
              if (bound == null) return Math.floor(Math.random() * 2147483647);
              return Math.floor(Math.random() * Math.max(1, Number(bound)));
            };
            self.generateSeed = function (count) { return __legadoRandomBytes(Math.max(0, count | 0)); };
            return self;
          }
          var ByteBuffer = javaClass('ByteBuffer', {
            allocate: function (capacity) {
              var data = [];
              var size = Math.max(0, Number(capacity) | 0);
              for (var i = 0; i < size; i++) data.push(0);
              return ByteBuffer.wrap(data);
            },
            wrap: function (bytes) {
              var data = checkedBytes(bytes).slice(), position = 0, limit = data.length;
              return {
                array: function () { return data; },
                put: function (value) {
                  if (Array.isArray(value)) {
                    for (var i = 0; i < value.length; i++) data[position++] = value[i];
                    return this;
                  }
                  if (typeof value === 'string') {
                    var encoded = __legadoUTF8Bytes(value);
                    for (var j = 0; j < encoded.length; j++) data[position++] = encoded[j];
                    return this;
                  }
                  var byte = value & 0xff;
                  data[position++] = byte > 127 ? byte - 256 : byte;
                  return this;
                },
                get: function () { return data[position++]; },
                position: function (value) {
                  if (value == null) return position;
                  position = Math.max(0, Math.min(limit, value | 0));
                  return this;
                },
                limit: function (value) {
                  if (value == null) return limit;
                  limit = Math.max(0, Math.min(data.length, value | 0));
                  return this;
                },
                remaining: function () { return limit - position; },
                flip: function () { limit = position; position = 0; return this; },
                clear: function () { position = 0; limit = data.length; return this; }
              };
            }
          });
          var UUID = javaClass('UUID', {
            randomUUID: function () {
              return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (mark) {
                var random = Math.floor(Math.random() * 16);
                var value = mark === 'x' ? random : ((random & 3) | 8);
                return value.toString(16);
              });
            },
            fromString: function (value) { return NativeString(value); }
          });
          var Integer = javaClass('Integer', {
            MAX_VALUE: 2147483647,
            MIN_VALUE: -2147483648,
            parseInt: function (value, radix) {
              var parsed = parseInt(NativeString(value), radix == null ? 10 : radix);
              return isNaN(parsed) ? 0 : parsed | 0;
            },
            toString: function (value, radix) {
              var number = typeof value === 'number' ? value : parseInt(NativeString(value), 10);
              if (isNaN(number)) return 'NaN';
              return radix == null || radix === 10 ? NativeString(number) : number.toString(radix);
            },
            toHexString: function (value) { return (value >>> 0).toString(16); },
            valueOf: function (value) { return parseInt(NativeString(value), 10) | 0; }
          });
          var System = javaClass('System', {
            currentTimeMillis: function () { return Date.now(); },
            nanoTime: function () { return Date.now() * 1000000; },
            arraycopy: function (source, sourceIndex, target, targetIndex, length) {
              var copied = [];
              for (var i = 0; i < length; i++) copied.push(source[sourceIndex + i]);
              for (var j = 0; j < length; j++) target[targetIndex + j] = copied[j];
            },
            getProperty: function (name) { return NativeString(name) === 'line.separator' ? '\n' : ''; },
            getenv: function () { return null; },
            gc: function () {},
            out: { println: function (value) { if (typeof java.log === 'function') java.log(value == null ? 'null' : value); } }
          });
          var Charset = javaClass('Charset', {
            forName: function (name) {
              var normalized = normalizeCharset(NativeString(name));
              return { name: function () { return normalized; }, toString: function () { return normalized; } };
            },
            defaultCharset: function () {
              return { name: function () { return 'UTF-8'; }, toString: function () { return 'UTF-8'; } };
            },
            isSupported: function (name) {
              try { normalizeCharset(NativeString(name)); return true; } catch (error) { return false; }
            }
          });
          var StandardCharsets = Object.freeze({
            UTF_8: Charset.forName('UTF-8'),
            ISO_8859_1: Charset.forName('ISO-8859-1'),
            US_ASCII: Charset.forName('US-ASCII')
          });
          var URLDecoder = javaClass('URLDecoder', {
            decode: function (value, charset) {
              var text = NativeString(value).replace(/\+/g, '%20');
              try {
                return decodeURIComponent(text);
              } catch (error) {
                return text.replace(/%([0-9a-fA-F]{2})/g, function (_, hex) {
                  return NativeString.fromCharCode(parseInt(hex, 16));
                });
              }
            }
          });
          function JavaBigInteger(value, radix) {
            if (!(this instanceof JavaBigInteger)) return new JavaBigInteger(value, radix);
            var parsed;
            if (value instanceof JavaBigInteger) parsed = value.value;
            else if (typeof value === 'bigint') parsed = value;
            else if (typeof value === 'number') parsed = BigInt(Math.trunc(value));
            else {
              var text = NativeString(value == null ? '0' : value).replace(/\s+/g, '');
              if (text === '' || text === '+' || text === '-') text = '0';
              var base = radix == null ? 10 : Number(radix);
              var negative = text.charAt(0) === '-';
              var bodyText = (negative || text.charAt(0) === '+') ? text.slice(1) : text;
              if (base === 10) {
                parsed = BigInt((negative ? '-' : '') + bodyText);
              } else if ((base === 16 && /^0[xX]/.test(bodyText)) || (base === 2 && /^0[bB]/.test(bodyText)) ||
                         (base === 8 && /^0[oO]/.test(bodyText))) {
                parsed = BigInt((negative ? '-' : '') + bodyText);
              } else {
                var result = BigInt(0), bigBase = BigInt(base);
                for (var i = 0; i < bodyText.length; i++) {
                  var digit = parseInt(bodyText.charAt(i), 36);
                  if (isNaN(digit) || digit >= base) throw new Error('Invalid BigInteger: ' + text);
                  result = result * bigBase + BigInt(digit);
                }
                parsed = negative ? -result : result;
              }
            }
            this.value = parsed;
          }
          function toBigIntValue(value) {
            return value instanceof JavaBigInteger ? value.value
              : (typeof value === 'bigint' ? value : new JavaBigInteger(value).value);
          }
          function bigShift(value) {
            return BigInt(Math.max(0, Math.min(4096, Math.floor(Number(value) || 0))));
          }
          function bigMethod(name, fn) { JavaBigInteger.prototype[name] = fn; }
          bigMethod('add', function (other) { return new JavaBigInteger(this.value + toBigIntValue(other)); });
          bigMethod('subtract', function (other) { return new JavaBigInteger(this.value - toBigIntValue(other)); });
          bigMethod('multiply', function (other) { return new JavaBigInteger(this.value * toBigIntValue(other)); });
          bigMethod('divide', function (other) { return new JavaBigInteger(this.value / toBigIntValue(other)); });
          bigMethod('remainder', function (other) { return new JavaBigInteger(this.value % toBigIntValue(other)); });
          bigMethod('mod', function (other) {
            var divisor = toBigIntValue(other);
            if (divisor === BigInt(0)) throw new Error('BigInteger division by zero');
            var rest = this.value % divisor;
            if (rest < BigInt(0)) rest += divisor < BigInt(0) ? -divisor : divisor;
            return new JavaBigInteger(rest);
          });
          bigMethod('negate', function () { return new JavaBigInteger(-this.value); });
          bigMethod('abs', function () { return new JavaBigInteger(this.value < BigInt(0) ? -this.value : this.value); });
          bigMethod('and', function (other) { return new JavaBigInteger(this.value & toBigIntValue(other)); });
          bigMethod('or', function (other) { return new JavaBigInteger(this.value | toBigIntValue(other)); });
          bigMethod('xor', function (other) { return new JavaBigInteger(this.value ^ toBigIntValue(other)); });
          bigMethod('not', function () { return new JavaBigInteger(~this.value); });
          bigMethod('shiftLeft', function (count) { return new JavaBigInteger(this.value << bigShift(count)); });
          bigMethod('shiftRight', function (count) { return new JavaBigInteger(this.value >> bigShift(count)); });
          bigMethod('pow', function (exponent) {
            var value = toBigIntValue(exponent);
            if (value < BigInt(0)) throw new Error('BigInteger pow exponent must be non-negative');
            return new JavaBigInteger(this.value ** value);
          });
          bigMethod('compareTo', function (other) {
            var value = toBigIntValue(other);
            return this.value < value ? -1 : (this.value > value ? 1 : 0);
          });
          bigMethod('equals', function (other) { return other instanceof JavaBigInteger && other.value === this.value; });
          bigMethod('signum', function () { return this.value === BigInt(0) ? 0 : (this.value < BigInt(0) ? -1 : 1); });
          bigMethod('intValue', function () { return Number(BigInt.asIntN(32, this.value)); });
          bigMethod('longValue', function () { return Number(BigInt.asIntN(64, this.value)); });
          bigMethod('doubleValue', function () { return Number(this.value); });
          bigMethod('floatValue', function () { return Number(this.value); });
          bigMethod('bitLength', function () {
            var value = this.value < BigInt(0) ? -this.value - BigInt(1) : this.value;
            return value === BigInt(0) ? 0 : value.toString(2).length;
          });
          bigMethod('testBit', function (index) {
            return ((this.value >> BigInt(Math.max(0, Math.floor(Number(index) || 0)))) & BigInt(1)) === BigInt(1);
          });
          bigMethod('toString', function (radix) {
            var base = radix == null ? 10 : Number(radix);
            if (base === 10) return NativeString(this.value);
            if (!(base >= 2 && base <= 36)) throw new Error('Invalid BigInteger radix: ' + radix);
            var negative = this.value < BigInt(0);
            var value = negative ? -this.value : this.value;
            if (value === BigInt(0)) return '0';
            var bigBase = BigInt(base), digits = '0123456789abcdefghijklmnopqrstuvwxyz', out = '';
            while (value > BigInt(0)) {
              out = digits.charAt(Number(value % bigBase)) + out;
              value = value / bigBase;
            }
            return (negative ? '-' : '') + out;
          });
          bigMethod('toByteArray', function () {
            if (this.value === BigInt(0)) return [0];
            var negative = this.value < BigInt(0);
            var remaining = negative ? -this.value : this.value;
            var bytes = [];
            while (remaining > BigInt(0)) {
              bytes.unshift(Number(remaining & BigInt(255)));
              remaining = remaining >> BigInt(8);
            }
            if (negative) {
              for (var i = 0; i < bytes.length; i++) bytes[i] = 255 - bytes[i];
              var carry = 1;
              for (var j = bytes.length - 1; j >= 0; j--) {
                var sum = bytes[j] + carry;
                bytes[j] = sum & 255;
                carry = sum >> 8;
              }
              if ((bytes[0] & 128) === 0) bytes.unshift(255);
            } else if ((bytes[0] & 128) !== 0) {
              bytes.unshift(0);
            }
            return bytes.map(function (byte) { return byte > 127 ? byte - 256 : byte; });
          });
          JavaBigInteger.ZERO = new JavaBigInteger('0');
          JavaBigInteger.ONE = new JavaBigInteger('1');
          JavaBigInteger.TWO = new JavaBigInteger('2');
          JavaBigInteger.TEN = new JavaBigInteger('10');
          JavaBigInteger.valueOf = function (value) {
            return value instanceof JavaBigInteger ? value : new JavaBigInteger(value);
          };
          var BigInteger = javaClass('BigInteger', JavaBigInteger);

          function headerValuesFrom(rawHeaders, name) {
            var wanted = NativeString(name).toLowerCase(), values = [];
            for (var key in rawHeaders) {
              if (NativeString(key).toLowerCase() !== wanted) continue;
              var value = rawHeaders[key];
              if (Array.isArray(value)) {
                for (var i = 0; i < value.length; i++) values.push(NativeString(value[i]));
              } else if (value != null) {
                values.push(NativeString(value));
              }
            }
            return values;
          }
          function OkHttpRequestBuilder() {
            this.address = '';
            this.verb = 'GET';
            this.headers = {};
            this.payload = null;
          }
          OkHttpRequestBuilder.prototype.url = function (value) { this.address = NativeString(value); return this; };
          OkHttpRequestBuilder.prototype.get = function () { this.verb = 'GET'; return this; };
          OkHttpRequestBuilder.prototype.head = function () { this.verb = 'HEAD'; return this; };
          OkHttpRequestBuilder.prototype.post = function (body) {
            this.verb = 'POST';
            if (body == null) this.payload = '';
            else if (typeof body === 'string') this.payload = body;
            else if (Array.isArray(body)) this.payload = decodeBytes(body, 'UTF-8');
            else this.payload = NativeString(body);
            return this;
          };
          OkHttpRequestBuilder.prototype.addHeader = function (name, value) {
            this.headers[NativeString(name)] = NativeString(value);
            return this;
          };
          OkHttpRequestBuilder.prototype.header = function (name, value) {
            this.headers[NativeString(name)] = NativeString(value);
            return this;
          };
          OkHttpRequestBuilder.prototype.removeHeader = function (name) {
            delete this.headers[NativeString(name)];
            return this;
          };
          OkHttpRequestBuilder.prototype.build = function () {
            return { url: this.address, method: this.verb, headers: this.headers, body: this.payload };
          };
          function OkHttpRequest() {}
          OkHttpRequest.Builder = OkHttpRequestBuilder;
          function OkHttpResponseBody(text) {
            var raw = text == null ? '' : NativeString(text);
            this.string = function () { return raw; };
            this.bytes = function () { return __legadoUTF8Bytes(raw); };
            this.byteStream = function () { return new ByteArrayInputStream(__legadoUTF8Bytes(raw)); };
            this.close = function () {};
          }
          function OkHttpResponse(raw) {
            raw = raw || {};
            var headers = raw.headers || {};
            this.code = function () { return Number(raw.code) || 0; };
            this.message = function () { return NativeString(raw.message == null ? '' : raw.message); };
            this.isSuccessful = function () { var code = this.code(); return code >= 200 && code < 300; };
            this.header = function (name) {
              var values = headerValuesFrom(headers, name);
              return values.length ? values[0] : null;
            };
            this.headers = function (name) {
              return name == null ? headers : headerValuesFrom(headers, name);
            };
            this.body = function () { return new OkHttpResponseBody(raw.bodyText != null ? raw.bodyText : raw.body); };
            this.close = function () {};
          }
          function OkHttpCall(request) {
            this.execute = function () {
              var raw = java.__directRequest(NativeString(request.method || 'GET'), NativeString(request.url),
                request.body, request.headers || {}, 60000) || {};
              if (raw.error) throw new Error(NativeString(raw.error));
              return new OkHttpResponse(raw);
            };
            this.cancel = function () {};
          }
          function OkHttpClient() {
            if (!(this instanceof OkHttpClient)) return new OkHttpClient();
            this.newCall = function (request) { return new OkHttpCall(request); };
          }
          var HutoolDigestUtil = {
            md5: function (value) { return hutoolDigest('MD5', value, false); },
            md5Hex: function (value) { return hutoolDigest('MD5', value, true); },
            sha1: function (value) { return hutoolDigest('SHA-1', value, false); },
            sha1Hex: function (value) { return hutoolDigest('SHA-1', value, true); },
            sha256: function (value) { return hutoolDigest('SHA-256', value, false); },
            sha256Hex: function (value) { return hutoolDigest('SHA-256', value, true); },
            sha512: function (value) { return hutoolDigest('SHA-512', value, false); },
            sha512Hex: function (value) { return hutoolDigest('SHA-512', value, true); }
          };
          function hutoolDigest(algorithm, value, asHex) {
            var bytes = Array.isArray(value) ? checkedBytes(value)
              : (typeof value === 'string' ? encodeString(value, 'UTF-8') : encodeString(NativeString(value), 'UTF-8'));
            var digestBytes = __legadoDigest(algorithm, bytes);
            if (!Array.isArray(digestBytes) || !digestBytes.length) {
              throw new Error('Unsupported digest algorithm: ' + algorithm);
            }
            return asHex ? bytesToHex(digestBytes, false) : digestBytes;
          }
          var HutoolBase64 = {
            encode: function (value) {
              var bytes = Array.isArray(value) ? checkedBytes(value) : encodeString(NativeString(value), 'UTF-8');
              return __legadoBase64EncodeBytes(bytes);
            },
            encodeToString: function (value) { return HutoolBase64.encode(value); },
            decode: function (value) { return __legadoBase64DecodeBytes(NativeString(value)); },
            decodeStr: function (value) { return __legadoUTF8String(HutoolBase64.decode(value)); }
          };
          var TextUtils = {
            isEmpty: function (value) { return value == null || NativeString(value).length === 0; },
            isNotEmpty: function (value) { return !TextUtils.isEmpty(value); }
          };
          const Jsoup = javaClass('Jsoup', {parse: java.__parseDocument});
          delete java.__parseDocument;
          var JsoupParser = javaClass('Parser', {
            unescapeEntities: function (text, inAttribute) {
              return __legadoUnescapeEntities(NativeString(text == null ? '' : text), Boolean(inAttribute));
            }
          });
          var JsoupDocument = javaClass('Document', function Document() {});
          var JsoupElement = javaClass('Element', function Element() {});
          var OkHttpClientClass = javaClass('OkHttpClient', OkHttpClient);
          var OkHttpRequestClass = javaClass('Request', OkHttpRequest);
          var OkHttpResponseClass = javaClass('Response', OkHttpResponse);
          var HutoolBase64Class = javaClass('Base64', HutoolBase64);
          var HutoolDigestUtilClass = javaClass('DigestUtil', HutoolDigestUtil);
          var TextUtilsClass = javaClass('TextUtils', TextUtils);
          global.org = Object.freeze({jsoup: Object.freeze({
            Jsoup: Jsoup,
            parser: Object.freeze({Parser: JsoupParser}),
            nodes: Object.freeze({Document: JsoupDocument, Element: JsoupElement})
          })});
          global.Jsoup = Jsoup;
          var packages = {
            org: global.org,
            javax: {
              crypto: { Mac: Mac, Cipher: Cipher, spec: { SecretKeySpec: SecretKeySpec, IvParameterSpec: IvParameterSpec } },
              xml: { bind: { DatatypeConverter: DatatypeConverter } }
            },
            okhttp3: { OkHttpClient: OkHttpClientClass, Request: OkHttpRequestClass, Response: OkHttpResponseClass },
            cn: {
              hutool: {
                core: { codec: { Base64: HutoolBase64Class } },
                crypto: { digest: { DigestUtil: HutoolDigestUtilClass } }
              }
            },
            java: {
              math: { BigInteger: BigInteger },
              net: { URLEncoder: URLEncoder, URLDecoder: URLDecoder },
              lang: {
                String: JavaString,
                Thread: javaClass('Thread', { sleep: __legadoSleep }),
                StringBuilder: javaClass('StringBuilder', StringBuilder),
                Integer: Integer,
                System: System
              },
              util: {
                Base64: Base64,
                Arrays: Arrays,
                ArrayList: javaClass('ArrayList', ArrayList),
                HashMap: javaClass('HashMap', HashMap),
                LinkedHashMap: javaClass('LinkedHashMap', LinkedHashMap),
                UUID: UUID
              },
              security: { MessageDigest: javaClass('MessageDigest', MessageDigest), SecureRandom: javaClass('SecureRandom', SecureRandom) },
              io: {
                ByteArrayInputStream: javaClass('ByteArrayInputStream', ByteArrayInputStream),
                ByteArrayOutputStream: javaClass('ByteArrayOutputStream', ByteArrayOutputStream)
              },
              nio: { ByteBuffer: ByteBuffer, charset: { Charset: Charset, StandardCharsets: StandardCharsets } }
            },
            android: { util: { Base64: Base64 }, text: { TextUtils: TextUtilsClass } }
          };
          Object.freeze(packages.okhttp3);
          Object.freeze(packages.cn.hutool.core.codec);
          Object.freeze(packages.cn.hutool.core);
          Object.freeze(packages.cn.hutool.crypto.digest);
          Object.freeze(packages.cn.hutool.crypto);
          Object.freeze(packages.cn.hutool);
          Object.freeze(packages.cn);
          Object.freeze(packages.javax.crypto.spec);
          Object.freeze(packages.javax.crypto);
          Object.freeze(packages.javax.xml.bind);
          Object.freeze(packages.javax.xml);
          Object.freeze(packages.javax);
          Object.freeze(packages.java.net);
          Object.freeze(packages.java.lang);
          Object.freeze(packages.java.util);
          Object.freeze(packages.java.security);
          Object.freeze(packages.java.io);
          Object.freeze(packages.java.nio.charset);
          Object.freeze(packages.java.nio);
          Object.freeze(packages.java);
          Object.freeze(packages.android.util);
          Object.freeze(packages.android.text);
          Object.freeze(packages.android);
          global.Packages = Object.freeze(packages);
          if (typeof globalThis !== 'undefined') globalThis.android = packages.android;
          // Rhino 里 java 既是工具桥也是包根（new java.util.HashMap()），这里补上映射保持兼容。
          if (typeof java !== 'undefined' && java) {
            java.lang = packages.java.lang;
            java.util = packages.java.util;
            java.security = packages.java.security;
            java.io = packages.java.io;
            java.net = packages.java.net;
            java.nio = packages.java.nio;
            java.t2s = function (value) { return __legadoT2S(value == null ? '' : NativeString(value)); };
            java.s2t = function (value) { return __legadoS2T(value == null ? '' : NativeString(value)); };
            java.toNumChapter = function (value) { return __legadoToNumChapter(value == null ? '' : value); };
            java.openUrl = function (value) { __legadoOpenURL(value == null ? '' : NativeString(value)); };
            java.sleep = function (milliseconds) { __legadoSleep(Number(milliseconds) || 0); };
            java.base64Decoder = function (value) { return java.base64Decode(NativeString(value)); };
            java.refreshTocUrl = function () { return null; };
            java.reLoginView = function () { return null; };
            java.reUiView = function () { return null; };
            java.upLoginData = function () { return null; };
            java.getThemeConfig = function () { return {}; };
            java.searchBook = function () { return null; };
            java.showBrowser = function (url) {
              if (typeof java.startBrowser === 'function') return java.startBrowser(url == null ? '' : NativeString(url), '');
              return null;
            };
          }
          global.JavaImporter = Object.freeze(function () {
            var imported = Object.create(null);
            var allowedPackages = [packages.java.lang, packages.java.net, packages.java.util,
              packages.javax.crypto, packages.javax.crypto.spec, packages.javax.xml.bind,
              packages.android.util, packages.org.jsoup, packages.okhttp3,
              packages.cn.hutool.crypto.digest, packages.cn.hutool.core.codec];
            function addClass(value) {
              if (!value || typeof value.__javaSimpleName !== 'string') throw new TypeError('Unsupported Java class import');
              if (!Object.prototype.hasOwnProperty.call(imported, value.__javaSimpleName)) {
                Object.defineProperty(imported, value.__javaSimpleName, { value: value, enumerable: true });
              }
            }
            function addPackage(value) {
              if (allowedPackages.indexOf(value) < 0) throw new TypeError('Unsupported Java package import');
              Object.keys(value).forEach(function (name) {
                if (value[name] && typeof value[name].__javaSimpleName === 'string') addClass(value[name]);
              });
            }
            Object.defineProperty(imported, 'importPackage', { value: function () {
              for (var i = 0; i < arguments.length; i++) addPackage(arguments[i]);
            }});
            Object.defineProperty(imported, 'importClass', { value: function () {
              for (var i = 0; i < arguments.length; i++) addClass(arguments[i]);
            }});
            for (var index = 0; index < arguments.length; index++) {
              var value = arguments[index];
              if (allowedPackages.indexOf(value) >= 0) addPackage(value); else addClass(value);
            }
            return imported;
          });
        })(this);
        """#

    private static func numberedChapter(_ value: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(第)(.+?)(章)") else { return value }
        let fullRange = NSRange(value.startIndex..., in: value)
        guard let match = regex.firstMatch(in: value, range: fullRange), match.numberOfRanges == 4,
              let head = Range(match.range(at: 1), in: value),
              let number = Range(match.range(at: 2), in: value),
              let tail = Range(match.range(at: 3), in: value),
              let parsed = parseChapterNumber(String(value[number])) else { return value }
        return String(value[head]) + String(parsed) + String(value[tail])
    }

    private static func parseChapterNumber(_ raw: String) -> Int? {
        let normalized = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let compact = normalized.components(separatedBy: .whitespacesAndNewlines).joined()
        guard !compact.isEmpty else { return nil }
        if let value = Int(compact) { return value }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "贰": 2, "两": 2, "三": 3, "叁": 3,
            "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6, "陆": 6, "七": 7, "柒": 7,
            "八": 8, "捌": 8, "九": 9, "玖": 9
        ]
        let units: [Character: Int] = [
            "十": 10, "拾": 10, "百": 100, "佰": 100, "千": 1000, "仟": 1000,
            "万": 10_000, "萬": 10_000, "亿": 100_000_000, "億": 100_000_000
        ]
        let characters = Array(compact)
        if characters.count > 1, characters.allSatisfy({ digits[$0] != nil }) {
            var value = 0
            for character in characters { value = value * 10 + (digits[character] ?? 0) }
            return value
        }
        var total = 0
        var section = 0
        var number = 0
        for (index, character) in characters.enumerated() {
            if let digit = digits[character] {
                if index > 0, index == characters.count - 1,
                   let previous = units[characters[index - 1]], previous >= 100 {
                    section += digit * previous / 10
                } else {
                    number = number * 10 + digit
                }
                continue
            }
            guard let unit = units[character] else { return nil }
            if unit >= 10_000 {
                section = (section + number) * unit
                total += section
                section = 0
                number = 0
            } else {
                section += (number == 0 ? 1 : number) * unit
                number = 0
            }
        }
        return total + section + number
    }

    private static func formURLEncode(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._*"))
        return value.unicodeScalars.map { scalar in
            if scalar == " " { return "+" }
            if scalar.isASCII, allowed.contains(scalar) { return String(scalar) }
            return String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    private static func headerMap(_ value: Any?) -> [String: String] {
        if let values = value as? [String: String] { return values }
        if let values = value as? [String: Any] { return values.mapValues(stringify) }
        let text = stringify(value)
        guard let data = text.data(using: .utf8),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return values.mapValues(stringify)
    }

    private static func mergeCookieHeaders(_ stored: String, _ explicit: String) -> String {
        var order: [String] = []
        var values: [String: String] = [:]
        for header in [stored, explicit] {
            for part in header.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(in: .whitespaces)
                if values[name] == nil { order.append(name) }
                values[name] = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return order.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }
}

private protocol VariableBoxProxy: AnyObject {
    func get(_ key: String) -> String
    @discardableResult func put(_ key: String, _ value: String) -> String
}

private final class JSVariableBox: VariableBoxProxy {
    var values: [String: String]
    var rssState: RSSVariableState?
    var error: Error?
    var onError: ((Error) -> Void)?

    init(_ values: [String: String]) {
        self.values = values
    }

    func get(_ key: String) -> String { values[key] ?? getBig(key) ?? "" }

    func getBig(_ key: String) -> String? {
        do { return try rssState?.get(key) }
        catch { self.error = error; onError?(error); return nil }
    }

    func putVariable(_ key: String, _ value: String?) {
        guard rssState != nil else { values[key] = value; return }
        // Kotlin String.length counts UTF-16 code units, including both halves
        // of emoji, rather than Swift graphemes or UTF-8 bytes.
        if let value, value.utf16.count < 10_000 {
            rssState?.put(key, nil)
            values[key] = value
        } else {
            rssState?.put(key, value)
            values.removeValue(forKey: key)
        }
    }

    @discardableResult
    func put(_ key: String, _ value: String) -> String {
        putVariable(key, value)
        return value
    }
}

public final class BookSourceRuntimeStore: @unchecked Sendable {
    public static let shared = BookSourceRuntimeStore()

    private let lock = NSLock()
    private var values: [String: [String: String]] = [:]
    private let persistent = PersistentRuntimeCache.shared
    private var loginRevisions: [String: UInt64] = [:]

    public func loginRevision(for sourceID: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return loginRevisions[sourceID, default: 0]
    }

    public func bumpLoginRevision(for sourceID: String) {
        lock.lock()
        defer { lock.unlock() }
        persistent.put(webLoginGenerationKey(for: sourceID), value: UUID().uuidString)
        loginRevisions[sourceID, default: 0] &+= 1
    }

    func webLoginGeneration(for sourceID: String) -> String? {
        persistent.get(webLoginGenerationKey(for: sourceID))
    }

    private func webLoginGenerationKey(for sourceID: String) -> String {
        "webLoginGeneration_\(sourceID)"
    }

    public func get(sourceID: String, key: String) -> String {
        // Keep discovery controls under the key cleared by deleteSourceVariables.
        if key == "exploreInfoMap" { return persistent.get("infoMap_\(sourceID)") ?? "" }
        lock.lock()
        defer { lock.unlock() }
        if let value = values[sourceID]?[key] { return value }
        let cacheKey = persistentKey(sourceID: sourceID, key: key)
        let value = persistent.get(cacheKey) ?? ""
        if !value.isEmpty { values[sourceID, default: [:]][key] = value }
        return value
    }

    func saveExploreInfoMap(_ map: [String: String], sourceID: String, seconds: Int32 = 0) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        let value = map.isEmpty ? "" : String(decoding: data, as: UTF8.self)
        putExploreInfoMap(value, sourceID: sourceID, seconds: seconds)
    }

    private func putExploreInfoMap(_ value: String, sourceID: String, seconds: Int32) {
        let cacheKey = "infoMap_\(sourceID)"
        guard !value.isEmpty else { persistent.remove(cacheKey); return }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        persistent.put(cacheKey, value: value, deadline: seconds == 0 ? 0 : now + Int64(seconds) * 1_000)
    }

    public func put(sourceID: String, key: String, value: String) {
        if key == "exploreInfoMap" {
            putExploreInfoMap(value, sourceID: sourceID, seconds: 0)
            return
        }
        lock.lock()
        if (key == "loginInfo" || key == "loginHeader"), values[sourceID]?[key] != value {
            loginRevisions[sourceID, default: 0] &+= 1
        }
        values[sourceID, default: [:]][key] = value
        lock.unlock()
        persistent.put(persistentKey(sourceID: sourceID, key: key), value: value)
    }

    public func evict(sourceID: String) {
        lock.lock()
        values.removeValue(forKey: sourceID)
        loginRevisions.removeValue(forKey: sourceID)
        lock.unlock()
    }

    public func loginHeaders(sourceID: String) -> [String: String] {
        let value = get(sourceID: sourceID, key: "loginHeader")
        guard let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object.mapValues { String(describing: $0) }
    }

    private func persistentKey(sourceID: String, key: String) -> String {
        key == "loginHeader" ? "loginHeader_\(sourceID)" : "v_\(sourceID)_\(key)"
    }
}
