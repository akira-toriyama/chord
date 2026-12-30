import AppKit
import ChordAdapterMacOS
import ChordCore
import DaemonKit
import FileWatch
import Foundation

/// Orchestrates the daemon. Owns the EventSource, the latest
/// Matcher snapshot, and the IPC listeners.
@MainActor
public final class Controller {
    private let source: any EventSource
    /// Vendor-HID source (canon `&vkey` selectors and, chord 3.1.0+, the
    /// split battery level). Reads the Imprint dongle via IOHIDManager;
    /// started lazily in `loadConfig` only when the config declares a v-key
    /// trigger (`input = "<v-key-alias>"`) or a `[battery]` table, so other
    /// users are never prompted for Input Monitoring.
    private let vkeySource: VKeyHIDSource
    /// Relative-pointer-motion source for `action-drag-scroll`. Like
    /// [vkeySource] it is started lazily in `loadConfig`, only when the
    /// config declares a drag-scroll binding — a keyboard-only config
    /// never installs a motion tap. Internal (not private) so the
    /// Controller+DragScroll extension can arm / disarm it, same as
    /// `querySource` is for the QueryServer extension.
    let motionSource: any MotionSource
    private let statusFile: StatusFile
    private var matcher: Matcher
    private var config: ChordConfig
    private var observers: [NSObjectProtocol] = []
    private var configWatcher: FileWatcher?
    /// Accept source for the read-only `chord query --…` socket.
    /// Internal (not private) so the QueryServer extension can install
    /// + tear it down; nil when the query API is disabled (bind failure).
    var querySource: DispatchSourceRead?

    public init(
        source: any EventSource = MacOSEventSource(),
        motionSource: any MotionSource = MacOSMotionSource(),
        statusFile: StatusFile = StatusFile()
    ) {
        self.source = source
        self.vkeySource = VKeyHIDSource()
        self.motionSource = motionSource
        self.statusFile = statusFile
        self.config = .init()
        self.matcher = Matcher(bindings: [], excludeApps: [])
    }

    public func start() throws {
        publishStartMeta()
        // Armed BEFORE the first load: the watcher's baseline is the file as
        // it is now, so a save landing between the two is a reload, not lost.
        installConfigWatcher()
        loadConfig(reason: "startup")
        FrontmostTracker.shared.start()
        InputSourceTracker.shared.start()

        // Weak, Sendable capture for the synchronous tap handler.
        let weakSelf = WeakWrap(self)
        try source.start { event in
            guard let me = weakSelf.value else { return .passthrough }
            return me.handle(event)
        }

        installControlIPC()
        installQueryServer()
        statusFile.write("started bindings=\(matcher.bindings.count)")
    }

    public func stop() {
        source.stop()
        inputLock.withLock { stopDragScroll(trigger: nil, reason: "daemon stop") }
        vkeySource.stop()
        motionSource.stop()
        for o in observers {
            DistributedNotificationCenter.default().removeObserver(o)
        }
        observers.removeAll()
        configWatcher?.stop()
        configWatcher = nil
        teardownQueryServer()
        statusFile.write("stopped")
        // The process exits next.
        statusFile.flush()
        WatchLog.flush()
    }

