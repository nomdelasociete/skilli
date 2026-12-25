import Foundation

/// Tracks the Hyper trigger key (Caps Lock remapped to an F-key).
///
/// Held, it acts as ⌘⌃⌥⇧. Tapped alone and released quickly, the caller emits
/// the tap action (Escape).
public struct HyperKeyMachine: Sendable {
    public var tapThreshold: Duration
    public private(set) var isHeld = false
    private var usedWhileHeld = false
    private var pressedAt: ContinuousClock.Instant?

    public init(tapThreshold: Duration = .milliseconds(400)) {
        self.tapThreshold = tapThreshold
    }

    /// Key-repeat downs are ignored so holding the key does not restart the
    /// tap window.
    public mutating func triggerDown(at now: ContinuousClock.Instant) {
        guard !isHeld else { return }
        isHeld = true
        usedWhileHeld = false
        pressedAt = now
    }

    /// Returns `true` when this release completes a tap: no other key was
    /// pressed while held and the hold was shorter than `tapThreshold`.
    public mutating func triggerUp(at now: ContinuousClock.Instant) -> Bool {
        defer {
            isHeld = false
            usedWhileHeld = false
            pressedAt = nil
        }
        guard isHeld, !usedWhileHeld, let pressedAt else { return false }
        return now - pressedAt <= tapThreshold
    }

    public mutating func noteKeyWhileHeld() {
        if isHeld { usedWhileHeld = true }
    }

    /// The trigger's release was missed (Secure Input hid it): no longer
    /// held, and no tap.
    public mutating func release() {
        isHeld = false
        usedWhileHeld = false
        pressedAt = nil
    }
}

/// One `UserKeyMapping` entry, as `hidutil` reports and accepts it.
public struct HIDKeyMapping: Hashable, Sendable {
    public var source: UInt64
    public var destination: UInt64

    public init(source: UInt64, destination: UInt64) {
        self.source = source
        self.destination = destination
    }

    /// HID usages are `0x700000000 | keyboardUsageID`.
    public static let capsLock: UInt64 = 0x7_0000_0039
    public static let f13: UInt64 = 0x7_0000_0068
    public static let f18: UInt64 = 0x7_0000_006D
    public static let f24: UInt64 = 0x7_0000_0073

    public static func isFunctionKeyF13toF24(_ usage: UInt64) -> Bool {
        (f13...f24).contains(usage)
    }
}

/// What skil.li should do about Caps Lock at launch.
public enum HyperKeyPlan: Equatable, Sendable {
    /// Another tool (e.g. Raycast's Hyper Key) already maps Caps Lock to an
    /// F-key: reuse that key as the trigger and leave the mapping alone.
    case adopt(trigger: UInt64)
    /// No key mappings exist anywhere: map Caps Lock → F18 ourselves and
    /// remove it again on quit.
    case install(HIDKeyMapping)
    /// Other mappings exist (e.g. Caps Lock → Control from System Settings).
    /// Do not clobber them; Hyper still works when another tool sends ⌘⌃⌥⇧.
    case leaveAlone
}

/// One HID service's `UserKeyMapping`, as `hidutil property --get` prints it.
/// `(null)` and `()` are both an empty list.
public struct HIDUserKeyMappingService: Equatable, Sendable {
    public var registryID: UInt64
    public var mappings: [HIDKeyMapping]

    public init(registryID: UInt64, mappings: [HIDKeyMapping]) {
        self.registryID = registryID
        self.mappings = mappings
    }
}

/// A keyboard event driver (`hidutil list`): the service that sends keys.
public struct HIDKeyboard: Equatable, Sendable {
    public var registryID: UInt64
    public var vendorID: Int
    public var productID: Int
    public var locationID: Int
    public var product: String

    public init(registryID: UInt64, vendorID: Int, productID: Int, locationID: Int, product: String) {
        self.registryID = registryID
        self.vendorID = vendorID
        self.productID = productID
        self.locationID = locationID
        self.product = product
    }
}

