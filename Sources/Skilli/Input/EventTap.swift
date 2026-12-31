import CoreGraphics
import Foundation
import SkilliCore
import os

/// One session per installation. The thread retains its session (including
/// the callback refcon) until the source has been removed. No callback
/// waits for AppKit or runs on its executor.
@MainActor
final class EventTap {
    enum Verdict { case pass, swallow }
    typealias Handler = @Sendable (CGEventTapProxy, CGEventType, CGEvent) -> Verdict
    private let handler: Handler
    private var session: TapSession?
    private let timeoutCount = OSAllocatedUnfairLock(initialState: 0)
    var onAccessLost: (() -> Void)?

    init(handler: @escaping Handler) { self.handler = handler }
    var isRunning: Bool { session?.isRunning == true }
    var isInstalled: Bool { session != nil }
    var timeouts: Int { timeoutCount.withLock { $0 } }

    /// Whether macOS lets skil.li tap the keyboard now: a tap made and
    /// dropped at once, listening to nothing. WindowServer asks tccd each
    /// time, so the answer is current; `AXIsProcessTrusted` answers from an
    /// in-process cache that can keep the old value after a change (AltTab,
    /// measured on macOS 27). Without Accessibility it is nil (checked over
    /// SSH, 2026-11-04).
    nonisolated static func isPermitted() -> Bool {
        guard let probe = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: 0,
            callback: skilliProbeCallback,
            userInfo: nil
        ) else { return false }
        CGEvent.tapEnable(tap: probe, enable: false)
        CFMachPortInvalidate(probe)
        return true
    }

    func start() -> Bool {
        guard session == nil else { return true }
        let next = TapSession(handler: handler, timeouts: timeoutCount) { [weak self] lost in
            if self?.session === lost { self?.onAccessLost?() }
        }
        guard next.start() else { return false }
        session = next
        return true
    }

    func stop() {
        session?.stop()
        session = nil
    }

    isolated deinit { session?.stop() }
}

/// The port is assigned once, before Thread.start, and never replaced.
/// The worker publishes its run loop once, before signalling started. Stop
/// joins only this worker, whose only communication with main is async.
private final class TapSession: @unchecked Sendable {
    private let handler: EventTap.Handler
    private let timeouts: OSAllocatedUnfairLock<Int>
    private let accessLost: @MainActor @Sendable (TapSession) -> Void
    private var port: CFMachPort?
    private var loop: CFRunLoop?
    private let started = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    init(handler: @escaping EventTap.Handler, timeouts: OSAllocatedUnfairLock<Int>,
         accessLost: @escaping @MainActor @Sendable (TapSession) -> Void) {
        self.handler = handler
        self.timeouts = timeouts
        self.accessLost = accessLost
    }

    var isRunning: Bool { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start() -> Bool {
        let types: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: skilliEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.port = port
        let thread = Thread { [self] in run() }
        thread.name = "skil.li keyboard"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
        guard loop != nil else {
            CFMachPortInvalidate(port)
            return false
        }
        return true
    }

    private func run() {
        defer { finished.signal() }
        guard let port, let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            started.signal()
            return
        }
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .defaultMode)
        self.loop = loop
        started.signal()
        defer { CFRunLoopRemoveSource(loop, source, .defaultMode) }
        while CFMachPortIsValid(port) {
            autoreleasepool {
                _ = CFRunLoopRunInMode(.defaultMode, 3600, true)
            }
        }
    }

    func stop() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(loop)
        }
        finished.wait()
    }

    func process(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if type == .tapDisabledByTimeout { timeouts.withLock { $0 += 1 } }
            _ = handler(proxy, type, event)
            guard EventTap.isPermitted() else {
                Log.input.error("Event tap was disabled (\(type.rawValue)) and Accessibility is gone")
                onKeyboardRunLoop { [self] in accessLost(self) }
                return false
            }
            if let port, CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: true) }
            Log.input.error("Event tap was disabled (\(type.rawValue)); re-enabled")
            return false
        }
        guard event.getIntegerValueField(.eventSourceUserData) != SyntheticKeys.marker else { return false }
        return handler(proxy, type, event) == .swallow
    }
}

private func skilliEventTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let session = Unmanaged<TapSession>.fromOpaque(refcon).takeUnretainedValue()
    return session.process(proxy, type, event) ? nil : Unmanaged.passUnretained(event)
}

/// The permission probe's: it listens to nothing and is dropped at once.
private func skilliProbeCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    Unmanaged.passUnretained(event)
}

extension Modifiers {
    init(_ flags: CGEventFlags) {
        var modifiers: Modifiers = []
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        self = modifiers
    }
}

extension CGEventFlags {
    static let hyper: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
}

/// Common modes include AppKit's modal panel loop. Enqueue only, even when
/// an action is presenting a dialog from another keyboard effect.
nonisolated func onKeyboardRunLoop(_ body: @escaping @MainActor @Sendable () -> Void) {
    let loop = CFRunLoopGetMain()
    CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
        MainActor.assumeIsolated { body() }
    }
    CFRunLoopWakeUp(loop)
}
