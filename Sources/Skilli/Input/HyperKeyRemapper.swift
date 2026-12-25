import AppKit
import Carbon.HIToolbox
import Foundation
import IOKit
import SkilliCore

/// Owns the Caps Lock → F-key mapping that powers Hyper.
///
/// Coexists with other Hyper tools: if Caps Lock is already mapped to an
/// F-key (Raycast uses F20), skil.li adopts that key and never touches the
/// mapping. It only installs Caps Lock → F18 when nothing is mapped, and
/// removes it again on quit.
///
/// The mapping lives on the keyboard event driver, not on every HID service.
/// A driver that appears later (or whose `UserKeyMapping` is empty) sends
/// real Caps Lock while older services still show Caps Lock → F18.
/// `activate` and `watchKeyboards` rewrite only a mapping skil.li owns, onto
/// those empty drivers.
@MainActor
final class HyperKeyRemapper {
    private static let hidutil = URL(fileURLWithPath: "/usr/bin/hidutil")
    /// Survives crashes: lets the next launch recognise our own leftover
    /// mapping and clean it up on quit.
    private static let installedDefaultsKey = "HyperKeyRemapper.installedMapping"

    private(set) var plan: HyperKeyPlan?
    private var ownsMapping = false
    private var stopped = false
    private var refreshQueued = false
    private var notifyPort: IONotificationPortRef?
    private var keyboardIterators: [io_iterator_t] = []
    private var wakeObserver: NSObjectProtocol?

    /// The trigger changed after launch (a keyboard came up with no mapping
    /// and skil.li installed its own). The router is built from the first
    /// `activate` before this is set.
    var onTriggersChanged: ((Set<CGKeyCode>) -> Void)?

    /// Key codes that act as the Hyper trigger in the event tap.
    var triggerKeyCodes: Set<CGKeyCode> {
        switch plan {
        case .adopt(let usage): Self.keyCode(forUsage: usage).map { [$0] } ?? []
        case .install(let mapping): Self.keyCode(forUsage: mapping.destination).map { [$0] } ?? []
        case .leaveAlone, nil: []
        }
    }

    var statusDescription: String {
        switch plan {
        case .adopt(let usage) where ownsMapping:
            "Hyper Key: Caps Lock → \(Self.name(forUsage: usage)) (skil.li)"
        case .adopt(let usage):
            "Hyper Key: Caps Lock → \(Self.name(forUsage: usage)) (shared with another app)"
        case .install(let mapping):
            ownsMapping
                ? "Hyper Key: Caps Lock → \(Self.name(forUsage: mapping.destination)) (skil.li)"
                : "Hyper Key: remap failed — see logs"
        case .leaveAlone:
            "Hyper Key: Caps Lock left as configured (custom key mappings found)"
        case nil:
            "Hyper Key: not set up"
        }
    }

    /// What Caps Lock does, for Settings (the row is already titled "Caps Lock").
    var settingsSummary: String {
        switch plan {
        case .adopt(let usage) where ownsMapping:
            "Mapped to \(Self.name(forUsage: usage)) by skil.li"
        case .adopt(let usage):
            "Mapped to \(Self.name(forUsage: usage)) by another app"
        case .install(let mapping):
            ownsMapping ? "Mapped to \(Self.name(forUsage: mapping.destination)) by skil.li" : "Remapping failed"
        case .leaveAlone:
            "Left as is: custom key mappings found"
        case nil:
            "Not set up"
        }
    }

    @discardableResult
    func activate() -> HyperKeyPlan {
        refresh()
        return plan ?? .leaveAlone
    }