    nonisolated private func handle(_ event: InputEvent) -> EventOutcome {
        // The tap callback runs on its own thread, a v-key report on the
        // main thread. Both act right here: waiting for the main thread
        // would hand the user's key to the app whenever it is busy.
        inputLock.lock()
        defer { inputLock.unlock() }
        if isPaused() {
            emitWatch(event: event, outcome: "passthrough (paused)")
            return .passthrough
        }

        // Branch on event kind before consulting the matcher. The
        // matcher only deals with `.down` events; `.up` flows
        // through the pending-up table for paired consume + onUp
        // dispatch; `.modifiersChanged` flows through the hold-while
        // cleanup path and never reaches the matcher.
        switch event.kind {
        case .modifiersChanged:
            log.debug("flagsChanged: mods=0x\(String(event.modifiers.rawValue, radix: 16))")
            for name in variableStore.clearStale(currentMods: event.modifiers) {
                log.debug("state: clear \(name) (hold-while released)")
            }
            fireModifierOnlyBindings(
                currentMods: event.modifiers,
                bundleID: event.frontmostBundleID)
            emitWatch(event: event, outcome: "passthrough (modifiers-only event)")
            return .passthrough
        case .up:
            log.debug(
                "up: trigger=\(event.trigger) mods=0x\(String(event.modifiers.rawValue, radix: 16))"
            )
            let outcome = handleKeyUp(trigger: event.trigger)
            emitWatch(
                event: event,
                outcome: outcome == .consume
                    ? "consume (paired up)"
                    : "passthrough (no pending up)")
            return outcome
        case .down:
            log.debug(
                "down: trigger=\(event.trigger) mods=0x\(String(event.modifiers.rawValue, radix: 16))"
            )
            break
        }

        let snapshot = matcherSnapshot()
        let state = variableStore.snapshot()
        let me = Matcher.Event(
            trigger: event.trigger,
            modifiers: event.modifiers,
            bundleID: event.frontmostBundleID,
            state: state,
            inputSourceID: event.inputSourceID)
        guard let binding = snapshot.find(me) else {
            emitWatch(event: event, outcome: "passthrough (no match)")
            return .passthrough
        }
        // chord 0.9.0+ autorepeat strategy. macOS emits `keyDown` with
        // the autorepeat flag set while a key is held; without a
        // strategy, every typematic tick re-fires the action (a long
        // press on `action-shell` would spam shell invocations).
        // `.fireEach` (default) reproduces the pre-0.9.0 behaviour.
        if event.isRepeat {
            switch binding.repeatStrategy {
            case .fireEach: break  // fall through to the dispatch below
            case .ignore:
                // Consume so the OS doesn't see a phantom repeat for
                // a key whose initial down we already swallowed.
                emitWatch(
                    event: event,
                    outcome: "consume (repeat ignored, match='\(binding.name)')")
                return .consume
            case .passthrough:
                emitWatch(
                    event: event,
                    outcome: "passthrough (repeat, match='\(binding.name)')")
                return .passthrough
            }
        }
        // chord 0.10.0+: a multi-key action-keys output carrying
        // `action-keys-delay-ms` is PACED off the tap thread — the
        // keystroke list is the primary (when it is `.keys`) plus every
        // `.keys` in extraDownActions. Pacing only kicks in at ≥2
        // keystrokes (one key has no inter-key gap). A non-key primary
        // (action-shell) still fires through `applyAction` first; only
        // the keystroke output is handed to the paced queue.
        let keyOutput = keystrokeList(of: binding)
        if let delayMs = binding.actionKeysDelayMs, keyOutput.count >= 2 {
            if case .keys = binding.action {
                // primary IS the first paced keystroke — nothing to fire here
            } else {
                applyAction(binding.action, for: binding)  // e.g. shell primary
            }
            ActionDispatcher.postKeysSequence(
                keyOutput, delayMs: delayMs,
                name: binding.name)
        } else {
            // Intercept state-mutating actions: state ownership lives here,
            // not in the dispatcher (which is in the Adapter layer and has
            // no legitimate reason to know about the controller's store).
            switch binding.action {
            case .setVariable(let name, let value):
                applyAction(binding.action, for: binding)
                log.debug(
                    "state: set \(name)=\(value) " + "via '\(binding.name)'" + lifecycleTag(binding)
                )
            case .toggleVariable(let name):
                // Flip 0↔1 atomically (single lock window) — any non-zero
                // value collapses to 0, matching the documented contract. The
                // live store is the source of truth, not the per-event snapshot.
                let (current, next) = applyAction(binding.action, for: binding) ?? (0, 0)
                log.debug("state: toggle \(name) \(current)→\(next) " + "via '\(binding.name)'")
            case .dragScroll(let spec):
                // The mode's owner is the Controller (it holds the
                // MotionSource), same as the state-mutating cases above.
                // Keyed by the EVENT's trigger so a `[[fallbacks]]`
                // `.anyKey` row still pairs with its concrete release.
                guard
                    startDragScroll(
                        spec: spec, binding: binding, trigger: event.trigger)
                else {
                    // The motion source never installed, so there is no mode
                    // to open. Relay rather than consume: a key swallowed for
                    // an action that cannot run just looks broken.
                    emitWatch(
                        event: event,
                        outcome:
                            "passthrough (match='\(binding.name)' "
                            + "drag-scroll unavailable)")
                    return .passthrough
                }
            case .keys, .shell, .noop:
                applyAction(binding.action, for: binding)
            }
            // Karabiner-style multi-action on down: run any extra actions
            // (only `.keys`, per the parser) in order, right after the
            // primary. Swap `.action` and re-dispatch — same trick the
            // on-up path uses; the dispatcher only reads `.action`.
            for extra in binding.extraDownActions {
                var b = binding
                b.action = extra
                ActionDispatcher.dispatch(b)
            }
        }
        // B-α reset-on-use: a binding gated on a SINGLE `.variable`
        // condition extends that variable's inactivity timer. (Only the
        // bare `.variable` shape is matched here — a `.conjunction`
        // gate does not extend any timer.) Runs AFTER the primary
        // action so a setVariable + reset on the same binding still
        // ends in a fresh timer. (Self-gate is rare but possible.)
        if case .variable(let gated, _) = binding.condition {
            variableStore.extendTimer(name: gated)
        }
        recordFire(
            name: binding.name, app: event.frontmostBundleID,
            action: describeAction(binding.action))
        statusFile.write("fired \(binding.name)")
        // chord 0.9.0+ passthrough: action fires above, but we let the
        // original event reach the OS. No paired-up to capture (the
        // OS sees both down + up natively), so skip the pendingUps
        // registration too. action-keys / on-up / noop are forbidden
        // on passthrough bindings at parse time, so reaching here is
        // shell / setVariable only.
        if binding.passthrough {
            emitWatch(
                event: event,
                outcome: "passthrough (match='\(binding.name)' passthrough=true)")
            return .passthrough
        }
        // Register pairing: B1 contract — the OS never saw this
        // down, so the corresponding up must also be consumed.
        // The binding (with its onUpAction) is what handleKeyUp
        // dispatches against.
        registerPendingUp(trigger: event.trigger, binding: binding)
        emitWatch(
            event: event,
            outcome: "consume (match='\(binding.name)' action=\(describeAction(binding.action)))")
        return .consume
    }

