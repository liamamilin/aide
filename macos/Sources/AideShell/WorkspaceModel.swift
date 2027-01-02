import AideCore
import Foundation
import Observation

/// One tool call shown under the reply, so a step that failed or is still running is never invisible.
public struct ToolStep: Identifiable, Equatable {
    public enum State: Equatable { case running, succeeded, failed }
    public let id: String
    public let name: String
    public var state: State
    /// What the tool really returned (files, apps, notes, reminders), when it is something to show.
    public var result: ToolResult?
}

public enum ToolLabels {
    /// Short noun phrase for a finished-or-running step line.
    public static func title(_ name: String) -> String {
        switch name {
        case "find_apps": "查找应用"
        case "find_files": "查找文件"
        case "open_path": "打开"
        case "list_windows": "查看窗口"
        case "arrange_window": "调整窗口"
        case "create_note": "新建备忘录"
        case "list_notes": "查看备忘录"
        case "append_note": "追加备忘录"
        case "delete_note": "删除备忘录"
        case "create_reminder": "新建提醒"
        case "list_reminders": "查看提醒"
        case "complete_reminder": "完成提醒"
        case "delete_reminder": "删除提醒"
        case "bash": "运行命令"
        case "list_events": "查看日程"
        case "create_event": "新建日程"
        case "read_clipboard": "读取剪贴板"
        default: "使用工具"
        }
    }

    /// Lookups change nothing; every other tool does something that stays done after a cancel.
    public static func isLookup(_ name: String) -> Bool {
        name.hasPrefix("find_") || name.hasPrefix("list_") || name == "web_search" || name == "read_clipboard"
    }

    public static func running(_ name: String) -> String {
        switch name {
        case "find_apps": "正在查找应用…"
        case "find_files": "正在查找文件…"
        case "open_path": "正在打开…"
        case "list_windows", "arrange_window": "正在处理窗口…"
        case "create_note", "list_notes", "append_note", "delete_note": "正在操作备忘录…"
        case "create_reminder", "list_reminders", "complete_reminder", "delete_reminder": "正在操作提醒事项…"
        case "bash": "正在运行命令…"
        case "list_events", "create_event": "正在操作日历…"
        case "read_clipboard": "正在读取剪贴板…"
        default: "正在使用工具…"
        }
    }
}

public struct Turn: Identifiable, Equatable {
    public let id: String
    public let role: ChatMessage.Role
    public var content: String
    public var streaming = false
    public var stopped = false
    public var steps: [ToolStep] = []
    /// The screenshot sent with this question (local to this window session; history shows text only).
    public var imageURL: URL?
}

public struct ConversationGroup: Equatable {
    public let title: String
    public let items: [ConversationSummary]
}

public enum ConversationGrouping {
    /// Newest first: 今天 / 昨天 / 最近 7 天 / 更早. Input order is preserved inside a group.
    public static func group(_ items: [ConversationSummary], now: Date = Date(),
                             calendar: Calendar = .current) -> [ConversationGroup] {
        let startToday = calendar.startOfDay(for: now)
        let startYesterday = calendar.date(byAdding: .day, value: -1, to: startToday) ?? startToday
        let startWeek = calendar.date(byAdding: .day, value: -7, to: startToday) ?? startToday
        let buckets: [(String, (Date) -> Bool)] = [
            ("今天", { $0 >= startToday }),
            ("昨天", { $0 >= startYesterday && $0 < startToday }),
            ("最近 7 天", { $0 >= startWeek && $0 < startYesterday }),
            ("更早", { $0 < startWeek }),
        ]
        return buckets.compactMap { title, test in
            let members = items.filter { test($0.createdAt) }
            return members.isEmpty ? nil : ConversationGroup(title: title, items: members)
        }
    }
}

/// Workspace state: conversation list, the open conversation, and one in-flight reply.
@MainActor @Observable
public final class WorkspaceModel {
    public private(set) var conversations: [ConversationSummary] = []
    public private(set) var selectedID: Int?
    public private(set) var turns: [Turn] = []
    public private(set) var agents: [AgentInfo] = []
    public private(set) var models: [String] = []
    public private(set) var currentModel = ""
    public private(set) var isSending = false
    public private(set) var errorMessage: String?
    /// Subtle one-line status while a tool runs ("正在查找应用…"), or why this message ran without tools.
    public private(set) var activity: String?
    public private(set) var pendingConfirmation: ConfirmRequest?
    /// True when no model could be listed: Ollama is not running or has nothing installed.
    public private(set) var modelServiceUnavailable = false
    public private(set) var isCheckingModels = false
    /// Set after a manual re-check that still found nothing, so the click visibly did something.
    public private(set) var recheckFailed = false
    /// The current error can be fixed in Settings (wrong address, service down).
    public private(set) var errorOffersSettings = false
    public var onOpenSettings: () -> Void = {}
    /// Bumped whenever the composer should take keyboard focus (new chat, opened conversation).
    public private(set) var focusRequest = 0
    public var draft = ""
    /// A prepared screenshot waiting to be sent with the next message.
    public private(set) var attachment: URL?
    public var search = "" { didSet { if search != oldValue { Task { await reloadList() } } } }
    public var selectedAgentID: String?

