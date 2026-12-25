import XCTest
@testable import SkilliCore

final class HyperKeyMachineTests: XCTestCase {
    private let start = ContinuousClock.now

    func testQuickTapAloneIsATap() {
        var machine = HyperKeyMachine(tapThreshold: .milliseconds(400))
        machine.triggerDown(at: start)
        XCTAssertTrue(machine.isHeld)
        XCTAssertTrue(machine.triggerUp(at: start + .milliseconds(120)))
        XCTAssertFalse(machine.isHeld)
    }

    func testReleaseWithoutTheKeyIsNoTap() {
        var machine = HyperKeyMachine()
        machine.triggerDown(at: start)
        machine.release()
        XCTAssertFalse(machine.isHeld)
        XCTAssertFalse(machine.triggerUp(at: start + .milliseconds(50)), "a late key-up after a release is not a tap")
    }

    func testHoldWithAnotherKeyIsNotATap() {
        var machine = HyperKeyMachine()
        machine.triggerDown(at: start)
        machine.noteKeyWhileHeld()
        XCTAssertFalse(machine.triggerUp(at: start + .milliseconds(100)))
    }

    func testLongHoldIsNotATap() {
        var machine = HyperKeyMachine(tapThreshold: .milliseconds(400))
        machine.triggerDown(at: start)
        XCTAssertFalse(machine.triggerUp(at: start + .milliseconds(900)))
    }

    func testKeyRepeatDoesNotRestartTapWindow() {
        var machine = HyperKeyMachine(tapThreshold: .milliseconds(400))
        machine.triggerDown(at: start)
        machine.triggerDown(at: start + .milliseconds(500))
        XCTAssertFalse(machine.triggerUp(at: start + .milliseconds(550)))
    }

    func testReleaseWithoutPressIsNotATap() {
        var machine = HyperKeyMachine()
        XCTAssertFalse(machine.triggerUp(at: start))
    }

    func testKeysWhileNotHeldDoNotPoisonNextTap() {
        var machine = HyperKeyMachine()
        machine.noteKeyWhileHeld()
        machine.triggerDown(at: start)
        XCTAssertTrue(machine.triggerUp(at: start + .milliseconds(50)))
    }
}

final class HyperKeyPlannerTests: XCTestCase {
    /// Trimmed real output from a Mac running Raycast's Hyper Key
    /// (Caps Lock → F20 on the keyboard services).
    private let raycastOutput = """
    RegistryID  Key                   Value
    100000928   UserKeyMapping   (
    )
    100000b30   UserKeyMapping   (null)
    10028b846   UserKeyMapping   (
            {
            HIDKeyboardModifierMappingDst = 30064771183;
            HIDKeyboardModifierMappingSrc = 30064771129;
        }
    )
    10028a57b   UserKeyMapping   (
            {
            HIDKeyboardModifierMappingDst = 30064771183;
            HIDKeyboardModifierMappingSrc = 30064771129;
        }
    )
    """

    private let f20: UInt64 = 0x7_0000_006F