    /// Compact action description for `chord daemon --watch` lines.
    /// Sourced from [Action.kindString] (same discriminator the wire
    /// schema emits) so the watch log and `--json` never diverge.
    nonisolated private func describeAction(_ a: Action) -> String {
        a.kindString
    }

    /// One-line structured per-event log for `chord daemon --watch`. Emits
    /// to `/tmp/chord-watch.log` only when the file exists (= a watch
    /// client has been started). Format:
    /// ```
    /// event(<kind>, trigger=<…>, mods=0x<hex>, app=<bundle-id>) → <outcome>
    /// ```
    nonisolated private func emitWatch(event: InputEvent, outcome: String) {
        let kind: String
        switch event.kind {
        case .down:
            kind = event.isRepeat ? "down-repeat" : "down"
        case .up:
            kind = "up"
        case .modifiersChanged:
            kind = "modsChanged"
        }
        let mods = String(event.modifiers.rawValue, radix: 16)
        let app = event.frontmostBundleID ?? "?"
        let isrc = event.inputSourceID.map { ", input-source=\($0)" } ?? ""
        WatchLog.append(
            "event(\(kind), trigger=\(event.trigger), "
                + "mods=0x\(mods), app=\(app)\(isrc)) → \(outcome)")
    }

    /// Format the lifecycle suffix for the state-set log line.
    /// Branches on which lifecycle the binding picked; the parser
    /// has already enforced the hold-while / hold-while-timeout
    /// exclusivity so at most one branch is non-nil.
    nonisolated private func lifecycleTag(_ b: Binding) -> String {
        if let m = b.holdWhile {
            return " (hold-while=0x\(String(m.rawValue, radix: 16)))"
        }
        if let ms = b.holdWhileTimeoutMs {
            return " (timeout=\(ms)ms)"
        }
        return ""
    }

    /// Key/mouse `.up` arrived. If we consumed the paired down, we
    /// must also consume this up so the OS sees a coherent
    /// up/down pair (it saw neither half). Fires the binding's
    /// `onUpAction` if present.
    nonisolated private func handleKeyUp(trigger: Trigger) -> EventOutcome {
        // Unconditional, and ahead of the pending-up lookup: ANY release of
        // this trigger ends a mode this trigger opened. Neither the presence
        // of a pending-up entry nor its action can be trusted to decide it —
        // a reload between the down and the up clears the table, and an
        // autorepeat that re-matched to a different binding (frontmost app
        // changed, gate variable flipped) overwrites the entry with a
        // non-drag-scroll one. Both would otherwise leave the cursor pinned
        // until the watchdog, which is the one failure the user cannot click
        // their way out of. `stopDragScroll` is already scoped by trigger, so
        // a release that owns nothing is a no-op.
        stopDragScroll(trigger: trigger, reason: "release")
        guard let binding = takePendingUp(trigger: trigger) else {
            return .passthrough
        }
        if let onUp = binding.onUpAction {
            // `applyAction` owns the keys/shell/noop dispatch (swapping
            // `.action` to `onUp` the same way) and the setVariable
            // store write; toggle can't reach on-up (parser-rejected),
            // so the only thing left here is the on-up log line.
            applyAction(onUp, for: binding)
            if case .setVariable(let name, let value) = onUp {
                log.debug("state: set \(name)=\(value) " + "via '\(binding.name)' (on-up)")
            }
        }
        return .consume
    }

    /// Wipe all daemon state on config reload — the new config may have
    /// dropped a binding that owned a variable, leaving state nothing can
    /// ever clear. Clean slate on reload sidesteps the leak (and matches
    /// the user's mental model: "reload restarts the daemon's state").
    /// The caller holds [inputLock].
    nonisolated private func resetState() {
        // Close any open drag-scroll first. The reload may have dropped the
        // binding that owns it, and a pinned cursor no binding can release
        // is the same silent-leak shape as an unclearable variable —
        // except the user cannot work around this one.
        stopDragScroll(trigger: nil, reason: "reload")
        variableStore.reset()
        pendingUpsLock.lock()
        pendingUps = nil
        pendingUpsLock.unlock()
        // chord 0.9.0+: also reset the modifier-only baseline so a
        // reload doesn't spuriously fire entry actions for masks that
        // were already in effect before the reload.
        prevModsLock.lock()
        sharedPrevMods = []
        prevModsLock.unlock()
        // Drop any held-vkey edge latch so a reload starts clean (the
        // published Matcher already carries the new vkey bindings; this
        // only resets the press/release latch the HID callback reads).
        vkeyLock.lock()
        vkeyTracker.reset()
        vkeyLock.unlock()
    }

