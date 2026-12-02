import DirectaTestSupport
@testable import DirectaKit
import Foundation
import Testing
import os

@testable import directa

/** `hook install` merges directa's session hook into a settings file the user
    owns and directa does not: `~/.claude/settings.json` holds every other hook,
    permission and preference the harness reads. The install writes the whole
    file back from what it read, so what the read does on a file it cannot parse
    decides whether the merge is a merge or a replacement. */
@Suite(.temporaryTree) struct HarnessSettingsTests {
    /** Stands in for a real adapter so these exercise the shared load/write pair
        rather than either harness's key layout. */
    private struct StubAdapter: HarnessAdapter {
        let name = "stub"
        let settingsURL: URL
        func install(cliPath: String) throws -> String { "" }
        func uninstall() throws -> String { "" }
        func hookState() -> HarnessHookState { .harnessAbsent }
    }

    private func inScratch(_ body: (StubAdapter) throws -> Void) throws {
        let dir = try TemporaryTree.directory(named: "harness-settings")
        try body(StubAdapter(settingsURL: dir.appending(path: "settings.json")))
    }

    /** Stands in for a harness whose settings file directa must refuse. */
    private struct FailingAdapter: HarnessAdapter {
        let name = "failing"
        let settingsURL: URL
        func install(cliPath: String) throws -> String { "" }
        func uninstall() throws -> String {
            throw WireError(code: .configInvalid, hint: "h", message: "nope")
        }
        func hookState() -> HarnessHookState { .harnessAbsent }
    }

    @Test func aMissingFileSeedsAnEmptyMerge() throws {
        try inScratch { adapter in
            let loaded = try adapter.loadSettings()
            #expect(loaded.isEmpty)
        }
    }

    /** Zero bytes is a seed rather than a loss: there is nothing in the file to
        erase, and refusing would strand anyone whose editor left one behind. */
    @Test func anEmptyFileSeedsAnEmptyMerge() throws {
        try inScratch { adapter in
            try Data().write(to: adapter.settingsURL)
            let loaded = try adapter.loadSettings()
            #expect(loaded.isEmpty)
        }
    }