    private let provider: WorkspaceProviding
    private var handle: RunHandle?
    private var generation = 0
    /// True once the current request has been handed to the core (before that, stopping can take it back).
    private var sentToCore = false
    private var pendingQuestion: (text: String, image: URL?)?

    /// Web search is off for every conversation until the person turns it on here, and needs a saved key.
    public private(set) var searchEnabled = false
    public private(set) var searchHasKey = false
    private let searcher: SearchProviding?

    /// The command line is off for every conversation until switched on, and needs a chosen folder.
    public private(set) var bashEnabled = false
    public private(set) var bashHasFolder = false
    private let shell: ShellProviding?

    public init(provider: WorkspaceProviding, search: SearchProviding? = nil, shell: ShellProviding? = nil) {
        self.provider = provider
        self.searcher = search
        self.shell = shell
    }

    public var bashAvailable: Bool { shell != nil }

    public func refreshShellStatus() async {
        guard let shell else { return }
        bashHasFolder = (try? await shell.shellStatus().usable) ?? false
        if !bashHasFolder { bashEnabled = false }
    }

    public func toggleBash() async {
        guard let shell else { return }
        if bashEnabled {
            bashEnabled = false
            if let id = selectedID { try? await shell.setBash(conversationID: id, enabled: false) }
            return
        }
        await refreshShellStatus()
        guard bashHasFolder else {
            errorMessage = "命令行需要先在设置的「命令行」页选择一个工作文件夹。"
            errorOffersSettings = true
            return
        }
        if let id = selectedID {
            do { try await shell.setBash(conversationID: id, enabled: true) }
            catch { errorMessage = "无法开启命令行"; return }
        }
        bashEnabled = true
    }

    public var searchAvailable: Bool { searcher != nil }

    public func refreshSearchStatus() async {
        guard let searcher else { return }
        searchHasKey = (try? await searcher.searchStatus().hasKey) ?? false
        if !searchHasKey { searchEnabled = false }
    }

    public func toggleSearch() async {
        guard let searcher else { return }
        if searchEnabled {
            searchEnabled = false
            if let id = selectedID { try? await searcher.setSearch(conversationID: id, enabled: false) }
            return
        }
        await refreshSearchStatus()
        guard searchHasKey else {
            errorMessage = "联网搜索需要先在设置的「联网搜索」页保存 API 密钥。"
            errorOffersSettings = true
            return
        }
        if let id = selectedID {
            do { try await searcher.setSearch(conversationID: id, enabled: true) }
            catch { errorMessage = "无法开启联网搜索"; return }
        }
        searchEnabled = true
    }

    public var title: String {
        conversations.first { $0.id == selectedID }.map { $0.title.isEmpty ? "新对话" : $0.title } ?? "新对话"
    }

    public func start() async {
        let before = generation
        async let list: Void = reloadList()
        await refreshSearchStatus()
        await refreshShellStatus()
        do {
            agents = try await provider.agents()
            selectedAgentID = selectedAgentID ?? agents.first?.id
            let list = try await provider.models()
            models = list.models
            currentModel = list.current
            modelServiceUnavailable = list.models.isEmpty
        } catch {
            errorMessage = "无法连接 Aide 核心"
        }
        await list
        // Resume the most recent conversation, unless the user (or a Quick Panel hand-off) already chose one.
        if generation == before, selectedID == nil, !isSending, turns.isEmpty, attachment == nil,
           let latest = conversations.first { await select(latest.id) }
    }

    /// Re-check the model service, e.g. after the person started Ollama or fixed the address in Settings.
    public func refreshModels(manual: Bool = false) async {
        if manual { isCheckingModels = true; recheckFailed = false }
        defer { isCheckingModels = false }
        guard let list = try? await provider.models() else { recheckFailed = manual; return }
        models = list.models
        currentModel = list.current
        modelServiceUnavailable = list.models.isEmpty
        recheckFailed = manual && list.models.isEmpty
        if manual { try? await Task.sleep(nanoseconds: 300_000_000) }   // long enough to see the check happen
    }

    public func reloadList() async {
        do { conversations = try await provider.conversations(query: search) }
        catch { errorMessage = "无法读取对话列表" }
    }

    public func newChat() {
        stop()
        generation += 1
        selectedID = nil
        searchEnabled = false
        bashEnabled = false
        turns = []
        errorMessage = nil
        activity = nil
        clearAttachment()
        focusRequest += 1
        Task { await reloadAgents() }
    }