    /// chord 0.9.0+ modifier-only triggers. Walks all bindings with
    /// `trigger == .modifiersOnly` and fires entry / exit actions based
    /// on the transition `prevMods → currentMods`:
    ///   * `!prev satisfied && curr satisfied` → primary `action`
    ///   * `prev satisfied && !curr satisfied` → `onUpAction` if any
    /// Apps + condition filters still apply. Extras / passthrough do
    /// not (modifier-only events never reach the consume/passthrough
    /// decision — the tap callback always returns `.passthrough` on
    /// `.modifiersChanged`).
    nonisolated private func fireModifierOnlyBindings(
        currentMods: Modifiers, bundleID: String?
    ) {
        let prev: Modifiers
        prevModsLock.lock()
        prev = sharedPrevMods
        sharedPrevMods = currentMods
        prevModsLock.unlock()
        guard prev != currentMods else { return }

        let state = variableStore.snapshot()
        let edges = matcherSnapshot().modifierTransitions(
            prev: prev, curr: currentMods, state: state, bundleID: bundleID)
        for (b, edge) in edges {
            switch edge {
            case .entered:
                applyAction(b.action, for: b)
                log.debug("modifiers-only entry: '\(b.name)'")
            case .exited:
                // modifierTransitions only emits `.exited` when onUp exists.
                guard let onUp = b.onUpAction else { continue }
                applyAction(onUp, for: b)
                log.debug("modifiers-only exit: '\(b.name)' (onUp)")
            }
        }
    }

    /// The keystrokes a binding emits on down, in order: the primary
    /// action when it is `.keys`, followed by every `.keys` in
    /// `extraDownActions` (a non-key primary like `action-shell`
    /// contributes nothing). Used to decide whether `action-keys-delay-ms`
    /// pacing applies (it needs ≥2 keystrokes) and to build the list
    /// handed to `ActionDispatcher.postKeysSequence`.
    nonisolated private func keystrokeList(
        of binding: Binding
    ) -> [(Modifiers, UInt16)] {
        var keys: [(Modifiers, UInt16)] = []
        if case .keys(let m, let c) = binding.action { keys.append((m, c)) }
        for extra in binding.extraDownActions {
            if case .keys(let m, let c) = extra { keys.append((m, c)) }
        }
        return keys
    }

    /// Apply one action with Controller-owned state interception — the
    /// single place the down path, the on-up path, and the
    /// modifier-only path all funnel through. State mutations
    /// (`setVariable` / `toggleVariable`) hit the variable store, because
    /// state ownership lives in the App layer, NOT the dispatcher (which
    /// is in the Adapter layer and has no legitimate reason to know about
    /// the store); `keys` / `shell` / `noop` go to the dispatcher.
    ///
    /// Pure side effect, no logging: each call site keeps its own trace
    /// line (the three paths log differently). Returns the
    /// `(current, next)` transition when `action` is a toggle so a caller
    /// can log it without re-reading the store, else nil. `action` is
    /// passed separately from `binding` so the on-up path can apply
    /// `binding.onUpAction` against the same binding.
    @discardableResult
    nonisolated private func applyAction(
        _ action: Action, for binding: Binding
    ) -> (Int, Int)? {
        switch action {
        case .setVariable(let name, let value):
            variableStore.set(
                name: name, value: value,
                holdWhile: binding.holdWhile,
                timeoutMs: binding.holdWhileTimeoutMs)
        case .toggleVariable(let name):
            return variableStore.toggle(name: name)
        case .dragScroll:
            // Unreachable in practice: the parser rejects drag-scroll on
            // the two paths that funnel through here without a paired
            // release (`-on-up`, and a `.modifiersOnly` trigger). Logged
            // rather than started, because a mode opened here would have
            // no edge that could ever close it.
            log.debug("drag-scroll: ignored on a path with no paired release")
        case .keys, .shell, .noop:
            var b = binding
            b.action = action
            ActionDispatcher.dispatch(b)
        }
        return nil
    }