    @Test func anExistingObjectLoadsWholeSoTheMergeKeepsIt() throws {
        try inScratch { adapter in
            try Data(#"{"permissions":{"allow":["Bash"]},"model":"opus"}"#.utf8)
                .write(to: adapter.settingsURL)
            let loaded = try adapter.loadSettings()
            #expect(loaded.count == 2)
            #expect(loaded["model"] as? String == "opus")
        }
    }

    /** The regression that matters. Before the refusal this returned `[:]`, and
        the caller wrote that back as the whole file: every unrelated setting in
        it was gone, reported as a successful install. */
    @Test(arguments: [
        #"{"model": "opus","#,  // truncated by a partial write
        #"["not", "an", "object"]"#,  // valid JSON, wrong top level
        "not json at all",
    ])
    func aFilePresentButUnparseableIsRefusedRatherThanReplaced(contents: String) throws {
        try inScratch { adapter in
            try Data(contents.utf8).write(to: adapter.settingsURL)
            #expect(throws: WireError.self) { try adapter.loadSettings() }
            /** The refusal is only worth anything if the file is still there
                afterwards, so assert the bytes, not just the throw. */
            let after = try String(contentsOf: adapter.settingsURL, encoding: .utf8)
            #expect(after == contents)
        }
    }

    /** Whoever hits this is looking at a file directa declined to touch, so the
        message has to name the file, say why directa stopped, and leave them a
        command to rerun. */
    @Test func theRefusalNamesTheFileAndWhatToDo() throws {
        try inScratch { adapter in
            try Data("nope".utf8).write(to: adapter.settingsURL)
            let error = #expect(throws: WireError.self) { try adapter.loadSettings() }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains(adapter.settingsURL.path) == true)
            #expect(error?.hint == "run: directa hook install")
        }
    }

    @Test func aWriteRoundTripsThroughTheLoad() throws {
        try inScratch { adapter in
            try adapter.writeSettings(["hooks": ["SessionStart": []], "keep": "me"])
            let loaded = try adapter.loadSettings()
            #expect(loaded["keep"] as? String == "me")
        }
    }

    private func inScratchDir(_ body: (URL) throws -> Void) throws {
        try body(try TemporaryTree.directory(named: "harness-real"))
    }

    /** Install then uninstall leaves the file byte-for-byte as it started, and
        preserves an unrelated setting throughout: the round trip must not clobber
        what the user owns. */
    @Test func claudeInstallThenUninstallRestoresAndKeepsOtherSettings() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            try Data(#"{"model":"opus"}"#.utf8).write(to: settings)
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)

            let cliPath = dir.appending(path: "bin/directa").path
            _ = try adapter.install(cliPath: cliPath)
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == cliPath)
                #expect(!exists)  // a path under the scratch dir that we never create
            } else {
                Issue.record("expected the hook to read as installed")
            }
            let afterInstall = try adapter.loadSettings()
            #expect(afterInstall["model"] as? String == "opus")

            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(adapter.hookState() == .notInstalled)
            let afterUninstall = try adapter.loadSettings()
            #expect(afterUninstall["model"] as? String == "opus")
            /** The whole `hooks` key is gone once it held only directa's hook, so
                the file is back to just what the user had. */
            #expect(afterUninstall["hooks"] == nil)
        }
    }

    @Test func claudeUninstallWithoutAHookIsANoOp() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            try Data(#"{"model":"opus"}"#.utf8).write(to: settings)
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)
            let summary = try adapter.uninstall()
            #expect(summary.contains("not present"))
            #expect(try adapter.loadSettings()["model"] as? String == "opus")
        }
    }

    @Test func claudeUninstallKeepsAForeignHookInTheSameEntry() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "SessionStart": [
                        [
                            "hooks": [
                                ["command": "/x/directa hook claude-session-start", "type": "command"],
                                ["command": "/other/tool run", "type": "command"],
                            ],
                            "matcher": "startup",
                        ]
                    ]
                ]
            ])
            _ = try adapter.uninstall()
            let loaded = try adapter.loadSettings()
            let entries = (loaded["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]]
            let commands =
                (entries?.first?["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
                ?? []
            #expect(commands == ["/other/tool run"])
        }
    }

    @Test func cursorInstallThenUninstallRoundTrips() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = CursorAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            _ = try adapter.install(cliPath: cliPath)
            if case .installed(let path, _) = adapter.hookState() {
                #expect(path == cliPath)
            } else {
                Issue.record("expected the cursor hook to read as installed")
            }
            _ = try adapter.uninstall()
            #expect(adapter.hookState() == .notInstalled)
        }
    }

    @Test func antigravityInstallThenUninstallRestoresAndKeepsOtherSettings() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            try Data(#"{"other-tool":{"PostToolUse":[]}}"#.utf8).write(to: settings)
            let adapter = AntigravityAdapter(settingsURLOverride: settings)

            let cliPath = dir.appending(path: "bin/directa").path
            _ = try adapter.install(cliPath: cliPath)
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == cliPath)
                #expect(!exists)
            } else {
                Issue.record("expected the antigravity hook to read as installed")
            }
            let afterInstall = try adapter.loadSettings()
            #expect(afterInstall["other-tool"] != nil)
            #expect(afterInstall["directa"] != nil)

            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(adapter.hookState() == .notInstalled)
            let afterUninstall = try adapter.loadSettings()
            #expect(afterUninstall["other-tool"] != nil)
            #expect(afterUninstall["directa"] == nil)
        }
    }

    @Test func antigravityUninstallWithoutAHookIsANoOp() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            try Data(#"{"other-tool":{"PostToolUse":[]}}"#.utf8).write(to: settings)
            let adapter = AntigravityAdapter(settingsURLOverride: settings)
            let summary = try adapter.uninstall()
            #expect(summary.contains("not present"))
            #expect(try adapter.loadSettings()["other-tool"] != nil)
        }
    }

    @Test func antigravityUninstallKeepsAForeignHookInSameGroup() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = AntigravityAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "directa": [
                    "PreInvocation": [
                        ["command": "/x/directa hook antigravity-session-start", "type": "command"],
                        ["command": "/other/tool run", "type": "command"],
                    ]
                ]
            ])
            _ = try adapter.uninstall()
            let loaded = try adapter.loadSettings()
            let directa = loaded["directa"] as? [String: Any]
            let entries = directa?["PreInvocation"] as? [[String: Any]]
            let commands = entries?.compactMap { $0["command"] as? String } ?? []
            #expect(commands == ["/other/tool run"])
        }
    }

    @Test func antigravityRepairHookPath() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = AntigravityAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "directa": [
                    "PreInvocation": [
                        ["command": "/old/path/directa hook antigravity-session-start", "type": "command"]
                    ]
                ]
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            if case .installed(let path, _) = adapter.hookState() {
                #expect(path == newPath)
            } else {
                Issue.record("expected the repaired hook to read as installed")
            }
        }
    }

    @Test func grokInstallThenUninstallRestoresAndKeepsOtherSettings() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"keep":true}"#.utf8).write(to: settings)
            let sibling = dir.appending(path: "rules/other.md")
            try FileManager.default.createDirectory(
                at: sibling.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("leave me\n".utf8).write(to: sibling)
            let adapter = GrokAdapter(settingsURLOverride: settings)

            let cliPath = dir.appending(path: "bin/directa").path
            _ = try adapter.install(cliPath: cliPath)
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == cliPath)
                #expect(!exists)
            } else {
                Issue.record("expected the grok hook to read as installed")
            }
            let afterInstall = try adapter.loadSettings()
            #expect(afterInstall["keep"] as? Bool == true)
            let hooks = afterInstall["hooks"] as? [String: Any]
            for event in GrokAdapter.registeredEvents {
                let groups = hooks?[event] as? [[String: Any]]
                #expect(groups?.count == 1)
                #expect(groups?.first?["matcher"] == nil)
                let handlers = groups?.first?["hooks"] as? [[String: Any]]
                #expect(handlers?.first?["timeout"] as? Int == 10)
                #expect((handlers?.first?["command"] as? String)?.hasSuffix(" hook grok-post-tool") == true)
            }
            #expect(hooks?["SessionStart"] == nil)
            #expect(hooks?["SessionEnd"] == nil)
            #expect(hooks?["PostCompact"] == nil)
            #expect(hooks?["Stop"] == nil)
            let rules = try String(contentsOf: adapter.rulesURL, encoding: .utf8)
            #expect(rules.contains("directa ensure"))
            #expect(rules.contains("`directa context`"))
            #expect(!rules.contains("<directa-servers>"))

            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(adapter.hookState() == .notInstalled)
            #expect(!FileManager.default.fileExists(atPath: adapter.rulesURL.path))
            let afterUninstall = try adapter.loadSettings()
            #expect(afterUninstall["keep"] as? Bool == true)
            #expect(afterUninstall["hooks"] == nil)
            let siblingAfter = try String(contentsOf: sibling, encoding: .utf8)
            #expect(siblingAfter == "leave me\n")
        }
    }

    @Test func grokUninstallWithoutAHookIsANoOp() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"keep":true}"#.utf8).write(to: settings)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            try FileManager.default.createDirectory(
                at: adapter.rulesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("user rule\n".utf8).write(to: adapter.rulesURL)
            let summary = try adapter.uninstall()
            #expect(summary.contains("not present"))
            #expect(try adapter.loadSettings()["keep"] as? Bool == true)
            let leftover = try String(contentsOf: adapter.rulesURL, encoding: .utf8)
            #expect(leftover == "user rule\n")
        }
    }

    @Test func grokUninstallKeepsAForeignHookInTheSameEntry() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "SessionStart": [
                        [
                            "hooks": [
                                ["command": "/x/directa hook grok-session-start", "type": "command"],
                                ["command": "/other/tool run", "type": "command"],
                            ]
                        ]
                    ]
                ]
            ])
            _ = try adapter.uninstall()
            let loaded = try adapter.loadSettings()
            let entries = (loaded["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]]
            let commands =
                (entries?.first?["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
                ?? []
            #expect(commands == ["/other/tool run"])
        }
    }

    @Test func grokRepairHookPath() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let oldHandler: [String: Any] = [
                "command": "/old/path/directa hook grok-session-start", "type": "command",
            ]
            try adapter.writeSettings([
                "hooks": [
                    "PostToolUse": [["hooks": [oldHandler]]],
                ]
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            if case .installed(let path, _) = adapter.hookState() {
                #expect(path == newPath)
            } else {
                Issue.record("expected the repaired hook to read as installed")
            }
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            #expect(hooks?["SessionStart"] == nil)
        }
    }

    @Test func standingInstructionWriteIsStaticInstructionOnly() throws {
        try inScratchDir { dir in
            let url = dir.appending(path: "rules/directa.md")
            try HarnessStandingInstruction.write(to: url)
            let body = try String(contentsOf: url, encoding: .utf8)
            #expect(body.contains(HarnessStandingInstruction.preamble))
            #expect(!body.contains("<directa-servers>"))
            try HarnessStandingInstruction.remove(at: url)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func grokUninstallDeletesAFileThatHeldOnlyDirectaHooks() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            _ = try adapter.install(cliPath: dir.appending(path: "bin/directa").path)
            #expect(FileManager.default.fileExists(atPath: settings.path))
            _ = try adapter.uninstall()
            #expect(!FileManager.default.fileExists(atPath: settings.path))
            #expect(!FileManager.default.fileExists(atPath: adapter.rulesURL.path))
        }
    }

    @Test func grokInstallIsIdempotentWhenRegisteredEventsAlreadyMatch() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            let handler: [String: Any] = [
                "command": "\(cliPath) hook grok-post-tool", "type": "command",
            ]
            var events: [String: Any] = [:]
            for event in GrokAdapter.registeredEvents {
                events[event] = [["hooks": [handler]]]
            }
            try adapter.writeSettings(["hooks": events])
            let summary = try adapter.install(cliPath: cliPath)
            #expect(summary.contains("already installed"))
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            for event in GrokAdapter.registeredEvents {
                #expect((hooks?[event] as? [[String: Any]])?.count == 1)
            }
            #expect(hooks?["Stop"] == nil)
            #expect(FileManager.default.fileExists(atPath: adapter.rulesURL.path))
        }
    }

    @Test func grokInstallUpgradesASessionStartOnlyHook() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            try adapter.writeSettings([
                "hooks": [
                    "SessionStart": [
                        [
                            "hooks": [
                                ["command": "\(cliPath) hook grok-session-start", "type": "command"]
                            ]
                        ]
                    ]
                ]
            ])
            #expect(adapter.hookState() == .notInstalled)
            let summary = try adapter.install(cliPath: cliPath)
            #expect(summary.contains("installed"))
            #expect(!summary.contains("already"))
            if case .installed(let path, _) = adapter.hookState() {
                #expect(path == cliPath)
            } else {
                Issue.record("expected the upgraded hook to read as installed")
            }
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            for event in GrokAdapter.registeredEvents {
                let commands =
                    ((hooks?[event] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?
                    .compactMap { $0["command"] as? String } ?? []
                #expect(commands.contains("\(cliPath) hook grok-post-tool"))
            }
            #expect(hooks?["SessionStart"] == nil)
        }
    }

    @Test func grokHookStateRequiresPostToolUse() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let legacy = "\(dir.appending(path: "bin/directa").path) hook grok-session-start"
            let command = "\(dir.appending(path: "bin/directa").path) hook grok-post-tool"
            let legacyGroup: [[String: Any]] = [["hooks": [["command": legacy, "type": "command"]]]]
            let group: [[String: Any]] = [["hooks": [["command": command, "type": "command"]]]]
            try adapter.writeSettings(["hooks": ["PreToolUse": legacyGroup]])
            #expect(adapter.hookState() == .notInstalled)
            try adapter.writeSettings(["hooks": ["PostToolUse": group]])
            if case .installed = adapter.hookState() {
            } else {
                Issue.record("expected PostToolUse to read as installed")
            }
        }
    }

    @Test func grokHookEventParse() {
        #expect(GrokHookEvent.parse("pre_tool_use") == .preToolUse)
        #expect(GrokHookEvent.parse("PRE_TOOL_USE") == .preToolUse)
        #expect(GrokHookEvent.parse("user_prompt_submit") == .userPromptSubmit)
        #expect(GrokHookEvent.parse(nil) == .unspecified)
        #expect(GrokHookEvent.parse("session_start") == .leftover)
        #expect(GrokHookEvent.parse("stop") == .leftover)
        #expect(GrokHookEvent.parse("post_tool_use") == .postToolUse)
    }

    /** Payload shapes copied from the vendor docs: Claude Code's SessionStart
        example (code.claude.com/docs/en/hooks, "SessionStart input") and
        Cursor's sessionStart input over its common base
        (cursor.com/docs/hooks, "Common schema" and "sessionStart"). */
    @Test(arguments: [
        (
            #"{"session_id":"abc123","transcript_path":"/Users/me/.claude/projects/x/abc123.jsonl","cwd":"/Users/me/code/app","hook_event_name":"SessionStart","source":"startup","model":"claude-opus-5"}"#,
            true
        ),
        (
            #"{"session_id":"abc123","transcript_path":"/t.jsonl","cwd":"/p","hook_event_name":"SessionStart","source":"compact"}"#,
            true
        ),
        (
            #"{"conversation_id":"c1","generation_id":"g1","model":"claude-opus-5","model_id":"claude-opus-5","model_params":[],"hook_event_name":"sessionStart","cursor_version":"3.14.2","workspace_roots":["/Users/me/code/app"],"user_email":null,"transcript_path":null,"session_id":"c1","is_background_agent":false,"composer_mode":"agent"}"#,
            false
        ),
        (#"{"cursor_version":"1.7.2"}"#, false),
        ("", true),
        ("not json", true),
        ("[1,2]", true),
    ])
    func claudeHookStandsDownOnlyUnderCursor(payload: String, emits: Bool) {
        let parsed = HookPayload.parse(Data(payload.utf8))
        #expect(HookPayloadGate.claudeHookShouldEmit(parsed, cursorHookInstalled: { true }) == emits)
        /** Without directa's own Cursor hook, the claude hook is the only
            source of the block in a Cursor session, so it always speaks. */
        #expect(HookPayloadGate.claudeHookShouldEmit(parsed, cursorHookInstalled: { false }))
    }

    /** A `cursor_version` of any type, `null` included, is still Cursor. */
    @Test(arguments: [#"{"cursor_version":null}"#, #"{"cursor_version":3}"#, #"{"cursor_version":{}}"#])
    func anyCursorVersionValueCounts(payload: String) {
        #expect(
            !HookPayloadGate.claudeHookShouldEmit(
                HookPayload.parse(Data(payload.utf8)), cursorHookInstalled: { true }))
    }

    /** Cursor's settings file is read only for a payload that came from
        Cursor, so a Claude Code session start never pays for it. */
    @Test func theCursorSettingsAreReadOnlyForACursorPayload() {
        let claude = HookPayload.parse(Data(#"{"cwd":"/p","hook_event_name":"SessionStart"}"#.utf8))
        #expect(
            HookPayloadGate.claudeHookShouldEmit(
                claude,
                cursorHookInstalled: {
                    Issue.record("read Cursor's settings for a Claude Code payload")
                    return true
                }))
    }

    /** The call number restarts every message, so the step count is what
        decides a boundary. A missing count is one past the stored count. */
    @Test func antigravityBoundaryFollowsTheStepCountNotTheCallNumber() {
        let first = HookPayload.parse(Data(#"{"invocationNum":3,"initialNumSteps":0}"#.utf8))
        #expect(AntigravityAdapter.isBoundary(payload: first, prior: nil))
        let later = HookPayload.parse(Data(#"{"invocationNum":0,"initialNumSteps":5}"#.utf8))
        #expect(!AntigravityAdapter.isBoundary(payload: later, prior: 0))
        #expect(AntigravityAdapter.notedSteps(payload: later, prior: 0) == 5)
        let omitted = HookPayload.parse(Data(#"{"invocationNum":1}"#.utf8))
        #expect(AntigravityAdapter.notedSteps(payload: omitted, prior: 5) == 6)
        #expect(!AntigravityAdapter.isBoundary(payload: omitted, prior: 5))
        let compacted = HookPayload.parse(Data(#"{"initialNumSteps":2}"#.utf8))
        #expect(AntigravityAdapter.isBoundary(payload: compacted, prior: 6))
        let garbage = HookPayload.parse(Data("garbage".utf8))
        #expect(AntigravityAdapter.isBoundary(payload: garbage, prior: nil))
    }

    @Test func sessionKeyStaysInsideOnePathComponent() {
        #expect(HookSnapshotStore.sessionKey(nil) == HookSnapshotStore.fallbackKey)
        #expect(HookSnapshotStore.sessionKey("..") == HookSnapshotStore.fallbackKey)
        #expect(HookSnapshotStore.sessionKey("ok-id_1.2") == "ok-id_1.2")
        #expect(!HookSnapshotStore.sessionKey("../../etc/passwd").contains("/"))
        let long = String(repeating: "a", count: 200)
        #expect(HookSnapshotStore.sessionKey(long).count == HookSnapshotStore.maxKeyLength)
        #expect(HookSnapshotStore.fileKey(scope: "antigravity", session: "..") == "antigravity-nosession")
    }

    /** A Claude Code subagent shares its parent's `session_id` and adds `agent_id`;
        the record file separates them with `+`, which sanitizing removes from
        both ids, so a session id cannot pose as a session and an agent. */
    @Test func claudeRecordsAreKeyedOnSessionAndAgent() {
        func key(_ json: String, environment: [String: String] = [:]) -> String {
            ClaudeCodeAdapter.conversationFileKey(
                payload: HookPayload.parse(Data(json.utf8)), environment: environment)
        }
        #expect(key(#"{"session_id":"s1"}"#) == "claude-s1")
        #expect(key(#"{"session_id":"s1","agent_id":"a1"}"#) == "claude-s1+a1")
        #expect(key(#"{"session_id":"s1","agent_id":"a2"}"#) == "claude-s1+a2")
        #expect(key(#"{"session_id":"s1","agent_id":""}"#) == "claude-s1")
        #expect(key(#"{"session_id":"s1","agent_id":7}"#) == "claude-s1")
        #expect(key(#"{"session_id":"s1","agent_id":"../x"}"#) == "claude-s1+..x")
        #expect(
            key(#"{"agent_id":"a1"}"#, environment: ["CLAUDE_CODE_SESSION_ID": "env1"])
                == "claude-env1+a1")
        #expect(key(#"{"session_id":"s1-a1"}"#) != key(#"{"session_id":"s1","agent_id":"a1"}"#))
        #expect(
            CursorAdapter.conversationFileKey(
                payload: HookPayload.parse(Data(#"{"conversation_id":"c1","agent_id":"a1"}"#.utf8)))
                == "cursor-c1")
    }

    /** One wrong-typed field reads as absent without costing the others. */
    @Test func aWrongTypedFieldDoesNotFailTheWholePayload() {
        let payload = HookPayload.parse(
            Data(#"{"cwd":7,"invocationNum":"x","workspace":"flat","workspace_roots":[1],"workspaceRoot":"/r"}"#.utf8))
        #expect(
            payload
                == HookPayload.parse(Data(#"{"workspaceRoot":"/r"}"#.utf8)))
        #expect(payload?.workspaceRoot == "/r")
        #expect(payload?.cwd == nil)
    }

    /** Each hook's stdout, byte for byte: sorted keys, slashes unescaped. */
    @Test func hookOutputsEncodeTheHarnessShapes() throws {
        func text(_ value: some Encodable) throws -> String {
            String(decoding: try #require(HookOutput.encoded(value)), as: UTF8.self)
        }
        #expect(try text(HookOutput.Antigravity(injectSteps: [])) == #"{"injectSteps":[]}"#)
        #expect(
            try text(HookOutput.Antigravity(injectSteps: [.init(ephemeralMessage: "a/b")]))
                == #"{"injectSteps":[{"ephemeralMessage":"a/b"}]}"#)
        #expect(
            try text(
                HookOutput.AdditionalContext(
                    hookSpecificOutput: .init(additionalContext: "a/b", hookEventName: "SessionStart")))
                == #"{"hookSpecificOutput":{"additionalContext":"a/b","hookEventName":"SessionStart"}}"#)
        #expect(try text(HookOutput.Cursor(additionalContext: "a/b")) == #"{"additional_context":"a/b"}"#)
    }

    @Test func grokInstallStripsALeftoverStopHook() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            try adapter.writeSettings([
                "hooks": [
                    "SessionStart": [
                        [
                            "hooks": [
                                ["command": "\(cliPath) hook grok-session-start", "type": "command"]
                            ]
                        ]
                    ],
                    "Stop": [
                        [
                            "hooks": [
                                ["command": "\(cliPath) hook grok-session-start", "type": "command"],
                                ["command": "/other/tool run", "type": "command"],
                            ]
                        ]
                    ],
                ]
            ])
            let summary = try adapter.install(cliPath: cliPath)
            #expect(summary.contains("installed"))
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            for event in GrokAdapter.registeredEvents {
                #expect((hooks?[event] as? [[String: Any]])?.count == 1)
            }
            #expect(hooks?["SessionStart"] == nil)
            let stopCommands =
                ((hooks?["Stop"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?
                .compactMap { $0["command"] as? String } ?? []
            #expect(stopCommands == ["/other/tool run"])
        }
    }

    @Test func grokInstallStripsALeftoverStopHookWhenAlreadyInstalled() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            let handler: [String: Any] = [
                "command": "\(cliPath) hook grok-post-tool", "type": "command",
            ]
            var events: [String: Any] = [
                "Stop": [
                    [
                        "hooks": [
                            ["command": "\(cliPath) hook grok-session-start", "type": "command"]
                        ]
                    ]
                ]
            ]
            for event in GrokAdapter.registeredEvents {
                events[event] = [["hooks": [handler]]]
            }
            try adapter.writeSettings(["hooks": events])
            let summary = try adapter.install(cliPath: cliPath)
            #expect(summary.contains("leftover hook removed"))
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            #expect(hooks?["Stop"] == nil)
            #expect(hooks?["SessionStart"] == nil)
        }
    }

    @Test func grokInstallStripsLeftoverSessionStartWhenAlreadyInstalled() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks/directa.json")
            try FileManager.default.createDirectory(
                at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let adapter = GrokAdapter(settingsURLOverride: settings)
            let cliPath = dir.appending(path: "bin/directa").path
            let handler: [String: Any] = [
                "command": "\(cliPath) hook grok-post-tool", "type": "command",
            ]
            var events: [String: Any] = [
                "SessionStart": [[
                    "hooks": [["command": "\(cliPath) hook grok-session-start", "type": "command"]]
                ]]
            ]
            for event in GrokAdapter.registeredEvents {
                events[event] = [["hooks": [handler]]]
            }
            try adapter.writeSettings(["hooks": events])
            let summary = try adapter.install(cliPath: cliPath)
            #expect(summary.contains("leftover hook removed"))
            let hooks = try adapter.loadSettings()["hooks"] as? [String: Any]
            #expect(hooks?["SessionStart"] == nil)
            for event in GrokAdapter.registeredEvents {
                #expect((hooks?[event] as? [[String: Any]])?.count == 1)
            }
        }
    }

    /** OpenCode merges opencode.json and opencode.jsonc with a later file's
        `instructions` array replacing an earlier file's, so the round trip has
        to preserve foreign entries and never touch the file that loses. */
    @Test func opencodeInstallThenUninstallRestoresAndKeepsOtherSettings() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            try Data(
                #"{"$schema":"https://opencode.ai/config.json","model":"claude-sonnet-4-5"}"#
                    .utf8
            ).write(to: settings)
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)

            _ = try adapter.install(cliPath: "")
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == adapter.instructionsFileURL.path)
                #expect(exists)
            } else {
                Issue.record("expected the opencode wiring to read as installed")
            }
            let afterInstall = try adapter.loadSettings()
            #expect(afterInstall["model"] as? String == "claude-sonnet-4-5")
            #expect(afterInstall["instructions"] as? [String] == [adapter.instructionsEntry])
            let managed = try String(contentsOf: adapter.instructionsFileURL, encoding: .utf8)
            #expect(managed.contains("`directa context`"))
            #expect(!managed.contains("<directa-servers>"))

            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(adapter.hookState() == .notInstalled)
            #expect(!FileManager.default.fileExists(atPath: adapter.instructionsFileURL.path))
            let afterUninstall = try adapter.loadSettings()
            #expect(afterUninstall["model"] as? String == "claude-sonnet-4-5")
            #expect(afterUninstall["instructions"] == nil)
        }
    }

    @Test func opencodeInstallIsIdempotentAndRefreshesTheManagedFile() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings(["instructions": [adapter.instructionsEntry]])
            try HarnessStandingInstruction.write(to: adapter.instructionsFileURL)
            try Data("stale\n".utf8).write(to: adapter.instructionsFileURL)

            let summary = try adapter.install(cliPath: "")
            #expect(summary.contains("already installed"))
            #expect(
                try adapter.loadSettings()["instructions"] as? [String]
                    == [adapter.instructionsEntry])
            let managed = try String(contentsOf: adapter.instructionsFileURL, encoding: .utf8)
            #expect(managed == HarnessStandingInstruction.preamble + "\n")
        }
    }

    @Test func opencodeInstallKeepsForeignInstructions() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings(["instructions": ["CONTRIBUTING.md", "docs/*.md"]])
            _ = try adapter.install(cliPath: "")
            #expect(
                try adapter.loadSettings()["instructions"] as? [String]
                    == ["CONTRIBUTING.md", "docs/*.md", adapter.instructionsEntry])
        }
    }

    @Test func opencodeInstallRefusesANonArrayInstructionsAndLeavesItAlone() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            let contents = #"{"instructions":"CONTRIBUTING.md"}"#
            try Data(contents.utf8).write(to: settings)
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            let error = #expect(throws: WireError.self) { try adapter.install(cliPath: "") }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains("not an array of paths") == true)
            let after = try String(contentsOf: settings, encoding: .utf8)
            #expect(after == contents)
            #expect(!FileManager.default.fileExists(atPath: adapter.instructionsFileURL.path))
        }
    }

    /** A comment-bearing opencode.jsonc is legal for OpenCode and unreadable
        for JSONSerialization, so the install refuses instead of rewriting the
        file without its comments. */
    @Test func opencodeInstallRefusesACommentedJsoncAndLeavesItAlone() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            let contents = """
                {
                  // the user's own note
                  "model": "claude-sonnet-4-5",
                }
                """
            try Data(contents.utf8).write(to: settings)
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            let error = #expect(throws: WireError.self) { try adapter.install(cliPath: "") }
            #expect(error?.code == .configInvalid)
            #expect(error?.message.contains("JSONC") == true)
            #expect(error?.message.contains("directa.md") == true)
            let after = try String(contentsOf: settings, encoding: .utf8)
            #expect(after == contents)
            #expect(!FileManager.default.fileExists(atPath: adapter.instructionsFileURL.path))
        }
    }

    /** The winner's `instructions` array replaces the losing file's on merge,
        so entries effective from opencode.json must move into the array the
        jsonc write carries, or landing the entry would deactivate them. */
    @Test func opencodeInstallCarriesShadowedEntriesIntoTheWinner() throws {
        try inScratchDir { dir in
            let winner = dir.appending(path: "opencode.jsonc")
            let loser = dir.appending(path: "opencode.json")
            try Data(#"{"instructions":["CONTRIBUTING.md"]}"#.utf8).write(to: loser)
            let adapter = OpenCodeAdapter(settingsURLOverride: winner)

            _ = try adapter.install(cliPath: "")
            #expect(
                try adapter.loadSettings()["instructions"] as? [String]
                    == ["CONTRIBUTING.md", adapter.instructionsEntry])
            let losingAfter = try String(contentsOf: loser, encoding: .utf8)
            #expect(losingAfter == #"{"instructions":["CONTRIBUTING.md"]}"#)

            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            /** The carried entries stay; only directa's entry goes. */
            #expect(try adapter.loadSettings()["instructions"] as? [String] == ["CONTRIBUTING.md"])
        }
    }

    @Test func opencodeUninstallDropsTheKeyAndAFileThatHeldOnlyDirecta() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "instructions": ["CONTRIBUTING.md", adapter.instructionsEntry],
                "model": "claude-sonnet-4-5",
            ])
            _ = try adapter.uninstall()
            /** The foreign entry stays; only directa's goes. */
            #expect(
                try adapter.loadSettings()["instructions"] as? [String] == ["CONTRIBUTING.md"])
            #expect(try adapter.loadSettings()["model"] as? String == "claude-sonnet-4-5")

            try adapter.writeSettings(["instructions": [adapter.instructionsEntry]])
            _ = try adapter.uninstall()
            /** The file held only directa's entry, so it is directa's litter. */
            #expect(!FileManager.default.fileExists(atPath: settings.path))
        }
    }

    @Test func opencodeUninstallWithoutAnEntryRemovesOnlyAStaleManagedFile() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "opencode.jsonc")
            try Data(#"{"model":"claude-sonnet-4-5"}"#.utf8).write(to: settings)
            let adapter = OpenCodeAdapter(settingsURLOverride: settings)
            try HarnessStandingInstruction.write(to: adapter.instructionsFileURL)

            let summary = try adapter.uninstall()
            #expect(summary.contains("not present"))
            #expect(summary.contains("stale managed instructions file"))
            #expect(!FileManager.default.fileExists(atPath: adapter.instructionsFileURL.path))
            #expect(try adapter.loadSettings()["model"] as? String == "claude-sonnet-4-5")

            let again = try adapter.uninstall()
            #expect(again.contains("not present"))
        }
    }

    @Test func opencodeHookStateFollowsTheArrayThatWinsTheMerge() throws {
        try inScratchDir { dir in
            let winner = dir.appending(path: "opencode.jsonc")
            let loser = dir.appending(path: "opencode.json")
            let adapter = OpenCodeAdapter(settingsURLOverride: winner)

            /** The winner's array replaces the losing file's on merge: an
                entry in opencode.json is invisible once opencode.jsonc holds a
                key. */
            try Data(#"{"instructions":["other.md"]}"#.utf8).write(to: winner)
            try Data("{\"instructions\":[\"\(adapter.instructionsEntry)\"]}".utf8)
                .write(to: loser)
            #expect(adapter.hookState() == .notInstalled)

            /** With no key in the winner, the losing file's array is the
                effective one, so ours there reads as installed (broken, since
                the managed file is absent). */
            try FileManager.default.removeItem(at: winner)
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == adapter.instructionsFileURL.path)
                #expect(!exists)
            } else {
                Issue.record("expected the opencode wiring to read as installed")
            }

            /** The winner carrying ours decides, with the managed file present. */
            try Data(
                "{\"instructions\":[\"\(adapter.instructionsEntry)\",\"other.md\"]}".utf8
            ).write(to: winner)
            try HarnessStandingInstruction.write(to: adapter.instructionsFileURL)
            if case .installed(let path, let exists) = adapter.hookState() {
                #expect(path == adapter.instructionsFileURL.path)
                #expect(exists)
            } else {
                Issue.record("expected the opencode wiring to read as installed")
            }

            /** The managed file going missing reads as a broken install, the
                same signal every other adapter reports. */
            try HarnessStandingInstruction.remove(at: adapter.instructionsFileURL)
            if case .installed(_, let exists) = adapter.hookState() {
                #expect(!exists)
            } else {
                Issue.record("expected the opencode wiring to read as installed")
            }
        }
    }

    @Test func opencodeHookStateReportsNotInstalledWhenTheConfigDirectoryExists() throws {
        let dir = try TemporaryTree.directory(named: "oc-home").appending(path: ".config/opencode")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settings = dir.appending(path: "opencode.jsonc")
        let adapter = OpenCodeAdapter(settingsURLOverride: settings)
        #expect(adapter.harnessPresent)
        #expect(adapter.hookState() == .notInstalled)
    }

    /** The entry references the managed file tilde-relative under the home so
        it never collides with a same-named project file and survives a synced
        config; anywhere else keeps the absolute form. */
    @Test func opencodeInstructionsEntryIsTildeRelativeUnderHome() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let managed = OpenCodeWiring.managedFileURL(inHome: home)
        #expect(
            OpenCodeWiring.instructionsEntry(forManagedFileAt: managed)
                == "~/.config/opencode/" + OpenCodeWiring.managedFileName)
        let scratch = URL(fileURLWithPath: "/var/empty/directa-oc-entry/directa.md")
        #expect(OpenCodeWiring.instructionsEntry(forManagedFileAt: scratch) == scratch.path)
    }

    /** A set OPENCODE_CONFIG_DIR changes how OpenCode merges its globals, so
        install refuses instead of silently wiring a surface the harness may
        not honor. */
    @Test func opencodeInstallRefusesWhenTheConfigDirectoryIsOverridden() {
        #expect(OpenCodeAdapter.wiringRefusal(configDirectoryOverride: nil) == nil)
        #expect(OpenCodeAdapter.wiringRefusal(configDirectoryOverride: "") == nil)
        let refusal = OpenCodeAdapter.wiringRefusal(configDirectoryOverride: "/tmp/oc-config")
        #expect(refusal?.code == .configInvalid)
        #expect(refusal?.message.contains("OPENCODE_CONFIG_DIR") == true)
        #expect(refusal?.message.contains("/tmp/oc-config/directa.md") == true)
    }

    @Test func opencodeConfigDirectoryHonorsAnXDGOverride() {
        let home = URL(fileURLWithPath: "/Users/test")
        #expect(
            OpenCodeWiring.configDirectory(home: home, xdgConfigHome: nil)
                == home.appending(path: ".config/opencode"))
        #expect(
            OpenCodeWiring.configDirectory(home: home, xdgConfigHome: "")
                == home.appending(path: ".config/opencode"))
        #expect(
            OpenCodeWiring.configDirectory(home: home, xdgConfigHome: "/xdg/config")
                == URL(fileURLWithPath: "/xdg/config/opencode"))
    }

    /** The one merge rule both the adapter and the app share: the first
        existing config file (winner first) holding the key decides, an
        unparseable file is skipped (OpenCode reads the JSONC we cannot), and a
        schema-invalid key leaves nothing effective. */
    @Test func opencodeEffectiveInstructionsFollowsTheWinnerAndSkipsTheUnreadable() throws {
        try inScratchDir { dir in
            #expect(OpenCodeWiring.effectiveInstructions(inDirectory: dir) == nil)

            try Data(#"{"instructions":["a"]}"#.utf8).write(
                to: dir.appending(path: "opencode.json"))
            let jsonOnly = OpenCodeWiring.effectiveInstructions(inDirectory: dir)
            #expect(jsonOnly?.file == dir.appending(path: "opencode.json"))
            #expect(jsonOnly?.entries == ["a"])

            try Data(#"{"instructions":["b"]}"#.utf8).write(
                to: dir.appending(path: "opencode.jsonc"))
            #expect(OpenCodeWiring.effectiveInstructions(inDirectory: dir)?.entries == ["b"])

            try Data(#"{"instructions":5}"#.utf8).write(
                to: dir.appending(path: "opencode.jsonc"))
            #expect(OpenCodeWiring.effectiveInstructions(inDirectory: dir) == nil)

            try Data("{ // comment }".utf8).write(to: dir.appending(path: "opencode.jsonc"))
            let skipped = OpenCodeWiring.effectiveInstructions(inDirectory: dir)
            #expect(skipped?.entries == ["a"])
        }
    }

    /** A refusal from one harness must not discard the others: their files are
        already rewritten when the throw lands, so the batch collects. */
    @Test func anUninstallBatchCollectsFailuresInsteadOfAborting() throws {
        try inScratchDir { dir in
            let good = StubAdapter(settingsURL: dir.appending(path: "a.json"))
            let bad = FailingAdapter(settingsURL: dir.appending(path: "b.json"))
            let result = HarnessBatch.run([good, bad, good]) { try $0.uninstall() }
            #expect(result.summaries.count == 2)
            #expect(result.failures == [HarnessBatchResult.Failure(message: "nope", name: "failing")])
            #expect(result.succeeded == [good.name, good.name])
        }
    }

    /** The one report both commands fail with: what succeeded, each failure
        with its cause, and the rerun command as a literal hint. */
    @Test func aBatchWithFailuresReportsBothHalvesPerVerb() {
        var result = HarnessBatchResult()
        #expect(result.failure(verb: .install) == nil)
        result.succeeded = ["claude", "grok"]
        result.failures = [HarnessBatchResult.Failure(message: "unreadable", name: "cursor")]
        #expect(
            result.failure(verb: .install)
                == WireError(
                    code: .internalError, hint: "run: directa hook install",
                    message:
                        "hook install finished with errors; installed claude, grok. Failed: cursor (unreadable) Fix each cause and rerun directa hook install."
                ))
        result.succeeded = []
        #expect(
            result.failure(verb: .uninstall)
                == WireError(
                    code: .internalError, hint: "run: directa hook uninstall",
                    message:
                        "hook uninstall finished with errors. Failed: cursor (unreadable) Fix each cause and rerun directa hook uninstall."
                ))
    }

    @Test func anUnknownHarnessNamesTheSupportedOnesPerVerb() {
        let stub = DetectableStub(name: "claude", settingsURL: URL(fileURLWithPath: "/a"), state: .notInstalled)
        guard case .failure(let uninstall) = HarnessBatch.adapter(named: "x", in: [stub], verb: .uninstall) else {
            Issue.record("expected an unknown harness to fail")
            return
        }
        #expect(
            uninstall
                == WireError(
                    code: .usage, hint: "run: directa hook uninstall --harness <name>",
                    message: "unknown harness 'x' (supported: claude)"))
        guard case .success(let found) = HarnessBatch.adapter(named: "claude", in: [stub], verb: .install) else {
            Issue.record("expected a known harness to resolve")
            return
        }
        #expect(found.name == "claude")
    }

    /** Stands in for a harness whose detection state and install outcome are
        both controllable, for `HookInstall.resolveTargets` and `HarnessBatch`. */
    private struct DetectableStub: HarnessAdapter {
        var installError: WireError?
        var installSummary: String = ""
        let name: String
        let settingsURL: URL
        var state: HarnessHookState
        func install(cliPath: String) throws -> String {
            if let installError { throw installError }
            return installSummary
        }
        func uninstall() throws -> String { "" }
        func hookState() -> HarnessHookState { state }
    }

    /** `hook install` with no `--harness` installs every harness `hookState()`
        reads as present, skipping (never touching) one that reads
        `.harnessAbsent`. */
    @Test func resolveTargetsWithNoHarnessInstallsOnlyDetectedOnes() {
        let claude = DetectableStub(name: "claude", settingsURL: URL(fileURLWithPath: "/a"), state: .notInstalled)
        let cursor = DetectableStub(name: "cursor", settingsURL: URL(fileURLWithPath: "/b"), state: .harnessAbsent)
        let grok = DetectableStub(
            name: "grok", settingsURL: URL(fileURLWithPath: "/c"),
            state: .installed(path: "/x", pathExists: true))
        guard case .success(let resolved) = HookInstall.resolveTargets(
            harness: nil, adapters: [claude, cursor, grok])
        else {
            Issue.record("expected resolveTargets to succeed")
            return
        }
        #expect(resolved.install.map(\.name) == ["claude", "grok"])
        #expect(resolved.skipped.map(\.name) == ["cursor"])
    }

    @Test func resolveTargetsFailsUsageWhenNothingIsDetected() {
        let absent = DetectableStub(name: "a", settingsURL: URL(fileURLWithPath: "/a"), state: .harnessAbsent)
        guard case .failure(let error) = HookInstall.resolveTargets(harness: nil, adapters: [absent])
        else {
            Issue.record("expected resolveTargets to fail")
            return
        }
        #expect(error.code == .usage)
        #expect(error.message.contains("no supported harness detected on this machine"))
        #expect(error.message.contains("(checked: a)"))
    }

    /** An explicit `--harness` is unconditional: it installs even a harness
        this machine has never run, the same as every prior version did. */
    @Test func resolveTargetsWithAnExplicitHarnessIgnoresDetection() {
        let absent = DetectableStub(name: "a", settingsURL: URL(fileURLWithPath: "/a"), state: .harnessAbsent)
        guard case .success(let resolved) = HookInstall.resolveTargets(harness: "a", adapters: [absent])
        else {
            Issue.record("expected resolveTargets to succeed")
            return
        }
        #expect(resolved.install.map(\.name) == ["a"])
        #expect(resolved.skipped.isEmpty)
    }

    @Test func resolveTargetsFailsUsageForAnUnknownExplicitHarness() {
        guard case .failure(let error) = HookInstall.resolveTargets(harness: "bogus", adapters: [])
        else {
            Issue.record("expected resolveTargets to fail")
            return
        }
        #expect(error.code == .usage)
        #expect(error.hint == "run: directa hook install --harness <name>")
        #expect(
            error.message
                == "unknown harness 'bogus' (supported: ; adding one: CONTRIBUTING.md)")
    }

    @Test func anInstallBatchCollectsFailuresInsteadOfAborting() {
        let good = DetectableStub(
            installSummary: "installed good", name: "good", settingsURL: URL(fileURLWithPath: "/g"),
            state: .notInstalled)
        let bad = DetectableStub(
            installError: WireError(code: .configInvalid, message: "nope"), name: "bad",
            settingsURL: URL(fileURLWithPath: "/b"), state: .notInstalled)
        let result = HarnessBatch.run([good, bad, good]) { try $0.install(cliPath: "/bin/directa") }
        #expect(result.summaries == ["installed good", "installed good"])
        #expect(result.failures == [HarnessBatchResult.Failure(message: "nope", name: "bad")])
    }

    /** `hookState()` reads a settings file, so the detection pass asks each
        adapter once. */
    @Test func resolveTargetsAsksEachAdapterForItsStateOnce() {
        struct Counting: HarnessAdapter {
            let calls: OSAllocatedUnfairLock<Int>
            let name = "counted"
            let settingsURL = URL(fileURLWithPath: "/c")
            func install(cliPath: String) throws -> String { "" }
            func uninstall() throws -> String { "" }
            func hookState() -> HarnessHookState {
                calls.withLock { $0 += 1 }
                return .notInstalled
            }
        }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        _ = HookInstall.resolveTargets(harness: nil, adapters: [Counting(calls: calls)])
        #expect(calls.withLock { $0 } == 1)
    }

    /** OpenCode's own preference order decides which global config file wins:
        jsonc over json over the legacy config.json, and opencode.jsonc is what
        OpenCode seeds on a fresh machine. */
    @Test func opencodeSettingsURLFollowsTheHarnessPreferenceOrder() throws {
        let root = try TemporaryTree.path(named: "oc-pref")
        let home = root.appending(path: "home")
        let dir = OpenCodeWiring.configDirectory(home: home)

        #expect(
            OpenCodeWiring.settingsURL(inHome: home) == dir.appending(path: "opencode.jsonc"))

        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appending(path: "opencode.json"))
        #expect(
            OpenCodeWiring.settingsURL(inHome: home) == dir.appending(path: "opencode.json"))

        try Data("{}".utf8).write(to: dir.appending(path: "opencode.jsonc"))
        #expect(
            OpenCodeWiring.settingsURL(inHome: home) == dir.appending(path: "opencode.jsonc"))

        try FileManager.default.removeItem(at: dir.appending(path: "opencode.jsonc"))
        try FileManager.default.removeItem(at: dir.appending(path: "opencode.json"))
        try Data("{}".utf8).write(to: dir.appending(path: "config.json"))
        #expect(
            OpenCodeWiring.settingsURL(inHome: home) == dir.appending(path: "config.json"))
    }

    @Test func hookStateIsAbsentWhenTheHarnessDirectoryIsMissing() throws {
        let missing = try TemporaryTree.path(named: "absent").appending(path: "settings.json")
        let adapter = ClaudeCodeAdapter(settingsURLOverride: missing)
        #expect(adapter.hookState() == .harnessAbsent)
        let antigravityMissing = try TemporaryTree.path(named: "ag-absent").appending(path: "config/hooks.json")
        let agAdapter = AntigravityAdapter(settingsURLOverride: antigravityMissing)
        #expect(agAdapter.hookState() == .harnessAbsent)
        let grokMissing = try TemporaryTree.path(named: "grok-absent").appending(path: "hooks/directa.json")
        let grokAdapter = GrokAdapter(settingsURLOverride: grokMissing)
        #expect(grokAdapter.hookState() == .harnessAbsent)
        let opencodeMissing = try TemporaryTree.path(named: "oc-absent")
            .appending(path: ".config/opencode/opencode.jsonc")
        let ocAdapter = OpenCodeAdapter(settingsURLOverride: opencodeMissing)
        #expect(ocAdapter.hookState() == .harnessAbsent)
    }

    @Test func hookStateReportsNotInstalledWhenAntigravityHomeDirectoryExists() throws {
        let dir = try TemporaryTree.directory(named: "ag-home")
        let settings = dir.appending(path: "config/hooks.json")
        let agAdapter = AntigravityAdapter(settingsURLOverride: settings)
        #expect(agAdapter.hookState() == .notInstalled)
    }

    @Test func hookStateReportsNotInstalledWhenGrokHomeDirectoryExists() throws {
        let dir = try TemporaryTree.directory(named: "grok-home")
        let settings = dir.appending(path: "hooks/directa.json")
        let grokAdapter = GrokAdapter(settingsURLOverride: settings)
        #expect(grokAdapter.hookState() == .notInstalled)
    }

    private func sessionCwd(_ json: String, environment: [String: String] = [:]) -> String {
        HookSessionCwd.resolve(HookPayload.parse(Data(json.utf8)), environment: environment)
    }

    @Test func sessionCwdResolvesAntigravityWorkspacePaths() {
        #expect(sessionCwd(#"{"workspacePaths":["/my/workspace/path"]}"#) == "/my/workspace/path")
    }

    @Test func sessionCwdResolvesClaudeCwd() {
        #expect(sessionCwd(#"{"cwd":"/my/claude/cwd"}"#) == "/my/claude/cwd")
    }

    @Test func sessionCwdResolvesCursorWorkspaceRoots() {
        #expect(sessionCwd(#"{"workspace_roots":["/my/cursor/root"]}"#) == "/my/cursor/root")
    }

    @Test func sessionCwdResolvesGrokWorkspaceRoot() {
        #expect(sessionCwd(#"{"workspaceRoot":"/my/grok/root"}"#) == "/my/grok/root")
    }

    @Test func sessionCwdPrefersGrokCwdOverWorkspaceRoot() {
        #expect(sessionCwd(#"{"cwd":"/my/grok/cwd","workspaceRoot":"/my/grok/root"}"#) == "/my/grok/cwd")
    }

    /** An empty first entry falls through to the next source, then to the
        environment, then to the process directory. */
    @Test func sessionCwdSkipsEmptyValuesInOrder() {
        #expect(sessionCwd(#"{"workspace_roots":[""],"cwd":"/c"}"#) == "/c")
        #expect(
            sessionCwd(#"{"cwd":""}"#, environment: ["CURSOR_PROJECT_DIR": "", "GROK_WORKSPACE_ROOT": "/g"])
                == "/g")
        #expect(sessionCwd("garbage", environment: ["CURSOR_PROJECT_DIR": "/cp"]) == "/cp")
        #expect(sessionCwd("garbage") == FileManager.default.currentDirectoryPath)
    }

    @Test func antigravityUninstallRemovesPostInvocationEvenWithoutPreInvocation() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = AntigravityAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "directa": [
                    "PostInvocation": [
                        ["command": "/old/directa hook antigravity-post-invocation", "type": "command"]
                    ]
                ]
            ])
            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(try adapter.loadSettings()["directa"] == nil)
        }
    }

    @Test func cursorUninstallRemovesPostToolUseEvenWithoutSessionStart() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = CursorAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "postToolUse": [
                        ["command": "/old/directa hook cursor-post-tool"]
                    ]
                ],
                "version": 1,
            ])
            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(try adapter.loadSettings()["hooks"] == nil)
        }
    }

    @Test func claudeUninstallRemovesPostToolUseEvenWithoutSessionStart() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        [
                            "hooks": [
                                ["command": "/old/directa hook claude-post-tool", "type": "command"]
                            ],
                            "matcher": "*",
                        ]
                    ]
                ]
            ])
            let summary = try adapter.uninstall()
            #expect(summary.contains("removed"))
            #expect(try adapter.loadSettings()["hooks"] == nil)
        }
    }

    @Test func antigravityInstallRepairsBothHookPathsWithoutDuplicates() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = AntigravityAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "directa": [
                    "PostInvocation": [
                        ["command": "/old/directa hook antigravity-post-invocation", "type": "command"]
                    ],
                    "PreInvocation": [
                        ["command": "/old/directa hook antigravity-session-start", "type": "command"]
                    ],
                ]
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            let directa = try #require(try adapter.loadSettings()["directa"] as? [String: Any])
            let pre = try #require(directa["PreInvocation"] as? [[String: Any]])
            let post = try #require(directa["PostInvocation"] as? [[String: Any]])
            #expect(pre.compactMap { $0["command"] as? String } == ["\(newPath) hook antigravity-session-start"])
            #expect(post.compactMap { $0["command"] as? String } == ["\(newPath) hook antigravity-post-invocation"])
        }
    }

    @Test func cursorInstallRepairsBothHookPathsWithoutDuplicates() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "hooks.json")
            let adapter = CursorAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "postToolUse": [["command": "/old/directa hook cursor-post-tool"]],
                    "sessionStart": [["command": "/old/directa hook cursor-session-start"]],
                ],
                "version": 1,
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            let hooks = try #require(try adapter.loadSettings()["hooks"] as? [String: Any])
            let start = try #require(hooks["sessionStart"] as? [[String: Any]])
            let post = try #require(hooks["postToolUse"] as? [[String: Any]])
            #expect(start.compactMap { $0["command"] as? String } == ["\(newPath) hook cursor-session-start"])
            #expect(post.compactMap { $0["command"] as? String } == ["\(newPath) hook cursor-post-tool"])
        }
    }

    @Test func claudeInstallRepairsBothHookPathsWithoutDuplicates() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        [
                            "hooks": [["command": "/old/directa hook claude-post-tool", "type": "command"]],
                            "matcher": "*",
                        ]
                    ],
                    "SessionStart": [
                        [
                            "hooks": [["command": "/old/directa hook claude-session-start", "type": "command"]],
                            "matcher": "startup|resume|clear|compact",
                        ]
                    ],
                ]
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            let hooks = try #require(try adapter.loadSettings()["hooks"] as? [String: Any])
            let startGroups = try #require(hooks["SessionStart"] as? [[String: Any]])
            let postGroups = try #require(hooks["PostToolUse"] as? [[String: Any]])
            #expect(startGroups.count == 1)
            #expect(postGroups.count == 1)
            let postCommands = (postGroups.first?["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String } ?? []
            #expect(postCommands == ["\(newPath) hook claude-post-tool"])
        }
    }

    @Test func hookStateRequiresBothSessionStartAndPostHookPathsToBeExecutable() throws {
        try inScratchDir { dir in
            let liveBin = dir.appending(path: "live-directa")
            try Data("#!/bin/sh\n".utf8).write(to: liveBin)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: liveBin.path)
            let missingBin = dir.appending(path: "gone-directa").path

            let ag = AntigravityAdapter(settingsURLOverride: dir.appending(path: "ag.json"))
            try ag.writeSettings([
                "directa": [
                    "PostInvocation": [["command": "\(missingBin) hook antigravity-post-invocation", "type": "command"]],
                    "PreInvocation": [["command": "\(liveBin.path) hook antigravity-session-start", "type": "command"]],
                ]
            ])
            #expect(ag.hookState() == .installed(path: missingBin, pathExists: false))

            let cursor = CursorAdapter(settingsURLOverride: dir.appending(path: "cursor.json"))
            try cursor.writeSettings([
                "hooks": [
                    "postToolUse": [["command": "\(missingBin) hook cursor-post-tool"]],
                    "sessionStart": [["command": "\(liveBin.path) hook cursor-session-start"]],
                ],
                "version": 1,
            ])
            #expect(cursor.hookState() == .installed(path: missingBin, pathExists: false))

            let claude = ClaudeCodeAdapter(settingsURLOverride: dir.appending(path: "claude.json"))
            try claude.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        ["hooks": [["command": "\(missingBin) hook claude-post-tool", "type": "command"]], "matcher": "*"]
                    ],
                    "SessionStart": [
                        ["hooks": [["command": "\(liveBin.path) hook claude-session-start", "type": "command"]], "matcher": "startup"]
                    ],
                ]
            ])
            #expect(claude.hookState() == .installed(path: missingBin, pathExists: false))

            try claude.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        ["hooks": [["command": "\(liveBin.path) hook claude-post-tool", "type": "command"]], "matcher": "*"]
                    ],
                    "SessionStart": [
                        ["hooks": [["command": "\(missingBin) hook claude-session-start", "type": "command"]], "matcher": "startup"]
                    ],
                ]
            ])
            #expect(claude.hookState() == .installed(path: missingBin, pathExists: false))

            try claude.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        ["hooks": [["command": "\(liveBin.path) hook claude-post-tool", "type": "command"]], "matcher": "*"]
                    ],
                    "SessionStart": [
                        ["hooks": [["command": "\(liveBin.path) hook claude-session-start", "type": "command"]], "matcher": "startup"]
                    ],
                ]
            ])
            #expect(claude.hookState() == .installed(path: liveBin.path, pathExists: true))

            let grokSettings = dir.appending(path: "grok/hooks/directa.json")
            try FileManager.default.createDirectory(
                at: grokSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let grok = GrokAdapter(settingsURLOverride: grokSettings)
            try grok.writeSettings([
                "hooks": [
                    "PostToolUse": [
                        ["hooks": [["command": "\(missingBin) hook grok-post-tool", "type": "command"]]]
                    ],
                    "PreToolUse": [
                        ["hooks": [["command": "\(liveBin.path) hook grok-post-tool", "type": "command"]]]
                    ],
                ]
            ])
            #expect(
                grok.hookState(events: ["PreToolUse", "PostToolUse"])
                    == .installed(path: missingBin, pathExists: false))
            #expect(
                grok.hookState(events: ["PreToolUse"])
                    == .installed(path: liveBin.path, pathExists: true))
        }
    }

    @Test func nestedGroupRepairLeavesSubsequentForeignGroupsUntouched() throws {
        try inScratchDir { dir in
            let settings = dir.appending(path: "settings.json")
            let adapter = ClaudeCodeAdapter(settingsURLOverride: settings)
            try adapter.writeSettings([
                "hooks": [
                    "SessionStart": [
                        [
                            "hooks": [["command": "/old/directa hook claude-session-start", "type": "command"]],
                            "matcher": "startup",
                        ],
                        [
                            "hooks": [["command": "/other/tool run", "type": "command"]],
                            "matcher": "compact",
                        ],
                    ]
                ]
            ])
            let newPath = dir.appending(path: "bin/directa").path
            let summary = try adapter.install(cliPath: newPath)
            #expect(summary.contains("repaired"))
            let hooks = try #require(try adapter.loadSettings()["hooks"] as? [String: Any])
            let groups = try #require(hooks["SessionStart"] as? [[String: Any]])
            #expect(groups.count == 2)
            let secondCommands = (groups[1]["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String } ?? []
            #expect(secondCommands == ["/other/tool run"])
        }
    }
}
