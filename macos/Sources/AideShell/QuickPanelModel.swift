import AideCore
import Foundation
import Observation

/// State machine behind the Quick Panel: pick an action for the selection, watch the result
/// stream in, then copy it and go back to where you were.
@MainActor @Observable
public final class QuickPanelModel {
    public enum Phase: Equatable {
        case loading
        case ready
        case noSelection
        case needsAccessibility
        case running
        case done
        case failed(String)
        case cancelled
    }

    public private(set) var phase: Phase = .loading
    public private(set) var selection = ""
    public private(set) var actions: [QuickAction] = []
    public private(set) var activeAction: QuickAction?
    public private(set) var output = ""
    public private(set) var isThinking = false
    public var highlighted = 0
    /// What the person types: a request ("打开备忘录"), with the selection as context when there is one.
    public var askText = ""
    public private(set) var steps: [ToolStep] = []
    public private(set) var pendingConfirmation: ConfirmRequest?
    /// Why this request ran without tools, or a similar one-line note.
    public private(set) var notice: String?
    /// The conversation a typed request created; ⌘↩ continues it in the Workspace.
    public private(set) var askedConversationID: Int?
    /// Bumped when the input field should take keyboard focus.
    public private(set) var focusRequest = 0

    private let provider: RunProviding
    private let asker: WorkspaceProviding?
    private var runTask: Task<Void, Never>?
    private var handle: RunHandle?
    private var generation = 0
    /// The request last sent from the field, shown as the header while it runs.
    public private(set) var lastAsk: String?

    /// Called when the panel should close; `restoreFocus` is false when the user is still reading.
    public var onClose: (_ copied: String?) -> Void = { _ in }
    /// ⌘↩ on a finished result: hand selection + answer to the Workspace as a new conversation.
    public var onContinue: (_ selection: String, _ action: QuickAction, _ answer: String) -> Void = { _, _, _ in }
    /// ⌘↩ after a typed request: open that conversation in the Workspace.
    public var onOpenConversation: (_ id: Int) -> Void = { _ in }
    /// ⌘↩ before a finished result: open the Workspace, optionally starting a chat with the typed request.
    public var onOpenWorkspace: (_ text: String?) -> Void = { _ in }

    /// `ask` runs typed requests through the normal conversation path (same core, tools and confirmations).
    public init(provider: RunProviding, ask: WorkspaceProviding? = nil) { self.provider = provider; asker = ask }

    /// Something already changed on the Mac before the request was stopped; stopping cannot undo it.
    public var keptChanges: Bool {
        steps.contains { $0.state == .succeeded && !ToolLabels.isLookup($0.name) }
    }

