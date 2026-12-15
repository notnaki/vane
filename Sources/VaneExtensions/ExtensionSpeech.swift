import AVFoundation
import vane

/// `chrome.tts` and `chrome.ttsEngine` for system WebKit, which has neither. One queue for every
/// extension, as Chrome has: macOS's voices speak through `AVSpeechSynthesizer`, and an engine
/// extension's voices (its manifest's `tts_engine`, or `ttsEngine.updateVoices`) are offered to
/// `tts.speak` beside them; speech for those goes to the engine's `onSpeak`, which is woken for it.
/// Vendor resources remain unchanged.
@MainActor final class ExtensionSpeech: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = ExtensionSpeech()
    nonisolated static let finalTypes: Set<String> = ["end", "interrupted", "cancelled", "error"]
    nonisolated static let nativeEvents = ["start", "end", "word", "interrupted", "cancelled", "error", "pause", "resume"]

    private final class Utterance {
        let id: Int, owner: String, text: String
        var native: AVSpeechUtterance?
        var engine: String?
        var options: [String: Any] = [:]
        var events: [[String: Any]] = []
        var done = false
        init(id: Int, owner: String, text: String) { self.id = id; self.owner = owner; self.text = text }
    }

    private struct Engine {
        let profileID: UUID, extensionID: String
        var voices: [[String: Any]]
        let wake: () -> Void
        var inbox: [[String: Any]] = []
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var utterances: [Int: Utterance] = [:]
    private var queue: [Int] = []
    private var current: Int?
    private var nextID = 1
    private var engines: [String: Engine] = [:]
    /// Fires on every event, engine message and voice change.
    let changed = ExtensionSignal()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: Voices

    func voices(profileID: UUID) -> [[String: Any]] {
        engines.values.filter { $0.profileID == profileID }.flatMap { engine in
            engine.voices.map { $0.merging(["extensionId": engine.extensionID, "remote": $0["remote"] ?? false]) { old, _ in old } }
        } + AVSpeechSynthesisVoice.speechVoices().map {
            ["voiceName": $0.name, "lang": $0.language, "remote": false, "eventTypes": Self.nativeEvents]
        }
    }

    /// The engine voices an extension declares, checked: names, languages and event types only.
    nonisolated static func engineVoices(_ value: Any?) -> [[String: Any]] {
        (value as? [[String: Any]] ?? []).compactMap { voice in
            guard let name = voice["voiceName"] as? String, !name.isEmpty else { return nil }
            var entry: [String: Any] = ["voiceName": name, "eventTypes": (voice["eventTypes"] as? [String] ?? []).filter(nativeEvents.contains)]
            if let lang = voice["lang"] as? String { entry["lang"] = lang }
            if let remote = voice["remote"] as? Bool { entry["remote"] = remote }
            return entry
        }
    }

    /// An engine extension started: its manifest's voices until it updates them.
    func loaded(owner: String, profileID: UUID, extensionID: String, manifest: [String: Any], wake: @escaping () -> Void) {
        guard (manifest["permissions"] as? [String])?.contains("ttsEngine") == true else { return }
        engines[owner] = Engine(profileID: profileID, extensionID: extensionID,
                                voices: Self.engineVoices((manifest["tts_engine"] as? [String: Any])?["voices"]), wake: wake)
        changed.fire()
    }

    /// An extension stopped: its speech ends, and so does any speech its engine was making.
    func unloaded(owner: String) {
        let engine = engines.removeValue(forKey: owner) != nil
        for id in queue where utterances[id]?.owner == owner || utterances[id]?.engine == owner { finish(id, type: "cancelled") }
        queue.removeAll { utterances[$0] == nil || utterances[$0]!.done }
        if let id = current, let utterance = utterances[id], utterance.owner == owner || utterance.engine == owner {
            stopCurrent(type: "interrupted")
            startNext()
        }
        if engine { changed.fire() }
    }

    // MARK: Speaking

    /// Checks `options` as Chrome does and keeps what speaking needs.
    nonisolated static func checked(_ text: String, _ options: [String: Any]) throws -> [String: Any] {
        guard text.utf16.count <= 32_768 else { throw ExtensionHost.Failure("Utterance length is too long.") }
        func number(_ key: String, _ range: ClosedRange<Double>, _ error: String) throws {
            guard let raw = options[key] else { return }
            guard let value = (raw as? NSNumber)?.doubleValue, range.contains(value) else { throw ExtensionHost.Failure(error) }
        }
        try number("rate", 0.1...10, "Invalid rate.")
        try number("pitch", 0...2, "Invalid pitch.")
        try number("volume", 0...1, "Invalid volume.")
        if let lang = options["lang"], (lang as? String).map({ $0.isEmpty || Locale.Language(identifier: $0).languageCode == nil }) ?? true {
            throw ExtensionHost.Failure("Invalid lang.")
        }
        return options.filter { ["voiceName", "lang", "gender", "rate", "pitch", "volume", "enqueue", "extensionId"].contains($0.key) }
    }

    /// Chrome's rate (1 is normal, 10 the fastest) on AVSpeech's 0…1 scale, where 0.5 is normal.
    // ponytail: linear on each side of normal; AVSpeech tops out near Chrome's 4.
    nonisolated static func rate(_ chrome: Double) -> Float {
        let normal = AVSpeechUtteranceDefaultSpeechRate, fastest = AVSpeechUtteranceMaximumSpeechRate
        return chrome <= 1 ? normal * Float(chrome) : min(fastest, normal + (fastest - normal) * Float((chrome - 1) / 3))
    }

    func speak(_ text: String, options raw: [String: Any], owner: String, profileID: UUID) throws -> Int {
        let options = try Self.checked(text, raw)
        let id = nextID
        nextID += 1
        let utterance = Utterance(id: id, owner: owner, text: text)
        let name = options["voiceName"] as? String, extensionID = options["extensionId"] as? String
        if name != nil || extensionID != nil, let (key, _) = engines.first(where: { _, engine in
            engine.profileID == profileID && (extensionID == nil || engine.extensionID == extensionID)
                && (name == nil || engine.voices.contains { $0["voiceName"] as? String == name })
        }) {
            utterance.engine = key
            utterance.options = options.filter { ["voiceName", "lang", "gender", "rate", "pitch", "volume"].contains($0.key) }
        } else {
            let spoken = text.hasPrefix("<speak") ? AVSpeechUtterance(ssmlRepresentation: text) ?? AVSpeechUtterance(string: text) : AVSpeechUtterance(string: text)
            spoken.voice = name.flatMap { name in AVSpeechSynthesisVoice.speechVoices().first { $0.name == name } }
                ?? (options["lang"] as? String).flatMap(AVSpeechSynthesisVoice.init(language:))
            if let rate = (options["rate"] as? NSNumber)?.doubleValue { spoken.rate = Self.rate(rate) }
            if let pitch = (options["pitch"] as? NSNumber)?.floatValue { spoken.pitchMultiplier = min(2, max(0.5, pitch)) }
            if let volume = (options["volume"] as? NSNumber)?.floatValue { spoken.volume = volume }
            utterance.native = spoken
        }
        if options["enqueue"] as? Bool != true { interrupt() }
        utterances[id] = utterance
        queue.append(id)
        if current == nil { startNext() }
        return id
    }

    /// Chrome's `stop`: only the extension whose speech is playing ends it, with the queue.
    func stop(owner: String) {
        if let id = current, utterances[id]?.owner != owner { return }
        interrupt()
    }

    private func interrupt() {
        for id in queue { finish(id, type: "cancelled") }
        queue.removeAll()
        stopCurrent(type: "interrupted")
    }

    private func stopCurrent(type: String) {
        guard let id = current, let utterance = utterances[id] else { return }
        current = nil
        if utterance.native != nil { synthesizer.stopSpeaking(at: .immediate) }
        else if let engine = utterance.engine { send(engine, ["type": "stop"]) }
        finish(id, type: type)
    }

    private func startNext() {
        while current == nil, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let utterance = utterances[id], !utterance.done else { continue }
            current = id
            if let native = utterance.native {
                synthesizer.speak(native)
            } else if let engine = utterance.engine, engines[engine] != nil {
                send(engine, ["type": "speak", "id": id, "utterance": utterance.text, "options": utterance.options])
            } else {
                current = nil
                finish(id, type: "error", extra: ["errorMessage": "The voice's extension is not running."])
            }
        }
    }

    func pause() {
        guard let id = current, let utterance = utterances[id] else { return }
        if utterance.native != nil { synthesizer.pauseSpeaking(at: .immediate) }
        else if let engine = utterance.engine { send(engine, ["type": "pause"]) }
    }

    func resume() {
        guard let id = current, let utterance = utterances[id] else { return }
        if utterance.native != nil { synthesizer.continueSpeaking() }
        else if let engine = utterance.engine { send(engine, ["type": "resume"]) }
    }

    var isSpeaking: Bool { current != nil }

    private func event(_ id: Int, type: String, extra: [String: Any] = [:]) {
        guard let utterance = utterances[id], !utterance.done else { return }
        utterance.events.append(["type": type].merging(extra) { _, new in new })
        changed.fire()
    }

    private func finish(_ id: Int, type: String, extra: [String: Any] = [:]) {
        event(id, type: type, extra: extra)
        utterances[id]?.done = true
        // Kept a minute for an `onEvent` reader still catching up.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            self?.utterances[id] = nil
        }
    }

    /// `tts.events`: the utterance's events after the first `after`, held until there are some.
    func events(id: Int, after: Int, owner: String) async -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(25)
        while let utterance = utterances[id], utterance.owner == owner {
            let new = Array(utterance.events.dropFirst(after))
            if !new.isEmpty || utterance.done || deadline <= .now { return ["events": new, "done": utterance.done && new.isEmpty] }
            await changed.next(within: deadline - .now)
        }
        return ["events": [Any](), "done": true]
    }

    // MARK: Engines

    private func send(_ engine: String, _ message: [String: Any]) {
        engines[engine]?.inbox.append(message)
        engines[engine]?.wake()
        changed.fire()
    }

    /// `tts.engine.next`: the engine's waiting messages, held until there are some.
    func messages(owner: String) async -> [[String: Any]] {
        let deadline = ContinuousClock.now + .seconds(25)
        while engines[owner] != nil {
            if let inbox = engines[owner]?.inbox, !inbox.isEmpty || deadline <= .now {
                engines[owner]?.inbox = []
                return inbox
            }
            await changed.next(within: deadline - .now)
        }
        return []
    }

    func updateVoices(owner: String, voices: Any?) throws {
        guard engines[owner] != nil else { throw ExtensionHost.Failure("This extension is not a speech engine.") }
        engines[owner]?.voices = Self.engineVoices(voices)
        changed.fire()
    }

    /// An engine's `sendTtsEvent`, for the utterance it is speaking now.
    func engineEvent(owner: String, id: Int, event raw: [String: Any]) throws {
        guard let type = raw["type"] as? String, Self.nativeEvents.contains(type) || ["marker", "sentence"].contains(type) else {
            throw ExtensionHost.Failure("Invalid event type.")
        }
        guard current == id, utterances[id]?.engine == owner else { return }
        let extra = raw.filter { ["charIndex", "length", "errorMessage"].contains($0.key) }
        if Self.finalTypes.contains(type) {
            current = nil
            finish(id, type: type, extra: extra)
            startNext()
        } else {
            event(id, type: type, extra: extra)
        }
    }

    // MARK: AVSpeechSynthesizerDelegate, on the main queue in order

    private func native(_ spoken: AVSpeechUtterance) -> Int? {
        guard let id = current, utterances[id]?.native === spoken else { return nil }
        return id
    }

    nonisolated private func main(_ spoken: AVSpeechUtterance, _ body: @escaping @MainActor (ExtensionSpeech, AVSpeechUtterance) -> Void) {
        nonisolated(unsafe) let spoken = spoken
        DispatchQueue.main.async { MainActor.assumeIsolated { body(ExtensionSpeech.shared, spoken) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in speech.native(spoken).map { speech.event($0, type: "start", extra: ["charIndex": 0]) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in
            speech.native(spoken).map { speech.event($0, type: "word", extra: ["charIndex": range.location, "length": range.length]) }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in speech.native(spoken).map { speech.event($0, type: "pause") } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in speech.native(spoken).map { speech.event($0, type: "resume") } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in
            guard let id = speech.native(spoken) else { return }
            speech.current = nil
            speech.finish(id, type: "end", extra: ["charIndex": speech.utterances[id]?.text.utf16.count ?? 0])
            speech.startNext()
        }
    }

    /// Only macOS's own cancels land here; Vane's stops have moved on already.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        main(utterance) { speech, spoken in
            guard let id = speech.native(spoken) else { return }
            speech.current = nil
            speech.finish(id, type: "interrupted")
            speech.startNext()
        }
    }

    // MARK: Bridge

    /// `tts.<op>` and `tts.engine.<op>`; `owner` is the extension in its profile.
    func answer(_ operation: String, _ arguments: [String: Any], manifest: [String: Any],
                owner: String, profileID: UUID) async throws -> Any {
        let permission = operation.hasPrefix("tts.engine.") ? "ttsEngine" : "tts"
        guard ExtensionDownloadsAPI.declared(manifest, permission) else {
            throw ExtensionHost.Failure("This extension has not requested the \(permission) permission.")
        }
        switch operation {
        case "tts.speak":
            return try speak(arguments["utterance"] as? String ?? "", options: arguments["options"] as? [String: Any] ?? [:],
                             owner: owner, profileID: profileID)
        case "tts.events":
            return await events(id: (arguments["id"] as? NSNumber)?.intValue ?? 0, after: (arguments["after"] as? NSNumber)?.intValue ?? 0, owner: owner)
        case "tts.stop": stop(owner: owner)
        case "tts.pause": pause()
        case "tts.resume": resume()
        case "tts.isSpeaking": return isSpeaking
        case "tts.voices": return voices(profileID: profileID)
        case "tts.voicesWatch": return await changed.watch(after: arguments["after"] as? String) { voices(profileID: profileID) }
        case "tts.engine.next": return ["messages": await messages(owner: owner)]
        case "tts.engine.voices": try updateVoices(owner: owner, voices: arguments["voices"])
        case "tts.engine.event":
            try engineEvent(owner: owner, id: (arguments["id"] as? NSNumber)?.intValue ?? 0, event: arguments["event"] as? [String: Any] ?? [:])
        default: throw ExtensionHost.Failure("Vane does not answer \(operation).")
        }
        return NSNull()
    }

    // Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `define` and `declared`.
    nonisolated static let script = #"""
        {
          \#(ExtensionChromeSettings.watched)
          const plain = value => value === undefined ? undefined : JSON.parse(JSON.stringify(value));
          const fail = error => console.error(error);
          if (declared.has('tts')) define(api, 'tts', {
            speak(utterance, options, callback) {
              if (typeof options === 'function') [options, callback] = [{}, options];
              const onEvent = options?.onEvent, sent = {...options};
              delete sent.onEvent;
              return answer(ask('tts.speak', {utterance: String(utterance), options: plain(sent)}).then(id => {
                if (typeof onEvent !== 'function') return;
                (async () => {
                  for (let after = 0;;) {
                    const {events, done} = await ask('tts.events', {id, after}).catch(() => ({events: [], done: true}));
                    after += events.length;
                    for (const event of events) try { onEvent(event); } catch (error) { fail(error); }
                    if (done) break;
                  }
                })();
              }), callback);
            },
            stop() { ask('tts.stop').catch(fail); },
            pause() { ask('tts.pause').catch(fail); },
            resume() { ask('tts.resume').catch(fail); },
            isSpeaking: callback => answer(ask('tts.isSpeaking'), callback),
            getVoices: callback => answer(ask('tts.voices'), callback),
            onVoicesChanged: watched('tts.voicesWatch', () => ({}), listener => listener())
          });
          if (declared.has('ttsEngine')) {
            const listeners = {speak: new Set(), stop: new Set(), pause: new Set(), resume: new Set()};
            let polling = false;
            // Each `speak` brings its own `sendTtsEvent`, bound to that utterance.
            const poll = async () => {
              if (polling) return;
              polling = true;
              while (Object.values(listeners).some(set => set.size)) {
                const {messages = []} = await ask('tts.engine.next').catch(async error => {
                  fail(error);
                  await new Promise(resolve => setTimeout(resolve, 2000));
                  return {};
                });
                for (const message of messages) for (const listener of [...(listeners[message.type] ?? [])]) try {
                  if (message.type !== 'speak') { listener(); continue; }
                  listener(message.utterance, message.options,
                           event => { ask('tts.engine.event', {id: message.id, event: plain(event ?? {})}).catch(fail); });
                } catch (error) { fail(error); }
              }
              polling = false;
            };
            const channel = set => Object.freeze({
              addListener(listener) { if (typeof listener !== 'function') throw new TypeError('Listener must be a function'); set.add(listener); poll(); },
              removeListener(listener) { set.delete(listener); },
              hasListener: listener => set.has(listener),
              hasListeners: () => set.size > 0
            });
            define(api, 'ttsEngine', {
              updateVoices(voices) { ask('tts.engine.voices', {voices: plain(voices ?? [])}).catch(fail); },
              onSpeak: channel(listeners.speak), onStop: channel(listeners.stop),
              onPause: channel(listeners.pause), onResume: channel(listeners.resume),
              // Never fire: Vane asks engines through onSpeak, and has no language packs to manage.
              onSpeakWithAudioStream: event(), onInstallLanguageRequest: event(),
              onUninstallLanguageRequest: event(), onLanguageStatusRequest: event()
            });
          }
        }
        """#
}