    /// Keyboard services that appear after launch, and wake: a new event
    /// driver does not inherit `UserKeyMapping`.
    ///
    /// ponytail: a mapping cleared on a driver that stays the same object,
    /// with no wake and no new service, is noticed at the next wake or
    /// launch. Apple's documented loss is the service going away (TN2450).
    func watchKeyboards() {
        guard !stopped, notifyPort == nil else { return }
        let port = IONotificationPortCreate(kIOMainPortDefault)
        guard let port else { return }
        let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        notifyPort = port
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in ["AppleHIDKeyboardEventDriverV2", "AppleUserHIDEventService"] {
            var iterator: io_iterator_t = 0
            let matching = IOServiceMatching(name) as CFDictionary
            let status = IOServiceAddMatchingNotification(
                port, kIOMatchedNotification, matching, skilliKeyboardServiceAppeared, context, &iterator)
            guard status == KERN_SUCCESS else { continue }
            keyboardIterators.append(iterator)
            // Arming requires the first iterator to be emptied. Existing
            // drivers are already handled by `activate`.
            skilliKeyboardServiceAppeared(context, iterator)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keyboardServiceAppeared() }
        }
    }

    fileprivate func keyboardServiceAppeared() {
        guard !stopped, !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshQueued = false
                self.refresh()
            }
        }
    }

    /// Caps Lock as the welcome shows it: mapped by skil.li, by another
    /// Hyper Key app, or left alone (custom mappings).
    var welcomeState: WelcomeModel.HyperKeyState {
        switch plan {
        case .adopt where !ownsMapping: .shared
        case .leaveAlone: .custom
        case .adopt, .install, nil: .own
        }
    }

    func deactivate() {
        stopped = true
        stopWatching()
        guard ownsMapping else { return }
        if set([]) {
            ownsMapping = false
            UserDefaults.standard.set(false, forKey: Self.installedDefaultsKey)
        }
    }

    private func refresh() {
        guard !stopped else { return }
        // A failed read is not an empty mapping. Treating it as one would
        // install Caps Lock → F18 over a mapping hidutil did not show.
        guard let property = run(["property", "--get", "UserKeyMapping"]) else { return }
        let listed = run(["list", "--matching", "keyboard", "--ndjson"]) ?? ""
        let keyboards = HyperKeyPlanner.parseKeyboardServices(listed)
        let services = HyperKeyPlanner.parseHIDUtilServices(property)
        // A keyboard that appeared between the two reads has no service line.
        // Missing is not empty: the next wake or service event reads again.
        guard HyperKeyPlanner.mappingsWereRead(for: keyboards, in: services) else { return }
        apply(HyperKeyPlanner.repair(keyboards: keyboards, services: services))
    }

    private func apply(_ repair: HyperKeyRepair) {
        guard !stopped else { return }
        let before = triggerKeyCodes
        switch repair.plan {
        case .install(let mapping):
            let wrote = repair.writeEverywhere ? set([mapping]) : write(mapping, onto: repair.unmapped)
            ownsMapping = wrote
            if wrote { noteWrote(mapping.destination) }
        case .adopt(let usage):
            let owned = (ownsMapping || UserDefaults.standard.bool(forKey: Self.installedDefaultsKey))
                && usage == HIDKeyMapping.f18
            ownsMapping = owned
            if owned {
                let mapping = HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: HIDKeyMapping.f18)
                if write(mapping, onto: repair.unmapped) { noteWrote(mapping.destination) }
            }
        case .leaveAlone:
            ownsMapping = false
        }
        UserDefaults.standard.set(ownsMapping, forKey: Self.installedDefaultsKey)
        plan = repair.plan
        let after = triggerKeyCodes
        if after != before { onTriggersChanged?(after) }
    }

    /// Per keyboard, and only where the array is empty, so another mapping
    /// on that driver is not replaced. `false` when nothing was written.
    private func write(_ mapping: HIDKeyMapping, onto keyboards: [HIDKeyboard]) -> Bool {
        var wrote = false
        for keyboard in keyboards where set([mapping], on: keyboard) {
            wrote = true
        }
        return wrote
    }

    private func noteWrote(_ usage: UInt64) {
        Log.input.notice("Hyper Key: wrote Caps Lock → \(Self.name(forUsage: usage), privacy: .public)")
    }

    private func stopWatching() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        for iterator in keyboardIterators { IOObjectRelease(iterator) }
        keyboardIterators.removeAll()
        if let notifyPort {
            let source = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            IONotificationPortDestroy(notifyPort)
            self.notifyPort = nil
        }
    }

    private func set(_ mappings: [HIDKeyMapping]) -> Bool {
        set(mappings, matching: nil)
    }

    private func set(_ mappings: [HIDKeyMapping], on keyboard: HIDKeyboard) -> Bool {
        let matching: [String: Any] = [
            "VendorID": keyboard.vendorID,
            "ProductID": keyboard.productID,
            "LocationID": keyboard.locationID,
            "PrimaryUsagePage": 1,
            "PrimaryUsage": 6,
            "Product": keyboard.product
        ]
        return set(mappings, matching: matching)
    }

    private func set(_ mappings: [HIDKeyMapping], matching: [String: Any]?) -> Bool {
        let payload: [String: Any] = [
            "UserKeyMapping": mappings.map {
                [
                    "HIDKeyboardModifierMappingSrc": NSNumber(value: $0.source),
                    "HIDKeyboardModifierMappingDst": NSNumber(value: $0.destination)
                ]
            }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8)
        else {
            Log.input.error("hidutil --set failed")
            return false
        }
        var arguments = ["property", "--set", json]
        if let matching,
           let matchData = try? JSONSerialization.data(withJSONObject: matching),
           let match = String(data: matchData, encoding: .utf8) {
            arguments = ["property", "--matching", match, "--set", json]
        }
        guard run(arguments) != nil else {
            Log.input.error("hidutil --set failed")
            return false
        }
        return true
    }

    /// Runs hidutil synchronously; returns stdout, or `nil` on failure.
    private func run(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = Self.hidutil
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Log.input.error("hidutil failed to start: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            Log.input.error("hidutil exited with \(process.terminationStatus)")
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static let functionKeys: [(usage: UInt64, keyCode: Int, name: String)] = [
        (0x7_0000_0068, kVK_F13, "F13"),
        (0x7_0000_0069, kVK_F14, "F14"),
        (0x7_0000_006A, kVK_F15, "F15"),
        (0x7_0000_006B, kVK_F16, "F16"),
        (0x7_0000_006C, kVK_F17, "F17"),
        (0x7_0000_006D, kVK_F18, "F18"),
        (0x7_0000_006E, kVK_F19, "F19"),
        (0x7_0000_006F, kVK_F20, "F20")
    ]

    static func keyCode(forUsage usage: UInt64) -> CGKeyCode? {
        functionKeys.first { $0.usage == usage }.map { CGKeyCode($0.keyCode) }
    }

    static func name(forUsage usage: UInt64) -> String {
        functionKeys.first { $0.usage == usage }?.name ?? String(format: "0x%llX", usage)
    }
}

/// IOKit calls this on the run loop the notification port is added to.
/// Drain the iterator or no further match is delivered. The refresh itself
/// waits until the callback has returned.
private func skilliKeyboardServiceAppeared(
    _ context: UnsafeMutableRawPointer?,
    _ iterator: io_iterator_t
) {
    while case let service = IOIteratorNext(iterator), service != 0 {
        IOObjectRelease(service)
    }
    guard let context else { return }
    let remapper = Unmanaged<HyperKeyRemapper>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            remapper.keyboardServiceAppeared()
        }
    }
}