    /// New chats just remember the choice; an open conversation switches agent for its next turn.
    public func chooseAgent(_ id: String) async {
        let previous = selectedAgentID
        selectedAgentID = id
        guard let conversation = selectedID, id != previous else { return }
        do { try await provider.setAgent(conversationID: conversation, agentID: id) }
        catch {
            selectedAgentID = previous
            errorMessage = "无法切换助手"
        }
    }

    /// Picks up agents created or removed in Settings; keeps the selection when it still exists.
    public func reloadAgents() async {
        guard let latest = try? await provider.agents() else { return }
        agents = latest
        if !latest.contains(where: { $0.id == selectedAgentID }) { selectedAgentID = latest.first?.id }
    }

    public func select(_ id: Int) async {
        guard id != selectedID else { return }
        stop()
        generation += 1
        let mine = generation
        do {
            let detail = try await provider.conversation(id: id)
            guard generation == mine else { return }
            selectedID = id
            selectedAgentID = detail.agentID
            searchEnabled = detail.search
            bashEnabled = detail.bash
            turns = detail.messages.map { message in
                // Lookup results shown when the answer was first given come back as the same openable items.
                let steps = message.toolResults.enumerated().compactMap { index, saved -> ToolStep? in
                    guard let result = ToolResults.parse(tool: saved.tool, output: saved.output) else { return nil }
                    return ToolStep(id: "m\(message.id)-\(index)", name: saved.tool, state: .succeeded, result: result)
                }
                return Turn(id: "m\(message.id)", role: message.role, content: message.content, steps: steps,
                            imageURL: message.images.first.map { URL(fileURLWithPath: $0) })
            }
            errorMessage = nil
            focusRequest += 1
        } catch {
            errorMessage = "无法打开这个对话"
        }
    }

    public func delete(_ id: Int) async {
        do {
            try await provider.deleteConversation(id: id)
            if selectedID == id { newChat() }
            await reloadList()
        } catch { errorMessage = "删除失败" }
    }

    public func choose(model: String) async {
        do { try await provider.selectModel(model); currentModel = model }
        catch { errorMessage = "切换模型失败" }
    }

    public static let defaultImagePrompt = "请看这张截图，说明其中的内容。"