/// What to do once the sending keyboards are known apart from other services.
public struct HyperKeyRepair: Equatable, Sendable {
    public var plan: HyperKeyPlan
    /// Event drivers whose `UserKeyMapping` is empty. Written only when the
    /// plan is a mapping skil.li owns (its own F18).
    public var unmapped: [HIDKeyboard]
    /// No keyboard was listed and `plan` is `.install`: one global
    /// `hidutil --set`, as before. An `.adopt` never sets this.
    public var writeEverywhere: Bool

    public init(plan: HyperKeyPlan, unmapped: [HIDKeyboard], writeEverywhere: Bool) {
        self.plan = plan
        self.unmapped = unmapped
        self.writeEverywhere = writeEverywhere
    }
}

public enum HyperKeyPlanner {
    public static func plan(existing: [HIDKeyMapping]) -> HyperKeyPlan {
        if let caps = existing.first(where: {
            $0.source == HIDKeyMapping.capsLock && HIDKeyMapping.isFunctionKeyF13toF24($0.destination)
        }) {
            return .adopt(trigger: caps.destination)
        }
        if existing.isEmpty {
            return .install(HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: HIDKeyMapping.f18))
        }
        return .leaveAlone
    }

    /// Parses `hidutil property --get UserKeyMapping`, which prints one
    /// OpenStep-style array per HID service. Returns the distinct mappings.
    public static func parseHIDUtilOutput(_ output: String) -> [HIDKeyMapping] {
        var mappings: [HIDKeyMapping] = []
        var remainder = output[...]
        while let open = remainder.firstIndex(of: "{"),
              let close = remainder[open...].firstIndex(of: "}") {
            let block = remainder[open...close]
            if let source = value(named: "HIDKeyboardModifierMappingSrc", in: block),
               let destination = value(named: "HIDKeyboardModifierMappingDst", in: block) {
                let mapping = HIDKeyMapping(source: source, destination: destination)
                if !mappings.contains(mapping) { mappings.append(mapping) }
            }
            remainder = remainder[remainder.index(after: close)...]
        }
        return mappings
    }

    /// `hidutil property --get UserKeyMapping`, one entry per service.
    /// Registry ids are hex without `0x`. An empty array is kept: it is how
    /// a keyboard that sends real Caps Lock shows up next to older services
    /// that still list Caps Lock → F18.
    public static func parseHIDUtilServices(_ output: String) -> [HIDUserKeyMappingService] {
        var services: [HIDUserKeyMappingService] = []
        let lines = output.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let (registryID, rest) = serviceLine(line) else {
                index += 1
                continue
            }
            if rest == "(null)" || rest == "()" || rest.isEmpty {
                services.append(HIDUserKeyMappingService(registryID: registryID, mappings: []))
                index += 1
                continue
            }
            if rest == "(" {
                var block = ""
                index += 1
                while index < lines.count {
                    let inner = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    if inner == ")" { break }
                    block += inner + "\n"
                    index += 1
                }
                services.append(HIDUserKeyMappingService(
                    registryID: registryID, mappings: parseHIDUtilOutput(block)))
                index += 1
                continue
            }
            services.append(HIDUserKeyMappingService(
                registryID: registryID, mappings: parseHIDUtilOutput(rest)))
            index += 1
        }
        return services
    }

    /// `hidutil list --matching keyboard --ndjson`. Keeps services that send
    /// keys (usage page 1, usage 6). Transport devices are dropped.
    public static func parseKeyboardServices(_ ndjson: String) -> [HIDKeyboard] {
        var keyboards: [HIDKeyboard] = []
        for line in ndjson.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "service",
                  jsonInt(object["PrimaryUsagePage"]) == 1,
                  jsonInt(object["PrimaryUsage"]) == 6,
                  let registryID = jsonUInt64(object["IORegistryEntryID"])
            else { continue }
            keyboards.append(HIDKeyboard(
                registryID: registryID,
                vendorID: jsonInt(object["VendorID"]) ?? 0,
                productID: jsonInt(object["ProductID"]) ?? 0,
                locationID: jsonInt(object["LocationID"]) ?? 0,
                product: object["Product"] as? String ?? ""
            ))
        }
        return keyboards
    }

    /// Every listed keyboard has a service line in the property dump, empty
    /// array included. A keyboard with no line was not observed.
    public static func mappingsWereRead(
        for keyboards: [HIDKeyboard], in services: [HIDUserKeyMappingService]
    ) -> Bool {
        let known = Set(services.map(\.registryID))
        return keyboards.allSatisfy { known.contains($0.registryID) }
    }

    /// Decides from the keyboards that send keys. `plan(existing:)` mixes
    /// every service together, so a dead service still showing Caps Lock →
    /// F18 hides a live driver whose array is empty.
    public static func repair(keyboards: [HIDKeyboard], services: [HIDUserKeyMappingService]) -> HyperKeyRepair {
        if keyboards.isEmpty {
            let plan = plan(existing: services.flatMap(\.mappings))
            let writeEverywhere: Bool
            if case .install = plan { writeEverywhere = true } else { writeEverywhere = false }
            return HyperKeyRepair(plan: plan, unmapped: [], writeEverywhere: writeEverywhere)
        }

        let byID = Dictionary(services.map { ($0.registryID, $0.mappings) }, uniquingKeysWith: { first, _ in first })
        let drivers = keyboards.map { ($0, byID[$0.registryID] ?? []) }

        if let caps = drivers.lazy.flatMap(\.1).first(where: isCapsLockFunctionKey) {
            let unmapped = drivers.compactMap { keyboard, mappings in mappings.isEmpty ? keyboard : nil }
            return HyperKeyRepair(plan: .adopt(trigger: caps.destination), unmapped: unmapped, writeEverywhere: false)
        }
        if drivers.contains(where: { !$0.1.isEmpty }) {
            return HyperKeyRepair(plan: .leaveAlone, unmapped: [], writeEverywhere: false)
        }

        let anywhere = services.flatMap(\.mappings)
        if let caps = anywhere.first(where: isCapsLockFunctionKey) {
            return HyperKeyRepair(plan: .adopt(trigger: caps.destination), unmapped: keyboards, writeEverywhere: false)
        }
        return HyperKeyRepair(
            plan: .install(HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: HIDKeyMapping.f18)),
            unmapped: keyboards,
            writeEverywhere: false
        )
    }

    private static func isCapsLockFunctionKey(_ mapping: HIDKeyMapping) -> Bool {
        mapping.source == HIDKeyMapping.capsLock && HIDKeyMapping.isFunctionKeyF13toF24(mapping.destination)
    }

    /// `1000abcde   UserKeyMapping   (null)` → the registry id and the value.
    private static func serviceLine(_ line: String) -> (UInt64, String)? {
        let marker = "UserKeyMapping"
        guard let mark = line.range(of: marker) else { return nil }
        let head = line[..<mark.lowerBound].trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, head.allSatisfy(\.isHexDigit), let id = UInt64(head, radix: 16) else { return nil }
        let rest = line[mark.upperBound...].trimmingCharacters(in: .whitespaces)
        return (id, String(rest))
    }

    private static func jsonInt(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private static func jsonUInt64(_ value: Any?) -> UInt64? {
        (value as? NSNumber)?.uint64Value
    }

    private static func value(named name: String, in block: Substring) -> UInt64? {
        guard let nameRange = block.range(of: name) else { return nil }
        let afterName = block[nameRange.upperBound...]
        guard let equals = afterName.firstIndex(of: "=") else { return nil }
        let token = afterName[afterName.index(after: equals)...]
            .drop(while: \.isWhitespace)
            .prefix { $0.isHexDigit || $0 == "x" || $0 == "X" }
        if token.hasPrefix("0x") || token.hasPrefix("0X") {
            return UInt64(token.dropFirst(2), radix: 16)
        }
        return UInt64(token)
    }
}