    /// A vendor-HID selector arrived from [VKeyHIDSource] (on the main run
    /// loop). It is normalised into an `InputEvent` carrying a `.vkey(id)`
    /// trigger and fed through the SAME `handle(_:)` path the CGEventTap
    /// uses, so a vkey binding (`input = "<v-key-alias>"`) gets the full
    /// Matcher (apps / when-var / on-up), pendingUps pairing, recordFire
    /// and pause handling for free — no separate dispatch path.
    ///
    /// Firmware contract: `selector` is the pressed id `1...255`, or `0`
    /// on release. One report per edge, so a press is a `.down` of
    /// `.vkey(id)` and a release is the `.up` of the previously-held id
    /// (the release report carries no id, hence the `VKeyEdgeTracker` latch).
    /// A same-id repeat is ignored; an `A → B` roll (a fresh id before the
    /// `0`) releases A then presses B.
    nonisolated private func handleVKey(selector: UInt8) {
        let bundle = FrontmostTracker.shared.bundleID
        let isrc = InputSourceTracker.shared.id

        // Pure edge/latch math (advances the latch even if we're paused, so a
        // paused release still clears the held id — no wedge). An A→B roll
        // yields [.up(A), .down(B)] in that order; a 0 yields [.up(held)].
        vkeyLock.lock()
        let edges = vkeyTracker.events(for: selector)
        vkeyLock.unlock()

        // Feed each edge through the SAME handle() path as the CGEventTap:
        // a .up pairs against the pendingUp registered on its .down, and
        // app/when-var/on-up/pause all apply for free.
        for edge in edges {
            _ = handle(
                InputEvent(
                    trigger: .vkey(edge.id), modifiers: [],
                    frontmostBundleID: bundle, kind: edge.kind,
                    inputSourceID: isrc))
        }
    }

    /// A split peripheral battery level arrived from [VKeyHIDSource] (on
    /// the main run loop). The threshold / re-arm decision is the pure
    /// `BatteryThresholdTracker`; a crossing runs `[battery] action-shell`
    /// with the source and level in its environment, under the name
    /// `battery` (`CHORD_BINDING_NAME`). Not gated by `daemon --pause`: pause
    /// suspends input handling, and a half running flat is worth hearing
    /// about while chord is paused.
    nonisolated private func handleBattery(source: UInt8, level: UInt8) {
        batteryLock.lock()
        guard var watch = batteryWatch else {
            batteryLock.unlock()
            return
        }
        let crossed = watch.tracker.observe(source: source, level: level)
        batteryWatch = watch
        batteryLock.unlock()
        guard crossed else { return }
        log.line(
            "battery: source=\(source) at \(level)% ≤ \(watch.tracker.threshold)% — "
                + "running action-shell")
        ActionDispatcher.dispatchShell(
            watch.actionShell, name: "battery",
            environment: [
                "CHORD_BATTERY_SOURCE": String(source),
                "CHORD_BATTERY_PERCENT": String(level)
            ])
    }

    /// Publish the `[battery]` watch from the loaded config. The file
    /// watcher reloads on every save of config.toml, so the per-source
    /// latches are carried over whenever the threshold is unchanged — an
    /// unrelated binding edit must not re-announce a half that is still
    /// low. A moved threshold starts clean; a removed table drops the watch.
    private func publishBatteryWatch(_ battery: ChordConfig.Battery?) {
        batteryLock.lock()
        let carried = batteryWatch?.tracker
        batteryWatch = battery.map {
            BatteryWatch(
                tracker: carried?.retuned(to: $0.threshold)
                    ?? BatteryThresholdTracker(threshold: $0.threshold),
                actionShell: $0.actionShell)
        }
        batteryLock.unlock()
        if let battery {
            log.line(
                "battery: watching — threshold=\(battery.threshold)%, re-arms at "
                    + "\(battery.threshold + BatteryThresholdTracker.rearmMargin)%")
        }
    }

    /// Record a binding so its `.up` half can implicitly consume the
    /// release event and dispatch any `onUpAction`. Keyed by Trigger
    /// alone — modifiers may transition between the down and up
    /// (the user lifts cmd before lifting the primary key).
    nonisolated private func registerPendingUp(
        trigger: Trigger,
        binding: Binding
    ) {
        // Skip pairing for triggers that have no up half (scroll).
        if case .scroll = trigger { return }
        pendingUpsLock.lock()
        defer { pendingUpsLock.unlock() }
        if pendingUps == nil { pendingUps = [:] }
        pendingUps?[trigger] = binding
    }

    nonisolated private func takePendingUp(trigger: Trigger) -> Binding? {
        pendingUpsLock.lock()
        defer { pendingUpsLock.unlock() }
        return pendingUps?.removeValue(forKey: trigger)
    }

    nonisolated func isPaused() -> Bool {
        pauseLock.lock(); defer { pauseLock.unlock() }
        return pausedFlag
    }

    private func setPaused(_ value: Bool) {
        inputLock.withLock {
            pauseLock.lock()
            pausedFlag = value
            pauseLock.unlock()
            // `daemon --pause` means "chord stops eating input". A pinned
            // cursor is the loudest form of eating input, so it has to go too
            // — the paused hot path returns before the matcher and would
            // never reach the release that closes the mode.
            if value { stopDragScroll(trigger: nil, reason: "paused") }
        }
        let status = value ? "paused" : "resumed"
        log.line("control: \(status)")
        statusFile.write("\(status) bindings=\(matcher.bindings.count)")
    }

    nonisolated func matcherSnapshot() -> Matcher {
        matcherLock.lock()
        defer { matcherLock.unlock() }
        return sharedMatcher ?? Matcher(bindings: [], excludeApps: [])
    }

