// Ask AI pure logic: SSE line parsing, slash-command parsing, request body
// shape, tolerant preference decoding, and Ask AI voice turn detection and
// realtime event decoding.

@preconcurrency import AVFoundation
import Carbon.HIToolbox
import UniformTypeIdentifiers
import XCTest
@testable import oMLX

final class AskAITests: XCTestCase {

    func testStreamLineParsing() throws {
        XCTAssertEqual(
            try ChatStreamLine.parse(#"data: {"choices":[{"delta":{"content":"Hi"}}]}"#),
            .delta(content: "Hi", reasoning: "")
        )
        XCTAssertEqual(
            try ChatStreamLine.parse("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"}}]}\r"),
            .delta(content: "", reasoning: "hmm")
        )
        XCTAssertEqual(try ChatStreamLine.parse("data: [DONE]"), .done)
        // Role preamble, server keepalive chunk, and comment keepalive carry no text.
        XCTAssertEqual(try ChatStreamLine.parse(#"data: {"choices":[{"delta":{"role":"assistant"}}]}"#), .ignore)
        XCTAssertEqual(try ChatStreamLine.parse(#"data: {"choices":[{"delta":{"content":""}}]}"#), .ignore)
        XCTAssertEqual(try ChatStreamLine.parse(": keep-alive"), .ignore)
        XCTAssertThrowsError(try ChatStreamLine.parse(#"data: {"error":{"message":"boom","type":"x"}}"#)) {
            XCTAssertEqual($0 as? ChatStreamError, .server("boom"))
        }
        XCTAssertEqual(
            ChatStreamLine.errorMessage(fromBody: Data(#"{"error":{"message":"Model not found"}}"#.utf8)),
            "Model not found"
        )
        XCTAssertEqual(
            try ChatStreamLine.parse(#"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c1","type":"function","function":{"name":"web_search","arguments":"{\"query\":"}}]}}]}"#),
            .toolCalls([ChatToolCallDelta(index: 1, id: "c1", name: "web_search", arguments: #"{"query":"#)])
        )
    }

    func testSlashCommandParsing() {
        let translate = AskAIPreset(command: "gemma-translate", model: "gemma-3-12b")
        let tldr = AskAIPreset(command: "tldr", model: "qwen")
        let presets = [translate, tldr]

        XCTAssertEqual(AskAIInput.parse("/gemma-translate 오늘 주간업무 보고 있습니다.", presets: presets),
                       .preset(translate, body: "오늘 주간업무 보고 있습니다."))
        XCTAssertEqual(AskAIInput.parse("/Gemma-Translate\nline two", presets: presets),
                       .preset(translate, body: "line two"))
        XCTAssertEqual(AskAIInput.parse("/tldr", presets: presets), .preset(tldr, body: ""))
        let korean = AskAIPreset(command: "번역", model: "gemma-3-12b")
        XCTAssertEqual(AskAIInput.parse("/번역 안녕하세요?", presets: [korean]), .preset(korean, body: "안녕하세요?"))
        XCTAssertEqual(AskAIInput.suggestions(for: "/번", presets: [korean]), [korean])
        XCTAssertEqual(AskAIInput.parse("/nope hi", presets: presets), .unknownCommand("nope"))
        // A path is a question, not a command.
        XCTAssertEqual(AskAIInput.parse("/usr/bin is what?", presets: presets), .plain("/usr/bin is what?"))
        XCTAssertEqual(AskAIInput.parse("  hello ", presets: presets), .plain("hello"))

        XCTAssertEqual(AskAIInput.suggestions(for: "/", presets: presets), [translate, tldr])
        XCTAssertEqual(AskAIInput.suggestions(for: "/gem", presets: presets), [translate])
        XCTAssertEqual(AskAIInput.suggestions(for: "/gemma-translate ", presets: presets), [])
        XCTAssertEqual(AskAIInput.suggestions(for: "hi", presets: presets), [])
    }

    @MainActor
    func testRequestBodyOrdersSystemHistoryAndQuestion() throws {
        var answered = AskAIConversation.Turn(question: "q1")
        answered.answer = "a1"
        var failed = AskAIConversation.Turn(question: "q2")
        failed.error = "boom"
        let profile = AskAIProfile(model: "m", systemPrompt: " Be brief. ", allowThinking: false, autoCopy: false)
        let messages = AskAIConversation.messages(profile: profile, history: [answered, failed], question: "q3")
        XCTAssertEqual(messages.map(\.role), [.system, .user, .assistant, .user])
        XCTAssertEqual(messages.map(\.content), ["Be brief.", "q1", "a1", "q3"])

        let off = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "m", messages: messages, allowThinking: false).encoded()
        ) as! [String: Any]
        XCTAssertEqual(off["stream"] as? Bool, true)
        XCTAssertEqual((off["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)

        let on = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "m", messages: messages, allowThinking: true).encoded()
        ) as! [String: Any]
        XCTAssertNil(on["chat_template_kwargs"])
        XCTAssertNil(on["gpu_power_limit_w"])

        let capped = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "m", messages: messages, allowThinking: true,
                                     gpuPowerLimitW: 10).encoded()
        ) as! [String: Any]
        XCTAssertEqual(capped["gpu_power_limit_w"] as? Int, 10)

        let withImage = ChatMessage(role: .user, content: "What is this?", imageURLs: ["data:image/jpeg;base64,AAAA"])
        let body = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "vlm", messages: [withImage], allowThinking: false).encoded()
        ) as! [String: Any]
        let parts = (body["messages"] as! [[String: Any]])[0]["content"] as! [[String: Any]]
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["image_url", "text"])
        XCTAssertEqual((parts[0]["image_url"] as? [String: String])?["url"], "data:image/jpeg;base64,AAAA")
        XCTAssertEqual(parts[1]["text"] as? String, "What is this?")
        XCTAssertNil(body["tools"])

        let call = ChatToolCall(id: "c1", name: "web_search", arguments: #"{"query":"mlx"}"#)
        let toolBody = try JSONSerialization.jsonObject(with: ChatCompletionBody(
            model: "m",
            messages: [ChatMessage(role: .assistant, content: "", toolCalls: [call]),
                       ChatMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "c1")],
            allowThinking: false, tools: [AskAITool.webSearch]
        ).encoded()) as! [String: Any]
        let sent = toolBody["messages"] as! [[String: Any]]
        let sentCall = (sent[0]["tool_calls"] as! [[String: Any]])[0]
        XCTAssertEqual(sentCall["id"] as? String, "c1")
        XCTAssertEqual(sentCall["type"] as? String, "function")
        XCTAssertEqual((sentCall["function"] as? [String: String])?["arguments"], #"{"query":"mlx"}"#)
        XCTAssertEqual(sent[1]["tool_call_id"] as? String, "c1")
        let function = (toolBody["tools"] as! [[String: Any]])[0]["function"] as! [String: Any]
        let parameters = function["parameters"] as! [String: Any]
        XCTAssertEqual(function["name"] as? String, "web_search")
        XCTAssertEqual(parameters["required"] as? [String], ["query"])
    }

    @MainActor
    func testConversationRunsToolCallsAndKeepsThemForFollowUps() async throws {
        let chat = ScriptedChat([
            [.content("Let me check."),
             .toolCall(ChatToolCallDelta(index: 0, id: "c1", name: "web_search", arguments: #"{"query":"#)),
             .toolCall(ChatToolCallDelta(index: 0, arguments: #""mlx"}"#))],
            [.content("Answer.")],
            [.content("Follow-up answer.")],
        ])
        let profile = AskAIProfile(model: "m", systemPrompt: "", allowThinking: false, autoCopy: false)
        let conversation = AskAIConversation()
        conversation.begin(profile: profile, command: nil)
        XCTAssertTrue(conversation.send("q1", tools: [AskAITool.webSearch], using: chat, runner: StubToolRunner()))
        try await waitUntilDone(conversation)

        let turn = try XCTUnwrap(conversation.turns.first)
        XCTAssertNil(turn.error)
        XCTAssertEqual(turn.activities, [AskAIToolActivity(kind: .search, detail: "mlx", isRunning: false)])
        XCTAssertEqual(turn.answer, "Let me check.\n\nAnswer.")
        XCTAssertEqual(turn.reply, "Answer.")
        let second = chat.bodies[1]["messages"] as! [[String: Any]]
        XCTAssertEqual(second.map { $0["role"] as? String }, ["user", "assistant", "tool"])
        XCTAssertEqual(second[1]["content"] as? String, "Let me check.")
        XCTAssertEqual(second[2]["tool_call_id"] as? String, "c1")

        // The follow-up resends the calls and results, then the final reply.
        XCTAssertTrue(conversation.send("q2", tools: [AskAITool.webSearch], using: chat, runner: StubToolRunner()))
        try await waitUntilDone(conversation)
        let third = chat.bodies[2]["messages"] as! [[String: Any]]
        XCTAssertEqual(third.map { $0["role"] as? String }, ["user", "assistant", "tool", "assistant", "user"])
        XCTAssertEqual(third[3]["content"] as? String, "Answer.")
    }

    @MainActor
    func testToolRoundsEndWithARoundWithoutTools() async throws {
        let chat = ScriptedChat([
            [.toolCall(ChatToolCallDelta(index: 0, id: "c", name: "web_search", arguments: "{}"))],
        ])
        let conversation = AskAIConversation()
        conversation.begin(profile: AskAIProfile(model: "m", systemPrompt: "", allowThinking: false,
                                                 autoCopy: false), command: nil)
        conversation.send("q", tools: [AskAITool.webSearch], using: chat, runner: StubToolRunner())
        try await waitUntilDone(conversation)
        XCTAssertEqual(chat.bodies.count, AskAIConversation.maxToolRounds + 1)
        XCTAssertNotNil(chat.bodies[AskAIConversation.maxToolRounds - 1]["tools"])
        XCTAssertNil(chat.bodies[AskAIConversation.maxToolRounds]["tools"])
    }

    func testToolPrefsDecodeAndScreenCaptureNeedsVision() throws {
        let json = #"{"defaultTools":{"enabled":true,"screenCapture":true,"readLinks":"no"}}"#
        let prefs = try JSONDecoder().decode(AskAIPrefs.self, from: Data(json.utf8))
        XCTAssertEqual(prefs.defaultProfile.tools,
                       { var t = AskAIToolPrefs(); t.enabled = true; t.screenCapture = true; return t }())
        XCTAssertEqual(AskAITool.tools(for: prefs.defaultTools, vision: false).map(\.name),
                       ["web_search", "fetch_url"])
        XCTAssertEqual(AskAITool.tools(for: prefs.defaultTools, vision: true).map(\.name),
                       ["web_search", "fetch_url", "capture_screen"])
        XCTAssertEqual(AskAITool.tools(for: AskAIToolPrefs(), vision: true), [])
    }

    func testPrefsDecodeFillsMissingKeys() throws {
        let json = #"{"enabled":true,"presets":[{"command":"tldr","model":"qwen"}]}"#
        let prefs = try JSONDecoder().decode(AskAIPrefs.self, from: Data(json.utf8))
        XCTAssertTrue(prefs.enabled)
        XCTAssertEqual(prefs.hotKey, .optionSpace)
        XCTAssertEqual(prefs.newConversationAfter, 300)
        XCTAssertNil(prefs.panelPosition)
        XCTAssertEqual(prefs.panelWidth, AskAIPrefs.defaultPanelWidth)
        XCTAssertEqual(prefs.presets.first?.command, "tldr")
        XCTAssertEqual(prefs.presets.first?.allowThinking, false)
        XCTAssertFalse(prefs.gpuPowerLimitEnabled)
        XCTAssertFalse(prefs.sendOnEnter)
        XCTAssertNil(prefs.requestGPUPowerLimit)
        XCTAssertEqual(prefs.talk, TalkPrefs())
    }

    func testSavedPrefsWithoutAServerChoiceUseThisMac() throws {
        // Settings saved before "another server" existed must keep talking to this Mac.
        let old = try JSONDecoder().decode(AskAIPrefs.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertEqual(old.serverMode, .thisMac)

        var chosen = AskAIPrefs()
        chosen.serverMode = .remote
        chosen.remoteAddress = "studio.local:8000"
        let roundTrip = try JSONDecoder().decode(AskAIPrefs.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(roundTrip.serverMode, .remote)
        XCTAssertEqual(roundTrip.remoteAddress, "studio.local:8000")
    }

    func testRemoteAddressParsing() throws {
        func parse(_ text: String) -> AskAIEndpoint? {
            AskAIEndpoint(remoteAddress: text, apiKey: nil)
        }
        let bare = try XCTUnwrap(parse("studio.local"))
        XCTAssertEqual([bare.scheme, bare.host], ["http", "studio.local"])
        XCTAssertEqual(bare.port, AskAIEndpoint.defaultPort)

        let withPort = try XCTUnwrap(parse("  studio.local:9000/ "))
        XCTAssertEqual([withPort.scheme, withPort.host], ["http", "studio.local"])
        XCTAssertEqual(withPort.port, 9000)

        // https without a port is the TLS default, not oMLX's 8000, and the voice socket uses wss.
        let secure = try XCTUnwrap(parse("https://omlx.example.com"))
        XCTAssertEqual(secure.port, AskAIEndpoint.defaultSecurePort)
        XCTAssertEqual(secure.webSocketURL(path: "/v1/realtime")?.absoluteString,
                       "wss://omlx.example.com:443/v1/realtime")

        let ipv6 = try XCTUnwrap(parse("[::1]:8000"))
        XCTAssertEqual(ipv6.host, "::1")
        XCTAssertEqual(ipv6.httpURL(path: "/v1/models")?.absoluteString, "http://[::1]:8000/v1/models")

        // Nothing that cannot be reached as an oMLX server: no address, another protocol, or a path.
        for text in ["", "   ", "ftp://studio.local", "http://studio.local/v1", "http://"] {
            XCTAssertNil(parse(text), "\(text) should not parse")
        }

        // A blank key means no key.
        XCTAssertNil(AskAIEndpoint(remoteAddress: "studio.local", apiKey: "  ")?.apiKey)
        XCTAssertEqual(AskAIEndpoint(remoteAddress: "studio.local", apiKey: " sk-x \n")?.apiKey, "sk-x")
    }

    func testEndpointFollowsTheServerChoice() throws {
        let local = AppConfig(bindAddress: "0.0.0.0", port: 8123, apiKey: "local-key",
                              basePath: "/tmp/omlx-test", modelDir: "/tmp/omlx-test/models",
                              hfEndpoint: "")
        var prefs = AskAIPrefs()

        // This Mac: the app's own server and key, whatever the remote fields hold.
        prefs.remoteAddress = "studio.local"
        let here = try XCTUnwrap(prefs.endpoint(local: local, remoteKey: "remote-key"))
        XCTAssertFalse(here.isRemote)
        XCTAssertEqual(here.apiKey, "local-key")
        XCTAssertEqual(here.httpURL(path: "/v1/chat/completions")?.absoluteString,
                       "http://127.0.0.1:8123/v1/chat/completions")

        // Another server: its address and its own key; the local key must not leak to it.
        prefs.serverMode = .remote
        let there = try XCTUnwrap(prefs.endpoint(local: local, remoteKey: "remote-key"))
        XCTAssertTrue(there.isRemote)
        XCTAssertEqual(there.apiKey, "remote-key")
        XCTAssertEqual(there.httpURL(path: "/v1/web/search")?.absoluteString,
                       "http://studio.local:8000/v1/web/search")
        XCTAssertEqual(there.webSocketURL(path: "/v1/realtime")?.absoluteString,
                       "ws://studio.local:8000/v1/realtime")

        // No address yet: nothing to send to, rather than falling back to this Mac.
        prefs.remoteAddress = ""
        XCTAssertNil(prefs.endpoint(local: local, remoteKey: "remote-key"))
    }

    func testGPUPowerLimitIsClampedToTheServerRange() throws {
        let json = #"{"gpuPowerLimitEnabled":true,"gpuPowerLimitWatts":1}"#
        var prefs = try JSONDecoder().decode(AskAIPrefs.self, from: Data(json.utf8))
        XCTAssertEqual(prefs.requestGPUPowerLimit, 2)
        prefs.gpuPowerLimitWatts = 12
        XCTAssertEqual(prefs.requestGPUPowerLimit, 12)
        prefs.gpuPowerLimitEnabled = false
        XCTAssertNil(prefs.requestGPUPowerLimit)
    }

    func testPrefsDecodeKeepsGoodFieldsWhenOthersAreMalformed() throws {
        let json = #"""
        {"enabled":true,"hotKey":{"keyCode":49},"panelPosition":"left","gpuPowerLimitWatts":"ten",
         "sendOnEnter":true,
         "presets":[{"id":"not-a-uuid","command":"tldr","model":"qwen"},{"command":7},
                    {"command":"번역","model":"gemma"}],
         "talk":{"enabled":true,"hotKey":7,"model":"lfm3","voice":["ethan"],"speechSpeed":9}}
        """#
        let prefs = try JSONDecoder().decode(AskAIPrefs.self, from: Data(json.utf8))
        XCTAssertTrue(prefs.enabled)
        XCTAssertEqual(prefs.hotKey, .optionSpace)
        XCTAssertNil(prefs.panelPosition)
        XCTAssertEqual(prefs.gpuPowerLimitWatts, 10)
        XCTAssertTrue(prefs.sendOnEnter)
        XCTAssertEqual(prefs.presets.map(\.command), ["tldr", "", "번역"])
        XCTAssertTrue(prefs.talk.enabled)
        XCTAssertEqual(prefs.talk.hotKey, .optionShiftSpace)
        XCTAssertEqual(prefs.talk.model, "lfm3")
        XCTAssertEqual(prefs.talk.voice, "")
        XCTAssertEqual(prefs.talk.speechSpeed, 2.0)
    }

    @MainActor
    func testStoreBacksUpUnreadableFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ask-ai.json")
        try Data("{broken".utf8).write(to: url)

        let store = AskAIStore(url: url)
        XCTAssertFalse(store.prefs.enabled)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("bak")), Data("{broken".utf8))
    }

    func testHotKeyRejectsEditingShortcuts() {
        func combo(_ flags: NSEvent.ModifierFlags, _ key: Int, _ chars: String) -> HotKeyCombo? {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(key)
            )
            return event.flatMap(HotKeyCombo.init(event:))
        }
        XCTAssertNil(combo(.command, kVK_ANSI_V, "v"))
        XCTAssertNil(combo([.command, .shift], kVK_ANSI_Z, "z"))
        XCTAssertNil(combo([], kVK_ANSI_A, "a"))
        XCTAssertEqual(combo(.command, kVK_Space, " ")?.displayString, "⌘Space")
        XCTAssertEqual(combo([.option, .command], kVK_ANSI_K, "k")?.displayString, "⌥⌘K")
        XCTAssertEqual(combo([], kVK_F5, "")?.displayString, "F5")
    }

    func testPromptPreviewSkipsBlankLinesAndCaps() {
        let long = String(repeating: "x", count: 500)
        let preset = AskAIPreset(systemPrompt: "\n\n  # Role\n" + long)
        XCTAssertEqual(preset.promptPreview, "# Role")
        XCTAssertEqual(AskAIPreset(systemPrompt: long + "\nmore").promptPreview.count, 120)
    }

    func testPresetValidation() {
        let existing = AskAIPreset(command: "tldr", model: "m")
        func check(_ command: String, model: String = "m") -> AskAIPresetValidation? {
            AskAIPresetValidation.check(AskAIPreset(command: command, model: model), among: [existing])
        }
        XCTAssertNil(check("gemma-translate_2"))
        XCTAssertNil(check("번역"))
        XCTAssertNil(check("翻訳"))
        XCTAssertEqual(check(""), .emptyCommand)
        XCTAssertEqual(check("Bad"), .invalidCommand)
        XCTAssertEqual(check("-x"), .invalidCommand)
        XCTAssertEqual(check("a b"), .invalidCommand)
        XCTAssertEqual(check("tldr"), .duplicateCommand)
        XCTAssertEqual(check("new", model: ""), .missingModel)
    }

    func testVoiceActivityDetectorTurns() {
        func feed(_ vad: inout VoiceActivityDetector, _ level: Double, frames: Int,
                  replying: Bool = false) -> [VoiceActivityDetector.Event] {
            (0..<frames).compactMap { _ in vad.process(level: level, assistantSpeaking: replying) }
        }
        var vad = VoiceActivityDetector()
        XCTAssertEqual(feed(&vad, -70, frames: 200), [])
        // A 100 ms click starts speech but is too short to be a turn.
        XCTAssertEqual(feed(&vad, -30, frames: 5), [.speechStarted])
        XCTAssertEqual(feed(&vad, -70, frames: 40), [.discarded])
        // 400 ms of speech ends the turn after the end silence.
        let silenceFrames = VoiceActivityDetector.endSilenceMs / VoiceActivityDetector.frameMs
        XCTAssertEqual(feed(&vad, -30, frames: 20), [.speechStarted])
        XCTAssertEqual(feed(&vad, -70, frames: silenceFrames - 1), [])
        XCTAssertEqual(feed(&vad, -70, frames: 1), [.speechEnded])

        // Over the reply, a level that starts a turn in silence does not interrupt.
        var noisy = VoiceActivityDetector()
        _ = feed(&noisy, -50, frames: 200)
        var silent = noisy
        XCTAssertEqual(feed(&silent, -36, frames: 3), [.speechStarted])
        XCTAssertEqual(feed(&noisy, -36, frames: 15, replying: true), [])
        XCTAssertEqual(feed(&noisy, -20, frames: 9, replying: true), [])
        XCTAssertEqual(feed(&noisy, -20, frames: 1, replying: true), [.interrupted])
    }

    func testRealtimeEventDecoding() {
        func decode(_ json: String) -> RealtimeVoiceEvent? { RealtimeVoiceEvent.decode(json) }
        XCTAssertEqual(decode(#"{"type":"session.created","session":{}}"#),
                       .sessionCreated(instructions: "", capabilities: RealtimeVoiceCapabilities()))
        XCTAssertEqual(
            decode(#"{"type":"session.created","session":{"instructions":"Speak briefly.","capabilities":{"input_image":true,"tools":true}}}"#),
            .sessionCreated(instructions: "Speak briefly.",
                            capabilities: RealtimeVoiceCapabilities(inputImage: true, tools: true))
        )
        XCTAssertEqual(
            decode(#"{"type":"response.function_call_arguments.done","response_id":"resp_1","call_id":"call_1","name":"web_search","arguments":"{\"query\":\"mlx\"}"}"#),
            .functionCall(callID: "call_1", name: "web_search", arguments: #"{"query":"mlx"}"#, responseID: "resp_1")
        )
        // The function call item itself is not a reply to play.
        XCTAssertNil(decode(#"{"type":"response.output_item.added","item":{"id":"item_2","type":"function_call"}}"#))
        XCTAssertEqual(decode(#"{"type":"response.output_item.added","response_id":"resp_1","item":{"id":"item_1"}}"#),
                       .responseStarted(itemID: "item_1", responseID: "resp_1"))
        XCTAssertEqual(decode(#"{"type":"response.output_audio.delta","item_id":"item_1","delta":"AAEC"}"#),
                       .audio(itemID: "item_1", pcm: Data([0, 1, 2])))
        XCTAssertEqual(decode(#"{"type":"response.output_audio_transcript.delta","item_id":"item_1","delta":"Hi"}"#),
                       .transcript(itemID: "item_1", text: "Hi"))
        XCTAssertEqual(decode(#"{"type":"response.done","response":{"status":"cancelled","output":[{"id":"item_1"}]}}"#),
                       .responseDone(itemID: "item_1", status: "cancelled"))
        XCTAssertEqual(decode(#"{"type":"error","error":{"code":"session_limit","message":"busy"}}"#),
                       .error(code: "session_limit", message: "busy"))
        XCTAssertNil(decode(#"{"type":"response.created","response":{}}"#))
        XCTAssertNil(decode("not json"))
    }

    func testMicrophoneTapBlockRunsOnAnAudioThread() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let frames = expectation(description: "20 ms frames at 24 kHz")
        frames.expectedFulfillmentCount = 5
        frames.assertForOverFulfill = false
        let tap = try XCTUnwrap(MicrophoneTap(input: format) { data, _ in
            if data.count == MicrophoneTap.frameSamples * 2 { frames.fulfill() }
        })
        // 200 ms in; resampler latency holds back part of the first call.
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600))
        buffer.frameLength = 9600
        nonisolated(unsafe) let block = VoiceAudioEngine.tapBlock(for: tap)
        DispatchQueue.global().async { block(buffer, AVAudioTime(sampleTime: 0, atRate: 48000)) }
        wait(for: [frames], timeout: 5)
    }

    func testReplyPacingSizesTheNextStartBuffer() {
        XCTAssertNil(ReplyPacing().startBuffer(sampleRate: 24000, speed: 1))
        // Faster than real time keeps the shortest start.
        var fast = ReplyPacing()
        for step in 0..<10 { fast.add(seconds: 0.08, at: Double(step) * 0.04, speed: 1) }
        XCTAssertEqual(fast.startBuffer(sampleRate: 24000, speed: 1), ReplyPacing.minimumStartBuffer)
        // Each 0.5 s chunk lands 0.25 s after the audio before it ran out.
        var slow = ReplyPacing()
        slow.add(seconds: 0.25, at: 0, speed: 1)
        for step in 1...3 { slow.add(seconds: 0.5, at: Double(step) * 0.5, speed: 1) }
        XCTAssertEqual(slow.startBuffer(sampleRate: 24000, speed: 1), 7500)
        // Faster playback needs more lead, bounded by the cap.
        XCTAssertEqual(slow.startBuffer(sampleRate: 24000, speed: 4), ReplyPacing.maximumStartBuffer)
    }

    func testCaptionFollowsPlayback() {
        func caption(_ text: String, played: Double, received: Double, done: Bool = true) -> String {
            TalkAIController.caption(text, played: played, received: received, done: done,
                                     secondsPerChar: TalkAIController.defaultSecondsPerChar(text))
        }
        let text = "The capital of France is Paris."
        XCTAssertEqual(caption(text, played: 0, received: 3), "")
        // A third of the audio shows a third of the text, finishing the word.
        XCTAssertEqual(caption(text, played: 1, received: 3), "The capital")
        XCTAssertEqual(caption(text, played: 3, received: 3), text)
        // Before the reply is done, text that arrived early waits for its estimated speech time.
        XCTAssertEqual(caption(text, played: 0.3, received: 0.5, done: false), "The capital")
        XCTAssertEqual(caption("프랑스의 수도는 파리입니다", played: 1.5, received: 4), "프랑스의 수도는")
        XCTAssertEqual(caption("フランスの首都はパリです", played: 1, received: 4), "フラン")
    }

    func testCaptionLinesBreakAtSentenceEnds() {
        func lines(_ text: String) -> [String] { TalkAIController.captionLines(text) }
        XCTAssertEqual(lines("Hi there.\nHow are you? I'm fine"), ["Hi there.", "How are you?", "I'm fine"])
        XCTAssertEqual(lines("Well... it costs 3.5 dollars."), ["Well... it costs 3.5 dollars."])
        XCTAssertEqual(lines("One. Two. Three. Four"), ["Two.", "Three.", "Four"])
        XCTAssertEqual(lines("He said \"Wow!\" Then left."), ["He said \"Wow!\"", "Then left."])
        XCTAssertEqual(lines("안녕하세요.반가워요"), ["안녕하세요.반가워요"])
        XCTAssertEqual(lines("こんにちは。元気？うん"), ["こんにちは。", "元気？", "うん"])
    }

    func testForcedTurnEndTakesTheSoundAsBackground() {
        var vad = VoiceActivityDetector()
        for _ in 0..<200 { _ = vad.process(level: -70, assistantSpeaking: false) }
        // A fan starts while the user talks, so the turn never ends on its own.
        var events: [VoiceActivityDetector.Event] = []
        for _ in 0..<100 { vad.process(level: -35, assistantSpeaking: false).map { events.append($0) } }
        XCTAssertEqual(events, [.speechStarted])
        vad.forceEnd()
        XCTAssertFalse(vad.isSpeaking)
        // The same fan over the reply does not interrupt it.
        for _ in 0..<100 { XCTAssertNil(vad.process(level: -35, assistantSpeaking: true)) }

        // Space pressed by mistake mid-sentence: the pauses between words keep the floor low.
        var talking = VoiceActivityDetector()
        for _ in 0..<200 { _ = talking.process(level: -70, assistantSpeaking: false) }
        for frame in 0..<100 { _ = talking.process(level: frame % 25 < 15 ? -25 : -70, assistantSpeaking: false) }
        XCTAssertTrue(talking.isSpeaking)
        talking.forceEnd()
        XCTAssertLessThan(talking.noiseFloor, -60)
        let next = (0..<3).compactMap { _ in talking.process(level: -30, assistantSpeaking: false) }
        XCTAssertEqual(next, [.speechStarted])
    }

    func testReplyEchoDoesNotRaiseTheNoiseFloor() {
        var vad = VoiceActivityDetector()
        for _ in 0..<200 { _ = vad.process(level: -70, assistantSpeaking: false) }
        // Five seconds of leftover echo under the interrupt threshold.
        for _ in 0..<250 { XCTAssertNil(vad.process(level: -50, assistantSpeaking: true)) }
        XCTAssertLessThan(vad.noiseFloor, -65)
        // Quiet speech right after the reply still opens a turn.
        let next = (0..<3).compactMap { _ in vad.process(level: -42, assistantSpeaking: false) }
        XCTAssertEqual(next, [.speechStarted])
    }

    func testPromptPlaceholdersFill() throws {
        var reads = 0
        var context = PromptContext()
        context.now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-30T05:05:09Z"))
        context.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Seoul"))
        context.language = "ko-KR"
        context.app = "Safari"
        context.model = "qwen"
        context.readClipboard = { reads += 1; return String(repeating: "x", count: 5000) }

        let filled = PromptPlaceholders.fill(
            #"{weekday}, {datetime} ({timezone}) {date} {time} {language} {app} {model} {"a": 1} {unknown}"#,
            context: context)
        XCTAssertEqual(filled, #"Friday, 2026-10-30 14:05:09 (Asia/Seoul (UTC+09:00)) 2026-10-30 14:05:09 Korean (ko-KR) Safari qwen {"a": 1} {unknown}"#)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(PromptPlaceholders.fill("{clipboard}", context: context).count, PromptPlaceholders.clipboardLimit)
        XCTAssertEqual(reads, 1)
    }

    @MainActor
    func testConversationFillsThePromptOnce() throws {
        var first = PromptContext()
        first.now = Date(timeIntervalSince1970: 0)
        first.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var later = first
        later.now = Date(timeIntervalSince1970: 3600)
        let profile = AskAIProfile(model: "m", systemPrompt: "Now {time}", allowThinking: false, autoCopy: false)

        let conversation = AskAIConversation()
        conversation.begin(profile: profile, command: nil, context: first)
        XCTAssertEqual(conversation.profile?.systemPrompt, "Now 00:00:00")
        // A follow-up keeps the prompt text, so the server's prefix cache matches.
        conversation.updateProfile(profile, context: later)
        XCTAssertEqual(conversation.profile?.systemPrompt, "Now 00:00:00")
        var edited = profile
        edited.systemPrompt = "At {time}"
        conversation.updateProfile(edited, context: later)
        XCTAssertEqual(conversation.profile?.systemPrompt, "At 01:00:00")
    }

    func testVoiceInstructionsPutTheModelPromptFirst() throws {
        let json = #"""
        {"model":"omni","systemPrompt":"Today is {weekday}.","modelPrompts":{"lfm":"Be calm."},
         "gpuPowerLimitEnabled":true,"gpuPowerLimitWatts":1,"tools":{"enabled":true}}
        """#
        var talk = try JSONDecoder().decode(TalkPrefs.self, from: Data(json.utf8))
        var context = PromptContext()
        context.now = Date(timeIntervalSince1970: 0)
        context.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        XCTAssertEqual(talk.instructions(modelDefault: "Speak briefly.", context: context),
                       "Speak briefly.\n\nToday is Thursday.")
        // An edited model prompt replaces the server's default for that model only.
        talk.model = "lfm"
        XCTAssertEqual(talk.instructions(modelDefault: "", context: context), "Be calm.\n\nToday is Thursday.")
        talk.modelPrompts["lfm"] = ""
        talk.systemPrompt = ""
        XCTAssertEqual(talk.instructions(modelDefault: "Speak briefly.", context: context), "")
        XCTAssertEqual(talk.requestGPUPowerLimit, 2)
        XCTAssertTrue(talk.tools.enabled)

        let tools = AskAITool.realtimeTools([AskAITool.webSearch, AskAITool.captureScreen])
        XCTAssertEqual(tools.map { $0["name"] as? String }, ["web_search", "capture_screen"])
        let search = try XCTUnwrap(tools[0]["parameters"] as? [String: Any])
        XCTAssertEqual(search["required"] as? [String], ["query"])
        XCTAssertEqual((tools[1]["parameters"] as? [String: Any])?["required"] as? [String], [])
    }

    func testEmptyPromptsGetTheDefaultOnce() throws {
        let old = #"{"defaultSystemPrompt":"","talk":{"systemPrompt":""}}"#
        let migrated = try JSONDecoder().decode(AskAIPrefs.self, from: Data(old.utf8))
        XCTAssertEqual(migrated.defaultSystemPrompt, AskAIPrefs.defaultPrompt)
        XCTAssertEqual(migrated.talk.systemPrompt, TalkPrefs.defaultPrompt)
        // Cleared after the default arrived: stays empty.
        let cleared = #"{"defaultSystemPrompt":"","talk":{"systemPrompt":""},"promptDefaultsApplied":true}"#
        let kept = try JSONDecoder().decode(AskAIPrefs.self, from: Data(cleared.utf8))
        XCTAssertEqual(kept.defaultSystemPrompt, "")
        XCTAssertEqual(kept.talk.systemPrompt, "")
    }

    func testStreamUsageEncodingAndParsing() throws {
        let body = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(
                model: "m",
                messages: [ChatMessage(role: .user, content: "hi")],
                allowThinking: true,
                explicitEnableThinking: true
            ).encoded()
        ) as! [String: Any]
        XCTAssertEqual((body["stream_options"] as? [String: Bool])?["include_usage"], true)
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], true)

        let line = #"""
        data: {"id":"chatcmpl-1","model":"m","choices":[],"usage":{"prompt_tokens":42,"completion_tokens":184,"generation_tokens_per_second":42.34,"prompt_tokens_per_second":310.5,"time_to_first_visible_token":0.24,"total_time":4.58}}
        """#
        XCTAssertEqual(
            try ChatStreamLine.parse(line),
            .usage(ChatStreamUsage(
                promptTokens: 42,
                completionTokens: 184,
                generationTokensPerSecond: 42.34,
                promptTokensPerSecond: 310.5,
                timeToFirstVisibleToken: 0.24,
                totalTime: 4.58
            ))
        )
        XCTAssertEqual(
            AskAIUsageFormat.summary(ChatStreamUsage(completionTokens: 184, generationTokensPerSecond: 42.34)),
            "42.3 tok/s · 184 tokens"
        )
        XCTAssertNil(AskAIUsageFormat.summary(ChatStreamUsage()))
    }

    @MainActor
    func testConversationCapturesFinalRoundUsage() async throws {
        let round0Usage = ChatStreamUsage(promptTokens: 20, completionTokens: 15, generationTokensPerSecond: 50.0)
        let round1Usage = ChatStreamUsage(promptTokens: 80, completionTokens: 120, generationTokensPerSecond: 41.2)
        let chat = ScriptedChat([
            [.toolCall(ChatToolCallDelta(index: 0, id: "c1", name: "web_search", arguments: #"{"query":"mlx"}"#)),
             .usage(round0Usage)],
            [.content("Done."), .usage(round1Usage)],
        ])
        let conversation = AskAIConversation()
        conversation.begin(
            profile: AskAIProfile(model: "m", systemPrompt: "", allowThinking: false, autoCopy: false),
            command: nil
        )
        XCTAssertTrue(conversation.send("q", tools: [AskAITool.webSearch], using: chat, runner: StubToolRunner()))
        try await waitUntilDone(conversation)
        XCTAssertEqual(conversation.turns.first?.usage, round1Usage)
        XCTAssertEqual((chat.bodies[0]["stream_options"] as? [String: Bool])?["include_usage"], true)
    }

    @MainActor
    func testSessionModelAndThinkingOverridesResetAndRespectPresets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        store.prefs.defaultModel = "qwen-default"
        store.prefs.defaultAllowThinking = false
        store.prefs.presets = [
            AskAIPreset(command: "fast", model: "preset-model", allowThinking: false),
        ]

        let controller = AskAIController(store: store)
        controller.setAvailableModels([
            AskAIController.ModelOption(id: "qwen-default", modelType: "llm", loaded: true, thinkingDefault: true, thinkingForced: false),
            AskAIController.ModelOption(id: "gemma-4", modelType: "vlm", loaded: false, thinkingDefault: false, thinkingForced: false),
            AskAIController.ModelOption(id: "k2-think", modelType: "llm", loaded: false, thinkingDefault: true, thinkingForced: true),
        ])

        XCTAssertEqual(controller.pendingTarget?.model, "qwen-default")
        XCTAssertFalse(controller.effectiveAllowThinking)

        // Switching model and thinking applies only to the current conversation, not prefs.
        controller.selectSessionModel("gemma-4")
        controller.toggleSessionThinking()
        XCTAssertEqual(controller.pendingTarget?.model, "gemma-4")
        XCTAssertTrue(controller.effectiveAllowThinking)
        XCTAssertEqual(store.prefs.defaultModel, "qwen-default")
        XCTAssertFalse(store.prefs.defaultAllowThinking)

        controller.draft = "hello"
        let resolved = try XCTUnwrap(controller.resolveSend(hasImages: false))
        XCTAssertEqual(resolved.profile.model, "gemma-4")
        XCTAssertTrue(resolved.profile.allowThinking)
        XCTAssertTrue(resolved.explicitEnableThinking)

        // Typing a /preset command takes precedence over session overrides.
        controller.draft = "/fast summarize"
        XCTAssertEqual(controller.pendingTarget?.command, "fast")
        XCTAssertEqual(controller.pendingTarget?.model, "preset-model")
        XCTAssertFalse(controller.effectiveAllowThinking)
        let presetSend = try XCTUnwrap(controller.resolveSend(hasImages: false))
        XCTAssertEqual(presetSend.profile.model, "preset-model")
        XCTAssertEqual(presetSend.command, "fast")
        XCTAssertFalse(presetSend.profile.allowThinking)

        // Thinking-forced models lock thinking on and omit explicit enable_thinking.
        controller.draft = "reason"
        controller.selectSessionModel("k2-think")
        XCTAssertTrue(controller.isThinkingForced)
        XCTAssertTrue(controller.effectiveAllowThinking)
        controller.toggleSessionThinking()
        XCTAssertTrue(controller.effectiveAllowThinking)
        let forcedSend = try XCTUnwrap(controller.resolveSend(hasImages: false))
        XCTAssertTrue(forcedSend.profile.allowThinking)
        XCTAssertFalse(forcedSend.explicitEnableThinking)

        // New conversation clears both session overrides.
        controller.handle(.newConversation)
        XCTAssertNil(controller.sessionModel)
        XCTAssertNil(controller.sessionAllowThinking)
        XCTAssertEqual(controller.pendingTarget?.model, "qwen-default")
        XCTAssertFalse(controller.effectiveAllowThinking)
    }

    func testScreenshotModeDecodesLeniently() throws {
        let missing = try JSONDecoder().decode(AskAIPrefs.self, from: Data(#"{}"#.utf8))
        XCTAssertEqual(missing.screenshotMode, .selection)

        let bad = try JSONDecoder().decode(AskAIPrefs.self, from: Data(#"{"screenshotMode":"window"}"#.utf8))
        XCTAssertEqual(bad.screenshotMode, .selection)

        var prefs = AskAIPrefs()
        prefs.screenshotMode = .fullScreen
        let roundTrip = try JSONDecoder().decode(AskAIPrefs.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(roundTrip.screenshotMode, .fullScreen)
    }

    @MainActor
    func testScreenshotCaptureGatingCancelAndLimit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        store.prefs.defaultModel = "text-only"
        let controller = AskAIController(store: store)
        controller.setAvailableModels([
            AskAIController.ModelOption(id: "text-only", modelType: "llm"),
            AskAIController.ModelOption(id: "vision-model", modelType: "vlm"),
        ])

        let sampleImage = await Self.makeTestImage()
        let sample = try XCTUnwrap(sampleImage)
        var captureCount = 0

        // Non-VLM model is refused before capturing.
        await controller.runScreenshotCapture(
            selectionCapture: { captureCount += 1; return sample }
        )
        XCTAssertEqual(captureCount, 0)
        XCTAssertTrue(controller.attachments.isEmpty)
        XCTAssertEqual(controller.notice?.offersSettings, true)

        // Cancelled interactive selection attaches nothing and clears the notice.
        controller.selectSessionModel("vision-model")
        await controller.runScreenshotCapture(selectionCapture: { nil }, screenAccessGranted: { true })
        XCTAssertTrue(controller.attachments.isEmpty)
        XCTAssertNil(controller.notice)

        // Both modes check Screen Recording access before capturing.
        for mode in AskAIScreenshotMode.allCases {
            store.prefs.screenshotMode = mode
            await controller.runScreenshotCapture(
                selectionCapture: { sample },
                fullScreenCapture: { sample },
                screenAccessGranted: { false }
            )
            XCTAssertTrue(controller.attachments.isEmpty)
            XCTAssertEqual(controller.notice?.offersScreenCaptureSettings, true)
        }

        // Attaching up to maxCount succeeds; the next attempt is refused before capturing.
        store.prefs.screenshotMode = .selection
        for _ in 0..<AskAIImage.maxCount {
            let created = await Self.makeTestImage()
            let img = try XCTUnwrap(created)
            await controller.runScreenshotCapture(selectionCapture: { img }, screenAccessGranted: { true })
        }
        XCTAssertEqual(controller.attachments.count, AskAIImage.maxCount)
        XCTAssertNil(controller.notice)

        await controller.runScreenshotCapture(
            selectionCapture: { captureCount += 1; return sample }
        )
        XCTAssertEqual(captureCount, 0)
        XCTAssertEqual(controller.attachments.count, AskAIImage.maxCount)
        XCTAssertNotNil(controller.notice)
    }

    @MainActor
    func testFileAttachmentsLoadEncodeAndPersistInHistory() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfURL = dir.appendingPathComponent("report.pdf")
        let pdfBytes = Data("%PDF-1.4 sample".utf8)
        try pdfBytes.write(to: pdfURL)

        let csvURL = dir.appendingPathComponent("metrics.csv")
        try Data("a,b\n1,2\n".utf8).write(to: csvURL)

        let swiftURL = dir.appendingPathComponent("App.swift")
        try Data("let x = 1\n".utf8).write(to: swiftURL)

        let badBinURL = dir.appendingPathComponent("corrupt.txt")
        try Data([0x00, 0xFF, 0x01]).write(to: badBinURL)

        let unsupportedURL = dir.appendingPathComponent("sheet.xlsx")
        try Data("xlsx".utf8).write(to: unsupportedURL)

        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        store.prefs.defaultModel = "text-only"
        let history = AskAIHistoryStore(directory: dir.appendingPathComponent("history", isDirectory: true))
        let controller = AskAIController(store: store, history: history)
        controller.setAvailableModels([
            AskAIController.ModelOption(id: "text-only", modelType: "llm"),
        ])

        // Documents, CSV, and code attach cleanly on a text-only (non-VLM) model.
        await controller.attachURLs([pdfURL, csvURL, swiftURL])
        XCTAssertEqual(controller.fileAttachments.map(\.filename), ["report.pdf", "metrics.csv", "App.swift"])
        XCTAssertNil(controller.notice)

        // Binary data with a text extension and unsupported formats are rejected cleanly.
        let badResult = await AskAIFile.load(from: badBinURL)
        XCTAssertEqual(badResult, .unreadable(filename: "corrupt.txt"))
        let unsupportedResult = await AskAIFile.load(from: unsupportedURL)
        XCTAssertEqual(unsupportedResult, .unsupported(filename: "sheet.xlsx"))

        // Plain-text/code files inline cleanly into string content when no binary docs/images are present.
        let textOnlyMsg = ChatMessage(
            role: .user,
            content: "Summarize",
            files: [controller.fileAttachments[1].chatFilePart]
        )
        let textOnlyBody = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "text-only", messages: [textOnlyMsg], allowThinking: false).encoded()
        ) as! [String: Any]
        let textContent = (textOnlyBody["messages"] as! [[String: Any]])[0]["content"] as? String
        XCTAssertEqual(textContent, "## Attached file: metrics.csv\n\na,b\n1,2\n\n\nSummarize")

        // PDF encodes as OpenAI `type: "file"` part for server-side MarkItDown conversion.
        let mixedMsg = ChatMessage(
            role: .user,
            content: "Check both",
            files: [controller.fileAttachments[0].chatFilePart, controller.fileAttachments[2].chatFilePart]
        )
        let mixedBody = try JSONSerialization.jsonObject(
            with: ChatCompletionBody(model: "text-only", messages: [mixedMsg], allowThinking: false).encoded()
        ) as! [String: Any]
        let parts = (mixedBody["messages"] as! [[String: Any]])[0]["content"] as! [[String: Any]]
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["file", "text", "text"])
        let filePart = parts[0]["file"] as! [String: String]
        XCTAssertEqual(filePart["filename"], "report.pdf")
        XCTAssertEqual(filePart["file_data"], "data:application/pdf;base64,\(pdfBytes.base64EncodedString())")

        // File attachments persist and reload cleanly in conversation history.
        let profile = AskAIProfile(model: "text-only", systemPrompt: "", allowThinking: false, autoCopy: false)
        let chat = ScriptedChat([[.content("Looks good.")]])
        controller.conversation.begin(profile: profile, command: nil)
        XCTAssertTrue(controller.conversation.send("Review", files: controller.fileAttachments, using: chat))
        try await waitUntilDone(controller.conversation)

        let savedID = try XCTUnwrap(controller.currentSessionID)
        controller.handle(.newConversation)
        await controller.openHistorySession(savedID)
        XCTAssertEqual(controller.conversation.turns.first?.files.map(\.filename),
                       ["report.pdf", "metrics.csv", "App.swift"])
        XCTAssertEqual(controller.conversation.turns.first?.files.first?.rawStorageData, pdfBytes)
    }

    @MainActor
    func testHistoryStoreRoundTripDeleteAndCorruptRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageRaw = await Self.makeTestImage()
        let image = try XCTUnwrap(imageRaw)
        let usage = ChatStreamUsage(promptTokens: 12, completionTokens: 34, generationTokensPerSecond: 55.5)
        let turnID = UUID()
        let sessionID = UUID()
        let created = Date(timeIntervalSince1970: 1_700_000_000)

        let turn = AskAIConversation.Turn(
            id: turnID,
            question: "What is in this screenshot?",
            images: [image],
            answer: "Checking...\n\nA small square.",
            reasoning: "Looking closely.",
            isStreaming: false,
            wasStopped: false,
            replyStart: 13,
            usage: usage
        )

        let history = AskAIHistoryStore(directory: dir)
        try history.save(
            id: sessionID,
            createdAt: created,
            model: "qwen-vlm",
            command: nil,
            allowThinking: true,
            systemPrompt: "Be brief.",
            turns: [turn],
            now: created.addingTimeInterval(10)
        )

        XCTAssertEqual(history.summaries.count, 1)
        XCTAssertEqual(history.summaries[0].title, "What is in this screenshot?")
        XCTAssertEqual(history.summaries[0].snippet, "A small square.")

        let reloadedStore = AskAIHistoryStore(directory: dir)
        XCTAssertEqual(reloadedStore.summaries.first?.title, "What is in this screenshot?")

        let (session, imagesByTurn, _, _) = try await reloadedStore.loadSession(id: sessionID)
        XCTAssertEqual(session.model, "qwen-vlm")
        XCTAssertTrue(session.allowThinking)
        XCTAssertEqual(session.turns.first?.usage, usage)
        XCTAssertEqual(imagesByTurn[turnID]?.first?.id, image.id)
        XCTAssertEqual(imagesByTurn[turnID]?.first?.jpegData, image.jpegData)

        // Corrupt index + stray broken JSON still recover valid sessions.
        try Data("{not-json".utf8).write(to: dir.appendingPathComponent("index.json"))
        try Data("{broken".utf8).write(to: dir.appendingPathComponent("corrupt.json"))
        let recovered = AskAIHistoryStore(directory: dir)
        XCTAssertEqual(recovered.summaries.map(\.id), [sessionID])

        // Delete removes both session JSON and its image directory.
        try recovered.delete(id: sessionID)
        XCTAssertTrue(recovered.summaries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionID.uuidString).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(sessionID.uuidString)-images").path))
    }

    @MainActor
    func testOpenHistorySessionRestoresConversationForFollowUp() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIHistoryResume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        store.prefs.defaultModel = "default-llm"
        let history = AskAIHistoryStore(directory: dir.appendingPathComponent("history", isDirectory: true))
        let controller = AskAIController(store: store, history: history)

        let imageRaw = await Self.makeTestImage()
        let image = try XCTUnwrap(imageRaw)
        let profile = AskAIProfile(model: "vision-model", systemPrompt: "Be brief.", allowThinking: true, autoCopy: false)
        let chat = ScriptedChat([[.content("It is a square.")]])

        controller.conversation.begin(profile: profile, command: nil)
        XCTAssertTrue(controller.conversation.send("Describe this", images: [image], using: chat))
        try await waitUntilDone(controller.conversation)

        let savedID = try XCTUnwrap(controller.currentSessionID)
        XCTAssertEqual(history.summaries.count, 1)

        // Reset, then reopen from history.
        controller.handle(.newConversation)
        XCTAssertTrue(controller.conversation.isEmpty)
        XCTAssertNil(controller.sessionModel)

        await controller.openHistorySession(savedID)
        XCTAssertEqual(controller.currentSessionID, savedID)
        XCTAssertEqual(controller.sessionModel, "vision-model")
        XCTAssertEqual(controller.sessionAllowThinking, true)
        XCTAssertEqual(controller.conversation.turns.count, 1)
        XCTAssertEqual(controller.conversation.turns[0].images.first?.jpegData, image.jpegData)

        let restoredProfile = try XCTUnwrap(controller.conversation.profile)
        let messages = AskAIConversation.messages(
            profile: restoredProfile,
            history: controller.conversation.turns,
            question: "What color?"
        )
        XCTAssertEqual(messages.map(\.role), [.system, .user, .assistant, .user])
        XCTAssertEqual(messages[1].content, "Describe this")
        XCTAssertEqual(messages[1].imageURLs, [image.dataURL])
        XCTAssertEqual(messages[2].content, "It is a square.")
        XCTAssertEqual(messages[3].content, "What color?")
    }

    @MainActor
    func testDeletingActiveHistoryDoesNotSaveItAgain() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIHistoryDelete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        let historyDir = dir.appendingPathComponent("history", isDirectory: true)
        let history = AskAIHistoryStore(directory: historyDir)
        let controller = AskAIController(store: store, history: history)
        let profile = AskAIProfile(model: "m", systemPrompt: "", allowThinking: false, autoCopy: false)

        controller.conversation.restore(profile: profile, command: nil, turns: [
            .init(question: "Delete this chat", answer: "First answer", isStreaming: false),
        ])
        controller.saveCurrentConversation()
        let deletedID = try XCTUnwrap(controller.currentSessionID)
        controller.deleteHistorySession(deletedID)
        controller.handle(.newConversation)
        XCTAssertEqual(AskAIHistoryStore(directory: historyDir).summaries, [])

        controller.conversation.restore(profile: profile, command: nil, turns: [
            .init(question: "Clear this chat", answer: "Second answer", isStreaming: false),
        ])
        controller.saveCurrentConversation()
        controller.clearHistory()
        controller.shutdown()
        XCTAssertEqual(AskAIHistoryStore(directory: historyDir).summaries, [])
    }

    @MainActor
    private func makeHistoryController() throws -> (dir: URL, controller: AskAIController) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIHistory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let store = AskAIStore(url: dir.appendingPathComponent("ask-ai.json"))
        store.prefs.defaultModel = "m"
        let history = AskAIHistoryStore(directory: dir.appendingPathComponent("history", isDirectory: true))
        return (dir, AskAIController(store: store, history: history))
    }

    private static let plainProfile = AskAIProfile(model: "m", systemPrompt: "", allowThinking: false, autoCopy: false)

    @MainActor
    private func saveSession(_ question: String, images: [AskAIImage] = [], at date: Date,
                             in history: AskAIHistoryStore) throws -> UUID {
        let id = UUID()
        try history.save(id: id, createdAt: date, model: "m", command: nil, allowThinking: false, systemPrompt: "",
                         turns: [.init(question: question, images: images, answer: "a", isStreaming: false)], now: date)
        return id
    }

    @MainActor
    func testReadingSavedConversationKeepsHistoryOrder() async throws {
        let (_, controller) = try makeHistoryController()
        let old = try saveSession("old", at: Date(timeIntervalSince1970: 1_000), in: controller.history)
        _ = try saveSession("new", at: Date(timeIntervalSince1970: 2_000), in: controller.history)

        await controller.openHistorySession(old)
        XCTAssertEqual(controller.conversation.turns.map(\.question), ["old"])
        controller.handle(.newConversation)

        XCTAssertEqual(controller.history.summaries.map(\.title), ["new", "old"])
        XCTAssertEqual(controller.history.summaries.last?.updatedAt, Date(timeIntervalSince1970: 1_000))
    }

    @MainActor
    func testNewConversationWhileStreamingSavesAnswerAsStopped() async throws {
        let (_, controller) = try makeHistoryController()
        controller.conversation.begin(profile: Self.plainProfile, command: nil)
        controller.conversation.send("q", using: ScriptedChat([[.content("a")]]))
        controller.handle(.newConversation)

        let id = try XCTUnwrap(controller.history.summaries.first?.id)
        let loaded = try await controller.history.loadSession(id: id)
        XCTAssertEqual(loaded.session.turns.map(\.wasStopped), [true])
    }

    func testImageToolRequiresOnlyThePrompt() throws {
        let body = try JSONSerialization.jsonObject(with: ChatCompletionBody(
            model: "m", messages: [ChatMessage(role: .user, content: "draw a cat")],
            allowThinking: false, tools: [AskAITool.generateImage]
        ).encoded()) as! [String: Any]
        let function = (body["tools"] as! [[String: Any]])[0]["function"] as! [String: Any]
        let parameters = function["parameters"] as! [String: Any]
        XCTAssertEqual((parameters["properties"] as! [String: Any]).keys.sorted(), ["aspect_ratio", "prompt"])
        XCTAssertEqual(parameters["required"] as? [String], ["prompt"])
    }

    func testImageGenerationPrefsDecode() throws {
        let prefs = try JSONDecoder().decode(AskAIPrefs.self, from: Data("""
            {"defaultTools":{"enabled":true,"imageGeneration":true},"imageGenModel":"z-image-turbo","imageGenQuantize":8}
            """.utf8))
        XCTAssertEqual(AskAITool.tools(for: prefs.defaultTools, vision: false).map(\.name),
                       ["web_search", "fetch_url", "generate_image"])
        XCTAssertEqual(prefs.imageGenConfig, AskAIImageGenConfig(model: .zImageTurbo, quantize: 8))

        let unsupported = try JSONDecoder().decode(
            AskAIPrefs.self, from: Data(#"{"imageGenModel":"schnell","imageGenQuantize":5}"#.utf8))
        XCTAssertEqual(unsupported.imageGenConfig, AskAIImageGenConfig())
    }

    func testImageGeneratorRunsTheModelsTool() async throws {
        let png = try XCTUnwrap(Self.testPNG())
        let dir = try makeImageTool(.zImageTurbo, script: """
            printf '%s\\n' "$@" > "$(dirname "$0")/args"
            for output; do :; done
            cp "$(dirname "$0")/fixture.png" "$output"
            """)
        try png.write(to: dir.appendingPathComponent("fixture.png"))

        let image = try await LocalImageGenerator.generate(
            prompt: " a puffin\n", aspectRatio: "9:16",
            config: AskAIImageGenConfig(model: .zImageTurbo, quantize: 8), searchDirectories: [dir.path]
        )
        XCTAssertEqual(image.thumbnail.width, 8)
        let args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(args.dropLast(), [
            "--model", "z-image-turbo", "--prompt", "a puffin", "--steps", "9", "--quantize", "8",
            "--width", "720", "--height", "1280", "--no-exif", "--low-ram", "--output",
        ])
    }

    func testImageGeneratorReportsTheLastErrorLine() async throws {
        let dir = try makeImageTool(.flux2Klein4B, script: """
            printf 'Traceback\\n  File "x"\\nAccess to model is restricted.\\n\\n' >&2
            exit 3
            """)
        do {
            _ = try await LocalImageGenerator.generate(prompt: "a", aspectRatio: nil, config: AskAIImageGenConfig(),
                                                       searchDirectories: [dir.path])
            XCTFail("expected an error")
        } catch let error as LocalImageGeneratorError {
            XCTAssertEqual(error, .processFailed(status: 3, detail: "Access to model is restricted."))
        }
    }

    func testCancellingImageGenerationEndsTheProcess() async throws {
        let dir = try makeImageTool(.flux2Klein4B, script: """
            echo $$ > "$(dirname "$0")/pid"
            exec sleep 60
            """)
        let task = Task {
            try await LocalImageGenerator.generate(prompt: "a", aspectRatio: nil, config: AskAIImageGenConfig(),
                                                   searchDirectories: [dir.path])
        }
        let pidFile = dir.appendingPathComponent("pid")
        let deadline = ContinuousClock.now + .seconds(5)
        var pid: pid_t?
        while pid == nil, ContinuousClock.now < deadline {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let running = try XCTUnwrap(pid)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(kill(running, 0), -1)
    }

    @MainActor
    func testGeneratedImageIsShownAndSavedButNotSentToTheModel() async throws {
        let (_, controller) = try makeHistoryController()
        let made = await Self.makeTestImage()
        let image = try XCTUnwrap(made)
        let chat = ScriptedChat([
            [.toolCall(ChatToolCallDelta(index: 0, id: "c1", name: "generate_image",
                                         arguments: #"{"prompt":"a snowy cabin"}"#))],
            [.content("Here is your cabin.")],
        ])
        controller.conversation.begin(profile: Self.plainProfile, command: nil)
        XCTAssertTrue(controller.conversation.send("Draw a snowy cabin", tools: [AskAITool.generateImage],
                                                   using: chat, runner: StubImageGenToolRunner(image: image)))
        try await waitUntilDone(controller.conversation)

        let turn = try XCTUnwrap(controller.conversation.turns.first)
        XCTAssertEqual(turn.activities, [AskAIToolActivity(kind: .image, detail: "a snowy cabin", isRunning: false)])
        XCTAssertEqual(turn.generatedImages.map(\.id), [image.id])
        let secondRound = chat.bodies[1]["messages"] as! [[String: Any]]
        XCTAssertEqual(secondRound.map { $0["role"] as? String }, ["user", "assistant", "tool"])

        let savedID = try XCTUnwrap(controller.currentSessionID)
        controller.handle(.newConversation)
        await controller.openHistorySession(savedID)
        XCTAssertEqual(controller.conversation.turns.first?.generatedImages.map(\.jpegData), [image.jpegData])
    }

    @MainActor
    func testStoppingDropsTheUnfinishedToolLine() async throws {
        let conversation = AskAIConversation()
        conversation.begin(profile: Self.plainProfile, command: nil)
        let chat = ScriptedChat([[.toolCall(ChatToolCallDelta(index: 0, id: "c1", name: "generate_image",
                                                              arguments: #"{"prompt":"a whale"}"#))]])
        XCTAssertTrue(conversation.send("Draw a whale", tools: [AskAITool.generateImage],
                                        using: chat, runner: HangingToolRunner()))
        let deadline = ContinuousClock.now + .seconds(5)
        while conversation.turns[0].activities.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(conversation.turns[0].activities.map(\.isRunning), [true])
        conversation.stop()
        XCTAssertEqual(conversation.turns[0].activities, [])
    }

    @MainActor
    func testReopenedConversationKeepsToolResults() async throws {
        let (_, controller) = try makeHistoryController()
        let chat = ScriptedChat([
            [.toolCall(ChatToolCallDelta(index: 0, id: "c1", name: "web_search", arguments: #"{"query":"mlx"}"#))],
            [.content("Done.")],
        ])
        controller.conversation.begin(profile: Self.plainProfile, command: nil)
        controller.conversation.send("q", tools: [AskAITool.webSearch], using: chat, runner: StubToolRunner())
        try await waitUntilDone(controller.conversation)
        let original = controller.conversation.turns
        XCTAssertEqual(original[0].exchanges.map(\.role), [.assistant, .tool])

        let id = try XCTUnwrap(controller.currentSessionID)
        controller.handle(.newConversation)
        await controller.openHistorySession(id)
        XCTAssertEqual(controller.conversation.turns, original)
    }

    @MainActor
    func testNewConversationCancelsHistoryLoad() async throws {
        let (_, controller) = try makeHistoryController()
        let made = await Self.makeTestImage()
        let image = try XCTUnwrap(made)
        let id = try saveSession("saved", images: [image], at: Date(), in: controller.history)

        let load = Task { await controller.openHistorySession(id) }
        await Task.yield()
        controller.handle(.newConversation)
        await load.value
        XCTAssertTrue(controller.conversation.isEmpty)
        XCTAssertNil(controller.currentSessionID)
    }

    @MainActor
    func testHistoryWriteFailureShowsNotice() async throws {
        let (dir, controller) = try makeHistoryController()
        try Data().write(to: dir.appendingPathComponent("history"))
        controller.conversation.begin(profile: Self.plainProfile, command: nil)
        controller.conversation.send("q", using: ScriptedChat([[.content("a")]]))
        try await waitUntilDone(controller.conversation)
        XCTAssertNotNil(controller.notice)
        XCTAssertEqual(controller.history.summaries, [])
    }

    @MainActor
    func testDocumentLimitCountsEarlierTurns() async throws {
        let (dir, controller) = try makeHistoryController()
        func documents(_ count: Int) -> [AskAIFile] {
            (0..<count).map {
                AskAIFile(filename: "\($0).pdf", byteCount: 1,
                          payload: .document(mimeType: "application/pdf", data: Data([1])))
            }
        }
        controller.conversation.restore(profile: Self.plainProfile, command: nil, turns: [
            .init(question: "q", files: documents(AskAIFile.maxCount), answer: "a", isStreaming: false),
            .init(question: "failed", files: documents(1), error: "boom", isStreaming: false),
        ])
        XCTAssertEqual(controller.conversation.resentDocumentCount, AskAIFile.maxCount)

        let textURL = dir.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: textURL)
        await controller.attachURLs([textURL])
        controller.draft = "and this?"
        controller.submit()
        XCTAssertNil(controller.notice)

        let pdfURL = dir.appendingPathComponent("extra.pdf")
        try Data("%PDF".utf8).write(to: pdfURL)
        await controller.attachURLs([pdfURL])
        controller.submit()
        XCTAssertEqual(
            controller.notice?.text,
            "A conversation can hold up to 5 PDF, Word, or PowerPoint files. Press ⌘N to start a new one."
        )
        XCTAssertEqual(controller.draft, "and this?")

        controller.handle(.newConversation)
        controller.submit()
        XCTAssertNil(controller.notice)
    }

    @MainActor
    func testFailedAttachmentCancelsQueuedSend() async throws {
        let (dir, controller) = try makeHistoryController()
        let url = dir.appendingPathComponent("big.txt")
        try Data(count: AskAIFile.maxTextBytes + 1).write(to: url)
        let attach = Task { await controller.attachURLs([url]) }
        await Task.yield()
        controller.draft = "Summarize"
        controller.submit()
        await attach.value
        XCTAssertEqual(controller.notice?.text, "big.txt exceeds the 2 MB limit.")
    }

    @MainActor
    func testSVGAttachesAsTextAndBrokenImageShowsNotice() async throws {
        let (dir, controller) = try makeHistoryController()
        controller.setAvailableModels([.init(id: "m", modelType: "vlm")])
        let svg = dir.appendingPathComponent("logo.svg")
        try Data("<svg/>".utf8).write(to: svg)
        await controller.attachURLs([svg])
        XCTAssertEqual(controller.fileAttachments.map(\.payload), [.text("<svg/>")])

        let png = dir.appendingPathComponent("broken.png")
        try Data("not a png".utf8).write(to: png)
        await controller.attachURLs([png])
        XCTAssertEqual(controller.notice?.text, "Couldn't read broken.png.")
    }

    func testFilePickerOffersTypesMacOSDoesNotKnowAsText() throws {
        for ext in ["ts", "rs", "go", "css", "docx"] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(AskAIFile.openPanelContentTypes.contains { type.conforms(to: $0) }, ext)
        }
    }

    @MainActor
    func testHistoryOffSavesNothing() async throws {
        let (_, controller) = try makeHistoryController()
        controller.store.prefs.saveHistory = false
        controller.conversation.begin(profile: Self.plainProfile, command: nil)
        controller.conversation.send("q", using: ScriptedChat([[.content("a")]]))
        try await waitUntilDone(controller.conversation)
        XCTAssertEqual(controller.history.summaries, [])

        let old = try JSONDecoder().decode(AskAIPrefs.self, from: Data("{}".utf8))
        XCTAssertTrue(old.saveHistory)
    }

    @MainActor
    func testClosingHistoryClearsSearch() throws {
        let (_, controller) = try makeHistoryController()
        controller.toggleHistory()
        controller.historyQuery = "mlx"
        controller.handle(.escape)
        XCTAssertFalse(controller.showsHistory)
        XCTAssertEqual(controller.historyQuery, "")
    }

    @MainActor
    func testOnlyNewestFailedTurnCanBeRetried() throws {
        let (_, controller) = try makeHistoryController()
        let conversation = controller.conversation
        conversation.restore(profile: Self.plainProfile, command: nil, turns: [
            .init(question: "first", error: "boom", isStreaming: false),
            .init(question: "second", answer: "a", isStreaming: false),
        ])
        XCTAssertNil(conversation.failedTurn)
        conversation.dropFailedTurn()
        XCTAssertEqual(conversation.turns.map(\.question), ["first", "second"])
    }

    @MainActor
    func testRetryReplacesFailedTurnAndKeepsDraft() async throws {
        let (_, controller) = try makeHistoryController()
        var config = AppConfig.default
        config.port = 1
        let services = AppServices(config: config)
        controller.start(services: services, openSettings: {})
        let file = AskAIFile(filename: "notes.txt", byteCount: 5, payload: .text("notes"))
        let failed = AskAIConversation.Turn(question: "q", files: [file], error: "boom", isStreaming: false)
        controller.conversation.restore(profile: Self.plainProfile, command: nil, turns: [
            .init(question: "earlier", answer: "a", isStreaming: false), failed,
        ])
        controller.draft = "next question"

        controller.retryFailedTurn()
        XCTAssertTrue(controller.conversation.isStreaming)
        XCTAssertEqual(controller.conversation.turns.map(\.question), ["earlier", "q"])
        XCTAssertEqual(controller.conversation.turns.last?.files, [file])
        XCTAssertNotEqual(controller.conversation.turns.last?.id, failed.id)
        XCTAssertEqual(controller.draft, "next question")
        controller.conversation.stop()
    }

    /// A directory with an executable script in place of the model's tool.
    private func makeImageTool(_ model: AskAIImageGenModel, script: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskAIImageGen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent(model.executableName)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return dir
    }

    private static func testPNG() -> Data? {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )
        return rep?.representation(using: .png, properties: [:])
    }

    private static func makeTestImage() async -> AskAIImage? {
        guard let png = testPNG() else { return nil }
        return await AskAIImage.make(from: .data(png))
    }

    @MainActor
    private func waitUntilDone(_ conversation: AskAIConversation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while conversation.isStreaming, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(conversation.isStreaming)
    }
}

/// Replies with the next scripted events per request; the last script repeats.
private final class ScriptedChat: ChatStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [[ChatStreamEvent]]
    private var sent: [[String: Any]] = []

    init(_ scripts: [[ChatStreamEvent]]) {
        self.scripts = scripts
    }

    var bodies: [[String: Any]] { lock.withLock { sent } }

    func stream(_ body: ChatCompletionBody) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let json = (try? body.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let events = lock.withLock {
            sent.append(json ?? [:])
            return scripts.count > 1 ? scripts.removeFirst() : scripts[0]
        }
        return AsyncThrowingStream { continuation in
            events.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }
}

private struct StubToolRunner: AskAIToolRunning {
    func run(_ call: ChatToolCall) async -> AskAIToolResult {
        AskAIToolResult(text: #"{"ok":true,"results":[]}"#)
    }
}

private struct StubImageGenToolRunner: AskAIToolRunning {
    let image: AskAIImage

    func run(_ call: ChatToolCall) async -> AskAIToolResult {
        AskAIToolResult(text: #"{"ok":true,"note":"Generated."}"#, generatedImage: image)
    }
}

/// Runs until the task is cancelled.
private struct HangingToolRunner: AskAIToolRunning {
    func run(_ call: ChatToolCall) async -> AskAIToolResult {
        try? await Task.sleep(for: .seconds(60))
        return AskAITool.failure("cancelled", "Cancelled.")
    }
}
