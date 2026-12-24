import AppKit
import IOKit.pwr_mgt
import NaturalLanguage
import vane

/// `chrome.system.cpu`, `system.memory`, `system.storage`, `system.display`, `power`, `idle` and
/// `i18n.detectLanguage` for system WebKit, which has none of them, answered from macOS.
/// The display functions Chrome offers on ChromeOS only fail with Chrome's own error on a Mac.
/// Vendor resources remain unchanged.
@MainActor enum ExtensionSystem {
    // MARK: system.cpu, system.memory, system.storage

    static func cpu() -> [String: Any] {
        var count: natural_t = 0, info: processor_info_array_t?, size: mach_msg_type_number_t = 0
        var processors: [[String: Any]] = []
        if host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &size) == KERN_SUCCESS, let info {
            defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(size) * vm_size_t(MemoryLayout<integer_t>.stride)) }
            for index in 0..<Int(count) {
                func ticks(_ state: Int32) -> Double { Double(UInt32(bitPattern: info[index * Int(CPU_STATE_MAX) + Int(state)])) }
                let user = ticks(CPU_STATE_USER) + ticks(CPU_STATE_NICE), kernel = ticks(CPU_STATE_SYSTEM), idle = ticks(CPU_STATE_IDLE)
                processors.append(["usage": ["user": user, "kernel": kernel, "idle": idle, "total": user + kernel + idle]])
            }
        }
        var length = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &length, nil, 0)
        var brand = [CChar](repeating: 0, count: max(length, 1))
        sysctlbyname("machdep.cpu.brand_string", &brand, &length, nil, 0)
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        // ponytail: no instruction-set features; Chrome lists x86 ones only, and Vane's Macs are mostly Apple silicon.
        return ["numOfProcessors": processors.count, "archName": arch, "modelName": String(decoding: brand.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                "features": [String](), "processors": processors, "temperatures": [Double]()]
    }

    static func memory() -> [String: Any] {
        var stats = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        } == KERN_SUCCESS
        let pages = ok ? Double(stats.free_count) + Double(stats.inactive_count) + Double(stats.purgeable_count) : 0
        return ["capacity": Double(ProcessInfo.processInfo.physicalMemory), "availableCapacity": pages * Double(getpagesize())]
    }

    /// Off the main thread: a network or sleeping volume can take its time to answer.
    nonisolated static func storage() async -> [[String: any Sendable]] {
        await Task.detached {
            let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
                                          .volumeIsInternalKey, .volumeUUIDStringKey]
            return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []).compactMap { url in
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                let removable = values.volumeIsRemovable == true || values.volumeIsEjectable == true && values.volumeIsInternal != true
                return ["id": values.volumeUUIDString ?? url.path, "name": values.volumeName ?? url.lastPathComponent,
                        "type": removable ? "removable" : "fixed", "capacity": Double(values.volumeTotalCapacity ?? 0)] as [String: any Sendable]
            }
        }.value
    }

    // MARK: system.display

    /// Displays as Chrome describes them: bounds in points from the main display's top left.
    static func displays() -> [[String: Any]] {
        let screens = NSScreen.screens
        guard let main = screens.first else { return [] }
        func rect(_ frame: NSRect) -> [String: Int] {
            ["left": Int(frame.minX), "top": Int(main.frame.maxY - frame.maxY), "width": Int(frame.width), "height": Int(frame.height)]
        }
        return screens.map { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            let mirror = CGDisplayMirrorsDisplay(id), dpi = 96 * Double(screen.backingScaleFactor)
            return ["id": String(id), "name": screen.localizedName, "mirroringSourceId": mirror == kCGNullDirectDisplay ? "" : String(mirror),
                    "mirroringDestinationIds": [String](), "isPrimary": screen == main, "isInternal": CGDisplayIsBuiltin(id) != 0,
                    "isEnabled": true, "isUnified": false, "dpiX": dpi, "dpiY": dpi, "rotation": Int(CGDisplayRotation(id)),
                    "bounds": rect(screen.frame), "workArea": rect(screen.visibleFrame),
                    "overscan": ["left": 0, "top": 0, "right": 0, "bottom": 0], "modes": [[String: Any]](),
                    "hasTouchSupport": false, "hasAccelerometerSupport": false, "availableDisplayZoomFactors": [Double](),
                    "displayZoomFactor": 1, "activeState": "active"]
        }
    }

    /// Chrome's layout tree, one level deep: each other display against the main one's edge.
    // ponytail: a display that touches only another side display is still placed on the main one.
    static func layout() -> [[String: Any]] {
        displays().compactMap { display in
            guard let id = display["id"] as? String, let bounds = display["bounds"] as? [String: Int],
                  let main = NSScreen.screens.first?.frame else { return nil }
            if display["isPrimary"] as? Bool == true { return ["id": id, "parentId": "", "position": "top", "offset": 0] }
            // Bounds count from the main display's top left corner.
            let left = bounds["left"]!, top = bounds["top"]!
            let position = left >= Int(main.width) ? "right" : left + bounds["width"]! <= 0 ? "left"
                : top + bounds["height"]! <= 0 ? "top" : "bottom"
            let mainID = String(NSScreen.screens.first?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0)
            return ["id": id, "parentId": mainID, "position": position, "offset": ["left", "right"].contains(position) ? top : left]
        }
    }

    private static let displaysChanged: ExtensionSignal = {
        let signal = ExtensionSignal()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { signal.fire() }
        }
        return signal
    }()

    /// A Mac locked and unlocked again between two looks is still "locked" once, as in Chrome.
    private static let screenLocked: ExtensionSignal = {
        let signal = ExtensionSignal()
        DistributedNotificationCenter.default().addObserver(forName: SessionLock.screenIsLocked, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { signal.fire() }
        }
        return signal
    }()

    // MARK: power

    private static var assertions: [String: IOPMAssertionID] = [:]

    /// One request per extension, as in Chrome: a new one replaces the last.
    static func keepAwake(owner: String, level: String, name: String) throws {
        guard ["system", "display"].contains(level) else { throw ExtensionHost.Failure("Invalid level.") }
        release(owner: owner)
        let type = level == "display" ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
        var id: IOPMAssertionID = 0
        guard IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "\(name) keeps the Mac awake" as CFString, &id) == kIOReturnSuccess else {
            throw ExtensionHost.Failure("macOS refused to keep the Mac awake.")
        }
        assertions[owner] = id
    }

    /// Also when the extension stops.
    static func release(owner: String) {
        if let id = assertions.removeValue(forKey: owner) { IOPMAssertionRelease(id) }
    }

    // MARK: idle

    /// Locked while the screen is locked; idle once no input came for `threshold` seconds.
    static func idleState(threshold: Int) -> String {
        if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true { return "locked" }
        return secondsWithoutInput >= Double(threshold) ? "idle" : "active"
    }

    private static var secondsWithoutInput: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)  // kCGAnyInputEventType
    }

    /// Seconds until a watch need read the state again. In use it can't turn idle before
    /// `threshold`, and a locked screen is seen within five; input or an unlock within one.
    nonisolated static func nextLook(state: String, withoutInput: Double, threshold: Int, asleep: Bool) -> Double {
        state == "active" ? min(5, max(1, Double(threshold) - withoutInput)) : asleep ? 5 : 1
    }

    /// Chrome's floor for a detection interval.
    nonisolated static func threshold(_ value: Any?) -> Int { max(15, (value as? NSNumber)?.intValue ?? 60) }

    // MARK: i18n.detectLanguage

    /// Chrome's CLD codes: `zh` for simplified Chinese, `no` for Norwegian.
    nonisolated static func detectLanguage(_ text: String) -> [String: Any] {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(65_536)))
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3).filter { $0.value >= 0.01 }.sorted { $0.value > $1.value }
        let languages = hypotheses.map { language, probability -> [String: Any] in
            let code = ["zh-Hans": "zh", "nb": "no"][language.rawValue] ?? language.rawValue
            return ["language": code, "percentage": Int((probability * 100).rounded(.down))]
        }
        return ["isReliable": (hypotheses.first?.value ?? 0) >= 0.7, "languages": languages]
    }

    // MARK: Bridge

    /// `owner` is the extension in its profile; `name` its display name.
    static func answer(_ operation: String, _ arguments: [String: Any], manifest: [String: Any],
                       owner: String, name: String) async throws -> Any {
        // `system.cpu` and the like are permissions themselves; `i18n` needs none.
        let permission: String? = operation.hasPrefix("system.display") ? "system.display"
            : operation.hasPrefix("system.") ? operation : operation.hasPrefix("i18n.") ? nil : String(operation.prefix { $0 != "." })
        if let permission, !ExtensionDownloadsAPI.declared(manifest, permission) {
            throw ExtensionHost.Failure("This extension has not requested the \(permission) permission.")
        }
        switch operation {
        case "system.cpu": return cpu()
        case "system.memory": return memory()
        case "system.storage": return await storage()
        case "system.display": return displays()
        case "system.displayLayout": return layout()
        case "system.displayWatch": return await displaysChanged.watch(after: arguments["after"] as? String) { displays() }
        case "power.request": try keepAwake(owner: owner, level: arguments["level"] as? String ?? "", name: name)
        case "power.release": release(owner: owner)
        case "idle.query": return idleState(threshold: threshold(arguments["seconds"]))
        case "idle.watch":
            // Chrome polls once a second while anything listens. Not all day and night, though.
            let seconds = threshold(arguments["seconds"])
            return await screenLocked.watch(after: arguments["after"] as? String,
                every: .seconds(nextLook(state: idleState(threshold: seconds), withoutInput: secondsWithoutInput, threshold: seconds,
                                         asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0))) { idleState(threshold: seconds) }
        case "i18n.detect": return detectLanguage(arguments["text"] as? String ?? "")
        default: throw ExtensionHost.Failure("Vane does not answer \(operation).")
        }
        return NSNull()
    }

    // Run inside `ExtensionChromiumGaps.script`, with its `api`, `ask`, `answer`, `define`, `owners` and `declared`.
    nonisolated static let script = #"""
        {
          \#(ExtensionChromeSettings.watched)
          const optional = (args, fallback) => typeof args[0] === 'function' ? [fallback, args[0]] : args;
          const system = () => { define(api, 'system', {}); return api.system; };
          if (declared.has('system.cpu')) define(system(), 'cpu', {getInfo: callback => answer(ask('system.cpu'), callback)});
          if (declared.has('system.memory')) define(system(), 'memory', {getInfo: callback => answer(ask('system.memory'), callback)});
          if (declared.has('system.storage')) define(system(), 'storage', {
            getInfo: callback => answer(ask('system.storage'), callback),
            // Ejecting a disk is the user's to do, in Finder.
            ejectDevice: (id, callback) => answer(Promise.reject(new Error('Vane does not let extensions eject devices.')), callback)
          });
          if (declared.has('system.display')) {
            const display = {
              getInfo: (...args) => { const [, callback] = optional(args, {}); return answer(ask('system.display'), callback); },
              getDisplayLayout: callback => answer(ask('system.displayLayout'), callback),
              onDisplayChanged: watched('system.displayWatch', () => ({}), listener => listener())
            };
            for (const key of ['setDisplayProperties', 'setDisplayLayout', 'enableUnifiedDesktop', 'setMirrorMode',
                               'overscanCalibrationStart', 'overscanCalibrationAdjust', 'overscanCalibrationReset', 'overscanCalibrationComplete',
                               'showNativeTouchCalibration', 'startCustomTouchCalibration', 'completeCustomTouchCalibration', 'clearTouchCalibration'])
              display[key] = (...args) => answer(Promise.reject(new Error('Function available only for ChromeOS.')),
                                                 typeof args.at(-1) === 'function' ? args.at(-1) : null);
            define(system(), 'display', display);
          }
          if (declared.has('power')) define(api, 'power', {
            requestKeepAwake(level) {
              if (level !== 'system' && level !== 'display') throw new TypeError("Invalid level: expected 'system' or 'display'.");
              ask('power.request', {level}).catch(error => console.error(error));
            },
            releaseKeepAwake() { ask('power.release').catch(error => console.error(error)); }
          });
          if (declared.has('idle')) {
            let interval = 60;
            define(api, 'idle', {
              queryState: (seconds, callback) => answer(ask('idle.query', {seconds}), callback),
              setDetectionInterval(seconds) { interval = Math.max(15, Math.floor(Number(seconds)) || 0); },
              onStateChanged: watched('idle.watch', () => ({seconds: interval}), (listener, state) => listener(state))
            });
          }
          if (api.i18n) {
            owners.push(api.i18n);
            define(api.i18n, 'detectLanguage', (text, callback) => answer(ask('i18n.detect', {text: String(text)}), callback));
          }
        }
        """#
}