    private func publishMatcher() {
        matcherLock.lock()
        sharedMatcher = matcher
        matcherLock.unlock()
    }

    public func reload() {
        loadConfig(reason: "reload")
        statusFile.write("reloaded bindings=\(matcher.bindings.count)")
    }

    private func loadConfig(reason: String) {
        do {
            let result = try Config.load()
            for w in result.warnings { log.line("config: \(w.message)") }
            self.config = result.config
            self.matcher = Matcher(
                bindings: result.config.bindings,
                fallbacks: result.config.fallbacks,
                excludeApps: result.config.options.excludeApps,
                fnAutoArrows: result.config.options.fnAutoArrows)
            // Reload wipes the variable store — the new config may
            // have removed the binding that owned a variable, and a
            // stale entry no one can clear would silently keep a
            // condition-gated binding alive.
            inputLock.withLock {
                publishMatcher()
                resetState()
            }
            publishConfigMeta(
                actionAliases: result.config.actionAliases.count,
                inputAliases: result.config.inputAliases.count)
            publishBatteryWatch(result.config.battery)
            let undef = result.warnings.lazy
                .filter { $0.kind == .undefinedActionAlias }
                .count
            let hint =
                result.hasDetails ? " (run config --validate --strict for details)" : ""
            log.line(
                "config \(reason): \(matcher.bindings.count) bindings, "
                    + "\(matcher.fallbacks.count) fallbacks, "
                    + "\(result.config.actionAliases.count) action-aliases, "
                    + "undefined-action-aliases=\(undef), "
                    + "dropped=\(result.droppedBindings)\(hint)")
            // Snapshot the loaded state for `chord daemon --reload --dry-run`
            // to diff against on the next edit. Failures here are
            // non-fatal — the daemon keeps running, dry-run just
            // shows everything as "added" until the next reload.
            saveLoadedSnapshot(result: result)
            // Bring the vendor-HID source up if (and only if) this config
            // declares a vkey-triggered binding or a [battery] table.
            // Idempotent — safe to call on startup and every reload; the
            // first config that needs it installs it, later reloads only
            // refresh its sinks.
            maybeStartVKeySource()
            // Same gate for the motion tap: installed only by a config
            // that declares `action-drag-scroll`, so a keyboard-only
            // config never adds a high-rate tap to the session.
            maybeStartMotionSource()
        } catch {
            log.line("config \(reason) error: \(error)")
        }
    }

    /// True when the loaded config has any `.vkey` / `.anyVKey` trigger
    /// (a `input = "<v-key-alias>"` binding or the `v-key` wildcard
    /// fallback). Gates the IOHIDManager install so non-vkey users are
    /// never opened against the device / prompted for Input Monitoring.
    private func configDeclaresVKeys() -> Bool {
        func isVKey(_ t: Trigger) -> Bool {
            switch t {
            case .vkey, .anyVKey: return true
            default: return false
            }
        }
        return matcher.bindings.contains { isVKey($0.trigger) }
            || matcher.fallbacks.contains { isVKey($0.trigger) }
    }

    /// Start the vendor-HID source on the first reload that declares a
    /// vkey trigger or a `[battery]` table. Failure is non-fatal: the core
    /// CGEventTap daemon keeps running, vkeys and the battery watch are
    /// simply disabled until Input Monitoring is granted.
    private func maybeStartVKeySource() {
        guard configDeclaresVKeys() || config.battery != nil else { return }
        let weakSelf = WeakWrap(self)
        do {
            try vkeySource.start(
                handler: { selector in
                    weakSelf.value?.handleVKey(selector: selector)
                },
                battery: { source, level in
                    weakSelf.value?.handleBattery(source: source, level: level)
                })
        } catch {
            log.line(
                "vkey: Input Monitoring unavailable — \(error). Vendor-HID "
                    + "keys and the [battery] watch disabled (grant chord under "
                    + "System Settings → Privacy & Security → Input Monitoring, "
                    + "then `chord daemon --reload`). Daemon continues.")
            // Surface the system prompt so the user can act on it.
            Permissions.promptForInputMonitoring()
        }
    }

    /// True when the loaded config has any `action-drag-scroll` binding.
    /// Gates the motion-tap install so a keyboard-only config never adds a
    /// high-rate tap to the session — the same shape as
    /// [configDeclaresVKeys].
    private func configDeclaresDragScroll() -> Bool {
        func isDrag(_ b: Binding) -> Bool {
            if case .dragScroll = b.action { return true }
            return false
        }
        return matcher.bindings.contains(where: isDrag)
            || matcher.fallbacks.contains(where: isDrag)
    }