    func testParsesAndDeduplicatesPerServiceMappings() {
        XCTAssertEqual(
            HyperKeyPlanner.parseHIDUtilOutput(raycastOutput),
            [HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: f20)]
        )
    }

    func testParsesHexValuesInEitherOrder() {
        let output = "( { HIDKeyboardModifierMappingSrc = 0x700000039; HIDKeyboardModifierMappingDst = 0x7000000E0; } )"
        XCTAssertEqual(
            HyperKeyPlanner.parseHIDUtilOutput(output),
            [HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: 0x7_0000_00E0)]
        )
    }

    func testEmptyOutputParsesToNothing() {
        XCTAssertEqual(HyperKeyPlanner.parseHIDUtilOutput("100000b30   UserKeyMapping   (null)\n"), [])
    }

    func testAdoptsExistingCapsLockToFunctionKey() {
        let existing = HyperKeyPlanner.parseHIDUtilOutput(raycastOutput)
        XCTAssertEqual(HyperKeyPlanner.plan(existing: existing), .adopt(trigger: f20))
    }

    func testInstallsF18WhenNothingIsMapped() {
        XCTAssertEqual(
            HyperKeyPlanner.plan(existing: []),
            .install(HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: HIDKeyMapping.f18))
        )
    }

    func testLeavesUserModifierRemapsAlone() {
        let capsToControl = HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: 0x7_0000_00E0)
        XCTAssertEqual(HyperKeyPlanner.plan(existing: [capsToControl]), .leaveAlone)

        let unrelated = HIDKeyMapping(source: 0x7_0000_00E3, destination: 0x7_0000_00E2)
        XCTAssertEqual(HyperKeyPlanner.plan(existing: [unrelated]), .leaveAlone)
    }

    func testParsesEachServiceIncludingAnEmptyArray() {
        let services = HyperKeyPlanner.parseHIDUtilServices(raycastOutput)
        XCTAssertEqual(services.map(\.registryID), [
            UInt64("100000928", radix: 16),
            UInt64("100000b30", radix: 16),
            UInt64("10028b846", radix: 16),
            UInt64("10028a57b", radix: 16)
        ])
        XCTAssertEqual(services.map(\.mappings.isEmpty), [true, true, false, false])
        XCTAssertEqual(services[2].mappings, [HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: f20)])
    }

    func testParsesKeyboardEventDriversFromNdjson() {
        let ndjson = """
        {"type":"service","IOClass":"AppleHIDKeyboardEventDriverV2","IORegistryEntryID":3000000000,"VendorID":0,"ProductID":0,"LocationID":111,"PrimaryUsagePage":1,"PrimaryUsage":6,"Product":"Apple Internal Keyboard / Trackpad"}
        {"type":"device","IOClass":"AppleHIDTransportHIDDevice","IORegistryEntryID":3000000001,"VendorID":0,"ProductID":0,"LocationID":111,"PrimaryUsagePage":1,"PrimaryUsage":6,"Product":"Apple Internal Keyboard / Trackpad"}
        {"type":"service","IORegistryEntryID":7,"PrimaryUsagePage":1,"PrimaryUsage":2,"VendorID":1,"ProductID":2,"LocationID":3,"Product":"Consumer Control"}
        not json
        """
        XCTAssertEqual(
            HyperKeyPlanner.parseKeyboardServices(ndjson),
            [HIDKeyboard(registryID: 3_000_000_000, vendorID: 0, productID: 0, locationID: 111,
                         product: "Apple Internal Keyboard / Trackpad")]
        )
    }

    func testEmptyLiveDriverAdoptsStaleFunctionKeyAndMarksItselfUnmapped() {
        let keyboard = builtIn(0x1000_abcd)
        let repair = HyperKeyPlanner.repair(
            keyboards: [keyboard],
            services: [
                HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: []),
                HIDUserKeyMappingService(registryID: 0x1000_0001, mappings: [f18Mapping])
            ]
        )
        XCTAssertEqual(repair, HyperKeyRepair(
            plan: .adopt(trigger: HIDKeyMapping.f18), unmapped: [keyboard], writeEverywhere: false))
    }

    func testLiveFunctionKeyNeedsNoRewrite() {
        let keyboard = builtIn(0x1000_abce)
        let repair = HyperKeyPlanner.repair(
            keyboards: [keyboard],
            services: [HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: [f18Mapping])]
        )
        XCTAssertEqual(repair.plan, .adopt(trigger: HIDKeyMapping.f18))
        XCTAssertTrue(repair.unmapped.isEmpty)
        XCTAssertFalse(repair.writeEverywhere)
    }

    func testLiveCustomMappingWinsOverAStaleFunctionKey() {
        let keyboard = builtIn(0x1000_abcf)
        let control = HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: 0x7_0000_00E0)
        let repair = HyperKeyPlanner.repair(
            keyboards: [keyboard],
            services: [
                HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: [control]),
                HIDUserKeyMappingService(registryID: 0x1000_0001, mappings: [f18Mapping])
            ]
        )
        XCTAssertEqual(repair, HyperKeyRepair(plan: .leaveAlone, unmapped: [], writeEverywhere: false))
    }

    func testEmptyKeyboardWithNoMappingAnywhereInstallsThere() {
        let keyboard = builtIn(0x1000_abd0)
        let repair = HyperKeyPlanner.repair(keyboards: [keyboard], services: [
            HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: [])
        ])
        XCTAssertEqual(repair, HyperKeyRepair(
            plan: .install(f18Mapping), unmapped: [keyboard], writeEverywhere: false))
    }

    func testUnrelatedMappingOnAnotherServiceDoesNotBlockTheKeyboard() {
        let keyboard = builtIn(0x1000_abd1)
        let unrelated = HIDKeyMapping(source: 0x7_0000_00E3, destination: 0x7_0000_00E2)
        let repair = HyperKeyPlanner.repair(keyboards: [keyboard], services: [
            HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: []),
            HIDUserKeyMappingService(registryID: 0x1000_0002, mappings: [unrelated])
        ])
        XCTAssertEqual(repair.plan, .install(f18Mapping))
        XCTAssertEqual(repair.unmapped, [keyboard])
        XCTAssertFalse(repair.writeEverywhere)
    }

    func testOneMappedDriverLeavesOnlyTheEmptyDriverUnmapped() {
        let mapped = builtIn(0x1000_abd2)
        let empty = builtIn(0x1000_abd3)
        let f20Mapping = HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: f20)
        let repair = HyperKeyPlanner.repair(
            keyboards: [mapped, empty],
            services: [
                HIDUserKeyMappingService(registryID: mapped.registryID, mappings: [f20Mapping]),
                HIDUserKeyMappingService(registryID: empty.registryID, mappings: [])
            ]
        )
        XCTAssertEqual(repair, HyperKeyRepair(
            plan: .adopt(trigger: f20), unmapped: [empty], writeEverywhere: false))
    }

    func testNoListedKeyboardDoesNotWriteAnAdoptedMappingGlobally() {
        let repair = HyperKeyPlanner.repair(keyboards: [], services: [
            HIDUserKeyMappingService(registryID: 0x1000_0001, mappings: [f18Mapping])
        ])
        XCTAssertEqual(repair, HyperKeyRepair(
            plan: .adopt(trigger: HIDKeyMapping.f18), unmapped: [], writeEverywhere: false))
    }

    func testAKeyboardMissingFromThePropertyDumpWasNotRead() {
        let keyboard = builtIn(0x1000_abd4)
        XCTAssertFalse(HyperKeyPlanner.mappingsWereRead(for: [keyboard], in: [
            HIDUserKeyMappingService(registryID: 0x1000_0001, mappings: [f18Mapping])
        ]))
        XCTAssertTrue(HyperKeyPlanner.mappingsWereRead(for: [keyboard], in: [
            HIDUserKeyMappingService(registryID: keyboard.registryID, mappings: [])
        ]))
        XCTAssertTrue(HyperKeyPlanner.mappingsWereRead(for: [], in: []))
    }

    func testNoListedKeyboardAndNoMappingInstallsEverywhere() {
        let repair = HyperKeyPlanner.repair(keyboards: [], services: [])
        XCTAssertEqual(repair, HyperKeyRepair(
            plan: .install(f18Mapping), unmapped: [], writeEverywhere: true))
    }

    private var f18Mapping: HIDKeyMapping {
        HIDKeyMapping(source: HIDKeyMapping.capsLock, destination: HIDKeyMapping.f18)
    }

    private func builtIn(_ registryID: UInt64) -> HIDKeyboard {
        HIDKeyboard(registryID: registryID, vendorID: 0, productID: 0, locationID: 111,
                    product: "Apple Internal Keyboard / Trackpad")
    }
}