    public var isAsk: Bool { activeAction == nil && askedConversationID != nil }
    public var canAsk: Bool { asker != nil }
    public var hasTypedAsk: Bool { !askText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The input field is there: before anything runs, and again after a stop or a failure.
    public var acceptsTypedRequest: Bool {
        guard canAsk else { return false }
        switch phase {
        case .ready, .noSelection, .needsAccessibility, .cancelled, .failed: return true
        case .loading, .running, .done: return false
        }
    }

    public func present(_ capture: SelectionResult) async {
        cancelRun()
        let mine = generation
        actions = []
        output = ""
        activeAction = nil
        highlighted = 0
        askText = ""
        steps = []
        pendingConfirmation = nil
        notice = nil
        askedConversationID = nil
        lastAsk = nil
        focusRequest += 1
        switch capture {
        case .empty:
            selection = ""
            phase = .noSelection
        case .needsAccessibility:
            selection = ""
            phase = .needsAccessibility
        case .text(let text):
            selection = text
            phase = .loading
            do {
                let availableActions = try await provider.actions()
                guard isCurrent(mine) else { return }
                actions = availableActions
                phase = actions.isEmpty ? .failed("没有可用的快捷动作") : .ready
            } catch {
                guard isCurrent(mine) else { return }
                phase = .failed("无法连接 Aide 核心")
            }
        }
    }

    /// The hotkey pressed again while the panel is open, with something new selected: keep the action the
    /// person already chose and run it on the new text (to switch action, Esc first). With no action
    /// chosen yet, show the action list for the new selection.
    public func reselect(_ text: String) async {
        guard let action = activeAction else { await present(.text(text)); return }
        selection = text
        run(action)
    }

    public func moveHighlight(_ delta: Int) {
        guard phase == .ready, !actions.isEmpty else { return }
        highlighted = (highlighted + delta + actions.count) % actions.count
    }

    public func chooseHighlighted() { choose(index: highlighted) }

    public func choose(index: Int) {
        guard phase == .ready, actions.indices.contains(index) else { return }
        run(actions[index])
    }

    public func retry() {
        if let action = activeAction { run(action) } else if let text = lastAsk { startAsk(text) }
    }

    /// Return in the input field: run the typed request (the selection, if any, is its context).
    public func submitAsk() {
        let text = askText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptsTypedRequest, !text.isEmpty else { return }
        lastAsk = text
        startAsk(text)
    }

    private func startAsk(_ text: String) {
        guard let asker else { return }
        cancelRun()
        generation += 1
        let mine = generation
        activeAction = nil
        askedConversationID = nil
        askText = ""
        output = ""
        steps = []
        notice = nil
        pendingConfirmation = nil
        isThinking = false
        phase = .running
        let material = selection.isEmpty ? text : "\(text)\n\n选中的文字：\n\(selection)"
        runTask = Task {
            do {
                let id = try await asker.createConversation(agentID: nil, seed: [])
                guard await self.isCurrent(mine) else { return }          // stopped before anything was sent
                await MainActor.run { self.askedConversationID = id }
                let handle = try await asker.send(conversationID: id, text: material)
                guard await self.adopt(handle, for: mine) else { return }
                for await update in handle.updates {
                    await MainActor.run { if self.generation == mine { self.apply(update) } }
                }
            } catch {
                await MainActor.run {
                    if self.generation == mine { self.phase = .failed(Self.describe(error)) }
                }
            }
        }
    }

    private func isCurrent(_ mine: Int) -> Bool { generation == mine && !Task.isCancelled }

    /// Takes the run handle if this request is still the current one; if the person stopped or moved on while
    /// it was starting, the run it just got is cancelled at once.
    private func adopt(_ handle: RunHandle, for mine: Int) async -> Bool {
        guard isCurrent(mine) else { await handle.cancel(); return false }
        self.handle = handle
        if !handle.note.isEmpty { notice = handle.note }
        return true
    }

    /// Answers the pending confirmation; the core runs the action only on an explicit approval.
    public func respond(approved: Bool) {
        guard let request = pendingConfirmation, let handle else { return }
        pendingConfirmation = nil
        Task { await handle.respond(request.id, approved) }
    }

    private static func describe(_ error: Error) -> String {
        if case CoreError.remote(_, let message) = error { return message }
        return "无法启动：\(error)"
    }

    private func run(_ action: QuickAction) {
        cancelRun()
        generation += 1
        let mine = generation
        activeAction = action
        output = ""
        isThinking = false
        phase = .running
        runTask = Task { [provider, selection] in
            do {
                guard await self.isCurrent(mine) else { return }
                DebugLog.capture("run.start action=\(action.id) material[\(DebugLog.shape(selection))]")
                let handle = try await provider.start(actionID: action.id, material: selection)
                guard await self.adopt(handle, for: mine) else { return }
                for await update in handle.updates {
                    await MainActor.run { if self.generation == mine { self.apply(update) } }
                }
            } catch {
                await MainActor.run { if self.generation == mine { self.phase = .failed(Self.describe(error)) } }
            }
        }
    }

    private func apply(_ update: RunUpdate) {
        switch update {
        case .delta(let kind, let text):
            if kind == "content" { output += text; isThinking = false } else { isThinking = true }
        case .tool(let callID, let name, let state, let status, let toolOutput):
            let outcome: ToolStep.State = state != "tool_finished" ? .running : (status == "succeeded" ? .succeeded : .failed)
            if let index = steps.firstIndex(where: { $0.id == callID }) {
                steps[index].state = outcome
                if outcome == .succeeded { steps[index].result = ToolResults.parse(tool: name, output: toolOutput) }
            } else {
                steps.append(ToolStep(id: callID, name: name, state: outcome,
                                      result: outcome == .succeeded ? ToolResults.parse(tool: name, output: toolOutput) : nil))
            }
        case .confirm(let request):
            pendingConfirmation = request
        case .finished(let status, let text, let error, _):
            DebugLog.capture("run.finished status=\(status) answer[\(DebugLog.shape(text))]")
            isThinking = false
            pendingConfirmation = nil
            switch status {
            case "succeeded": output = text; phase = .done
            case "cancelled": phase = .cancelled
            case "limited": phase = output.isEmpty ? .failed(error) : .done   // partial text is still usable
            default: phase = .failed(error.isEmpty ? "请求失败" : error)
            }
        }
    }

    /// Esc: stop a running request first; otherwise close the panel.
    public func escape() {
        if pendingConfirmation != nil { respond(approved: false); return }   // declining is not cancelling
        if phase == .running {
            cancelRun()
            phase = .cancelled
        } else {
            generation += 1
            onClose(nil)
        }
    }

    public func continueInWorkspace() {
        guard phase == .done else { return }
        onDismissKeepingFocus()
        if let action = activeAction {
            onContinue(selection, action, output)
        } else if let id = askedConversationID {
            onOpenConversation(id)
        }
    }

    /// ⌘↩ before a result: close the panel without restoring the previous app and open the main Workspace.
    /// If the person already typed a request, hand it (with selection context, if any) to the Workspace to send.
    public func openInWorkspace() {
        switch phase {
        case .done:
            continueInWorkspace()
        case .noSelection, .needsAccessibility, .ready, .cancelled, .failed:
            let typed = askText.trimmingCharacters(in: .whitespacesAndNewlines)
            let material: String? = typed.isEmpty ? nil : (selection.isEmpty ? typed : "\(typed)\n\n选中的文字：\n\(selection)")
            askText = ""
            generation += 1
            onDismissKeepingFocus()
            onOpenWorkspace(material)
        case .loading, .running:
            break
        }
    }

    /// An item opened from a result card: the panel gets out of the way and the opened app keeps the focus.
    public var onDismissKeepingFocus: () -> Void = {}

    /// Return: once there is a result, copy it and close.
    public func confirm() {
        switch phase {
        case .ready where !askText.trimmingCharacters(in: .whitespaces).isEmpty: submitAsk()
        case .noSelection, .needsAccessibility: submitAsk()
        case .ready: chooseHighlighted()
        case .done: onClose(output)
        case .failed, .cancelled:
            // After a stop or a failure the field is back: a new question goes out, an empty field retries.
            if askText.trimmingCharacters(in: .whitespaces).isEmpty { retry() } else { submitAsk() }
        default: break
        }
    }

    /// Stops the current request and retires its generation, so nothing it still emits can reach the panel.
    private func cancelRun() {
        generation += 1
        runTask?.cancel()
        runTask = nil
        let handle = self.handle
        self.handle = nil
        if let handle { Task { await handle.cancel() } }
    }
}