    /// Start the motion source on the first reload that declares a
    /// drag-scroll binding. Idempotent — the source no-ops when already
    /// installed. Failure is non-fatal: the rest of the daemon keeps
    /// running and drag-scroll bindings are simply inert.
    private func maybeStartMotionSource() {
        guard configDeclaresDragScroll() else { return }
        let weakSelf = WeakWrap(self)
        do {
            try motionSource.start { delta in
                weakSelf.value?.handleMotion(delta)
            }
            setMotionAvailable(true)
        } catch {
            // Recorded, not just logged: `startDragScroll` reads this to
            // refuse opening a mode nothing is behind, so the trigger stays
            // a normal key instead of being swallowed by an inert action.
            setMotionAvailable(false)
            log.line(
                "motion: capture unavailable — \(error). action-drag-scroll "
                    + "bindings are inert. Daemon continues.")
        }
    }

    private func saveLoadedSnapshot(result: Config.ParseResult) {
        let doc = BindingsSchema.makeDocument(from: result)
        do {
            let data = try BindingsSchema.encodeJSON(doc)
            try data.write(
                to: URL(
                    fileURLWithPath:
                        BindingsSchema.snapshotPath))
        } catch {
            log.line("snapshot: write failed — \(error)")
        }
    }

    /// Every command a client posts over the link (sill DaemonKit) reaches
    /// this on the main actor. The switch is exhaustive, so a command the
    /// CLI can post and the daemon does not handle cannot compile; a wire
    /// string this build does not know (a newer client) is logged and
    /// ignored. The token joins `observers`, which `stop()` removes.
    private func installControlIPC() {
        observers.append(
            ChordApp.link.observe { [weak self] message in
                guard let command = ControlCommand(rawValue: message.command) else {
                    log.line("control: unknown command \"\(message.command)\" — ignored")
                    return
                }
                switch command {
                case .reload: self?.reload()
                case .quit:
                    self?.stop()
                    NSApp?.terminate(nil)
                    exit(0)
                case .pause: self?.setPaused(true)
                case .resume: self?.setPaused(false)
                }
            })
    }

    /// Config auto-reload: sill's `FileWatcher` follows the config PATH
    /// (not the inode) through in-place writes, atomic saves, delete and
    /// re-create, and waits for a config — or a `~/.config/chord/` — that
    /// does not exist yet, so a daemon started before the first
    /// `curl … config.toml` still picks it up. One `reload()` per save,
    /// after its 150 ms burst settles (trailing debounce, so an in-place
    /// save is never read half-written). Nothing is created on disk.
    private func installConfigWatcher() {
        let watcher = FileWatcher(
            path: ChordConfig.path,
            trace: { log.line("config-watch: \($0)") },
            onChange: { [weak self] in self?.reload() })
        watcher.start()
        configWatcher = watcher
    }
}

/// Sendable weak reference to a non-Sendable class. Lets the
/// CGEventTap callback (synchronous, on the tap thread) call back
/// into the Controller without `@MainActor`-isolating the closure.
final class WeakWrap: @unchecked Sendable {
    weak var value: Controller?
    init(_ v: Controller) { self.value = v }
}

/// One input event at a time, and none halfway through a reload, a pause or
/// the end of a drag-scroll. The tap callback, the v-key reports (main
/// thread), the control paths (main thread) and the drag-scroll watchdog (its
/// timer's queue) all take it around what they do to the state below.
///
/// The tap thread waits for it inside its callback, so nobody may hold it
/// across work that can block. The locks below stay for the readers that do
/// not take this one: the query socket and the motion callback.
let inputLock = NSLock()

// File-private cross-thread state: the tap callback thread reads
// the latest published Matcher snapshot; the @MainActor controller
// writes it after a config reload. Hoisted out of the @MainActor
// class so the static-property isolation rules don't apply.
nonisolated(unsafe) private var sharedMatcher: Matcher?
private let matcherLock = NSLock()

// Same shape for the paused flag — the tap callback reads it once
// per event, the @MainActor controller flips it on
// `chord daemon --pause` / `daemon --resume`.
nonisolated(unsafe) private var pausedFlag: Bool = false
private let pauseLock = NSLock()

// v2 state store. The variable dictionary, its lock, and the B-α
// inactivity timers now live in ChordCore's `VariableStore` (directly
// unit-tested). The daemon injects a DispatchSource-backed scheduler;
// the store is internally thread-safe (its own NSLock), so the tap
// thread and the vkey HID callback share it without further isolation.
let variableStore = VariableStore(scheduler: DispatchStateScheduler())

/// Production [StateScheduler]: a one-shot `DispatchSourceTimer` on a
/// dedicated serial queue (replaces the old `sharedTimers` /
/// `stateTimerQueue` globals).
struct DispatchStateScheduler: StateScheduler {
    private static let queue = DispatchQueue(
        label: "chord.state.timer",
        qos: .userInitiated)
    func schedule(
        afterMs: Int,
        _ fire: @escaping @Sendable () -> Void
    ) -> StateSchedulerToken {
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.schedule(deadline: .now() + .milliseconds(afterMs))
        timer.setEventHandler(handler: fire)
        timer.resume()
        return DispatchTimerToken(timer)
    }
}