    public var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil
    }

    public func send() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.isEmpty && attachment != nil ? Self.defaultImagePrompt : typed
        guard !text.isEmpty, !isSending else { return }
        draft = ""
        run(text, mode: .send)
    }

    /// Starts a fresh conversation around a screenshot and lets the person type the question.
    public func startScreenshotChat(_ image: URL) {
        newChat()
        attachment = image
    }

    /// Starts a fresh conversation and sends `text` immediately (e.g. ⌘↩ from the Quick Panel).
    public func startChat(sending text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        newChat()
        draft = trimmed
        send()
    }

    public func attach(_ image: URL) { attachment = image }

    public func clearAttachment() {
        if let attachment { try? FileManager.default.removeItem(at: attachment) }
        attachment = nil
    }

    /// The last answer can be asked for again, and the last question can be reworded, while nothing is running.
    public var canRedo: Bool {
        !isSending && selectedID != nil && turns.count >= 2 && turns.last?.role == .assistant
            && !turns.last!.streaming
    }

    public func regenerate() {
        guard canRedo, let question = turns.dropLast().last, question.role == .user else { return }
        turns.removeLast(2)
        run(question.content, mode: .regenerate)
    }

    /// Replaces the last question (and its answers) with `text` and asks again.
    public func editLast(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canRedo, !text.isEmpty else { return }
        turns.removeLast(2)
        run(text, mode: .edit)
    }

    public var lastQuestion: String? { canRedo ? turns.dropLast().last?.content : nil }

    private func run(_ text: String, mode: SendMode) {
        errorMessage = nil
        errorOffersSettings = false
        activity = nil
        pendingConfirmation = nil
        isSending = true
        generation += 1
        let mine = generation
        let images = (mode == .send ? attachment : nil).map { [$0] } ?? []
        turns.append(Turn(id: UUID().uuidString, role: .user, content: text, imageURL: images.first))
        if mode == .send { attachment = nil }
        let reply = Turn(id: UUID().uuidString, role: .assistant, content: "", streaming: true)
        turns.append(reply)
        sentToCore = false
        pendingQuestion = (text == Self.defaultImagePrompt && !images.isEmpty ? "" : text, images.first)
        Task {
            do {
                let conversationID = try await ensureConversation()
                guard generation == mine else { return }          // stopped while the conversation was being made
                sentToCore = true
                let handle = try await provider.send(conversationID: conversationID, text: text, mode: mode, images: images.map(\.path))
                guard generation == mine else { await handle.cancel(); await reloadList(); return }   // stopped before the run came back
                self.handle = handle
                if !handle.note.isEmpty { activity = handle.note }
                for await update in handle.updates where generation == mine { apply(update, to: reply.id) }
            } catch {
                guard generation == mine else { return }
                fail(Self.describe(error), removing: reply.id)
                // Nothing was started: give the question (and screenshot) back so it can be sent again.
                if let question = turns.lastIndex(where: { $0.role == .user }), turns[question].content == text {
                    turns.remove(at: question)
                }
                draft = text == Self.defaultImagePrompt && !images.isEmpty ? "" : text
                if mode == .send, let image = images.first { attachment = image }
            }
            if generation == mine { isSending = false; self.handle = nil; pendingConfirmation = nil }
            await reloadList()
        }
    }

    /// Answers the pending confirmation; the core runs the action only on an explicit approval.
    public func respond(approved: Bool) {
        guard let request = pendingConfirmation, let handle else { return }
        pendingConfirmation = nil
        Task { await handle.respond(request.id, approved) }
    }

    public func stop() {
        guard isSending else { return }
        guard handle != nil else { stopBeforeRunStarted(); return }
        let handle = self.handle
        self.handle = nil
        pendingConfirmation = nil
        if let handle { Task { await handle.cancel() } }
    }

    /// Stop pressed while the conversation is being created or the send has not come back yet. Retiring the
    /// generation drops everything the pending task would still do; a run that does start is cancelled the moment
    /// its handle arrives. A question that never left for the core goes back to the input box.
    private func stopBeforeRunStarted() {
        generation += 1
        isSending = false
        pendingConfirmation = nil
        activity = nil
        guard let reply = turns.lastIndex(where: { $0.role == .assistant && $0.streaming }) else { return }
        if sentToCore {
            turns[reply].streaming = false
            turns[reply].stopped = true
        } else {
            turns.removeSubrange((reply - 1)...reply)
            if let question = pendingQuestion { draft = question.text; if let image = question.image { attachment = image } }
        }
    }

    /// Open a conversation created elsewhere (e.g. "continue" from the Quick Panel).
    public func open(conversationID: Int) async {
        selectedID = nil
        await reloadList()
        await select(conversationID)
    }

    private func ensureConversation() async throws -> Int {
        if let selectedID { return selectedID }
        let id = try await provider.createConversation(agentID: selectedAgentID, seed: [])
        selectedID = id
        if searchEnabled { try? await searcher?.setSearch(conversationID: id, enabled: true) }
        if bashEnabled { try? await shell?.setBash(conversationID: id, enabled: true) }
        return id
    }

    private func apply(_ update: RunUpdate, to turnID: String) {
        guard let index = turns.firstIndex(where: { $0.id == turnID }) else { return }
        switch update {
        case .delta(let kind, let text):
            if kind == "content" { turns[index].content += text }
        case .tool(let callID, let name, let state, let status, let toolOutput):
            activity = state == "tool_finished" ? nil : ToolLabels.running(name)
            let outcome: ToolStep.State = state != "tool_finished" ? .running : (status == "succeeded" ? .succeeded : .failed)
            if let step = turns[index].steps.firstIndex(where: { $0.id == callID }) {
                turns[index].steps[step].state = outcome
                if outcome == .succeeded { turns[index].steps[step].result = ToolResults.parse(tool: name, output: toolOutput) }
            } else {
                turns[index].steps.append(ToolStep(id: callID, name: name, state: outcome,
                                                   result: outcome == .succeeded ? ToolResults.parse(tool: name, output: toolOutput) : nil))
            }
        case .confirm(let request):
            pendingConfirmation = request
        case .finished(let status, let text, let error, let code):
            activity = nil
            pendingConfirmation = nil
            turns[index].streaming = false
            switch status {
            case "succeeded": turns[index].content = text
            case "cancelled", "limited": turns[index].stopped = true
            default: fail(Self.describe(error, code: code), removing: turnID, offersSettings: Self.fixableInSettings(code))
            }
            isSending = false
        }
    }

    private static func describe(_ error: Error) -> String {
        if case CoreError.remote(_, let message) = error { return message }
        return "发送失败：\(error)"
    }

    private static func fixableInSettings(_ code: String) -> Bool { code == "connection" || code == "timeout" }

    private static func describe(_ error: String, code: String) -> String {
        if code == "core" { return "Aide 核心已退出，再发送一次会自动重启。" }
        return error.isEmpty ? "请求失败" : error
    }

    private func fail(_ message: String, removing turnID: String, offersSettings: Bool = false) {
        errorMessage = message
        errorOffersSettings = offersSettings
        isSending = false
        if let index = turns.firstIndex(where: { $0.id == turnID }), turns[index].content.isEmpty {
            turns.remove(at: index)
        } else if let index = turns.firstIndex(where: { $0.id == turnID }) {
            turns[index].streaming = false
            turns[index].stopped = true
        }
    }
}