/// Cancelable wrapping a `DispatchSourceTimer` (non-Sendable, hence
/// `@unchecked` — `cancel()` is safe to call from any thread).
final class DispatchTimerToken: StateSchedulerToken, @unchecked Sendable {
    private let timer: DispatchSourceTimer
    init(_ timer: DispatchSourceTimer) { self.timer = timer }
    func cancel() { timer.cancel() }
}

/// chord 0.9.0+ modifier-only trigger support: the last observed
/// OS modifier mask, used to detect mask-entry / mask-exit transitions
/// against each `Binding.trigger == .modifiersOnly` row. Updated on
/// every `.modifiersChanged` event before firing the corresponding
/// bindings. NSLock-guarded same as pendingUps.
nonisolated(unsafe) var sharedPrevMods: Modifiers = []
let prevModsLock = NSLock()

// Pending-up table: tap-side bookkeeping for the B1 contract
// (consume the up of every consumed down so the OS sees a coherent
// down/up pair, where it actually saw neither). Keyed by Trigger
// alone — the modifier mask may have changed by the time the
// release arrives (user lifts cmd before lifting the primary key).
nonisolated(unsafe) var pendingUps: [Trigger: Binding]?
let pendingUpsLock = NSLock()

// vkey (vendor-HID) press/release edge latch. The release report carries
// no id, so the tracker remembers which `.vkey(id)` to synthesise the `.up`
// for. Edge/latch math lives in the pure `VKeyEdgeTracker` (ChordCore,
// unit-tested); this global just holds the instance behind the same
// nonisolated(unsafe)+NSLock idiom as sharedMatcher / pendingUps above.
// Touched by the HID callback (main run loop) and reset on reload.
nonisolated(unsafe) private var vkeyTracker = VKeyEdgeTracker()
private let vkeyLock = NSLock()

// [battery] watch (chord 3.1.0+): the threshold tracker for the split
// peripheral battery report plus the command it runs. Rebuilt from the
// config on every load (nil without a `[battery]` table) and read by the
// HID callback on the main run loop — the same nonisolated(unsafe)+NSLock
// idiom as vkeyTracker.
nonisolated(unsafe) private var batteryWatch: BatteryWatch?
private let batteryLock = NSLock()

private struct BatteryWatch {
    var tracker: BatteryThresholdTracker
    let actionShell: String
}

#if DEBUG

    public extension Controller {
        /// Test-only entry point (ChordIntegrationTests). Wires the REAL
        /// `handle()` consume/pass spine onto the injected `EventSource`,
        /// driven by an explicit `Matcher`, WITHOUT the AppKit / AX / IPC /
        /// config-watcher that `start()` brings up. Tests then `feed()`
        /// synthetic events through the production code path and assert the
        /// returned `EventOutcome` (and the shared state), instead of the
        /// parallel `matcher.find()` reimplementation in `TestEventSourceTests`.
        ///
        /// `handle()` reads the **global** `sharedMatcher` (the tap thread's
        /// lock-free snapshot), so this publishes the matcher rather than only
        /// setting the instance field. The hot-path state (`sharedMatcher`,
        /// `pendingUps`, the modifier baseline, the vkey latch, the variable
        /// store) is module-global and shared across instances, so this resets
        /// it first — each test starts from a clean slate regardless of order.
        func startForTesting(matcher: Matcher) throws {
            Controller.resetDragScrollSeamsForTesting()
            self.matcher = matcher
            inputLock.withLock {
                publishMatcher()
                resetState()
            }
            // Same gate production uses: a matcher with an
            // `action-drag-scroll` binding gets the injected MotionSource
            // wired, one without never touches it.
            maybeStartMotionSource()
            let weakSelf = WeakWrap(self)
            try source.start { event in
                guard let me = weakSelf.value else { return .passthrough }
                return me.handle(event)
            }
        }

        /// Test-only read of the shared variable store, so a test can assert a
        /// `setVariable` / on-up / modifier-only side effect took place through
        /// the real spine without re-deriving it from a follow-up event.
        func variableSnapshotForTesting() -> StateSnapshot { variableStore.snapshot() }

        /// Test-only read of the pending-up table (the B1 pairing bookkeeping),
        /// so a test can assert a consumed down registered exactly one pending
        /// up and a passthrough binding registered none.
        func pendingUpCountForTesting() -> Int {
            pendingUpsLock.lock(); defer { pendingUpsLock.unlock() }
            return pendingUps?.count ?? 0
        }

        /// Test-only: drop the pending-up table WITHOUT touching the rest of
        /// the spine, so a test can reproduce a release that arrives with no
        /// pairing entry behind it (what a reload between the down and the
        /// up leaves) and assert the drag-scroll mode still closes.
        func clearPendingUpsForTesting() {
            pendingUpsLock.lock(); defer { pendingUpsLock.unlock() }
            pendingUps = nil
        }

        /// Test-only: drive the `daemon --pause` wedge exit. `setPaused` is
        /// private and reached over Distributed Notification Center, which a
        /// unit test has no business standing up.
        func setPausedForTesting(_ value: Bool) { setPaused(value) }
    }
#endif
