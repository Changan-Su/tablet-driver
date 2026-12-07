// MockTab — native macOS driver for supported drawing tablets
// SPDX-FileCopyrightText: 2026 MockTab contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Carbon.HIToolbox
import Combine
import os

/// Registers only the shortcuts the active tablet can currently use.
@MainActor
final class MappingShortcuts: ObservableObject {
    static let shared = MappingShortcuts()

    nonisolated private static let signature: OSType = 0x4D546162 // MTab
    private static let keyCodes = [
        kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
        kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
    ]
    private static let preference = SettingKey.globalMappingShortcutsEnabled
    private let log = Logger(subsystem: "com.cyzor.mocktab", category: "mapping-shortcuts")

    @Published private(set) var isEnabled =
        UserDefaults.standard.object(forKey: MappingShortcuts.preference.name) as? Bool
        ?? MappingShortcuts.preference.defaultBool

    private weak var settings: TabletSettings?
    private var profileCount = 0
    private var tabletObserver: AnyCancellable?
    private var profileObserver: AnyCancellable?
    private var displayObserver: AnyCancellable?
    private var handler: EventHandlerRef?
    private var registered: [Int: EventHotKeyRef] = [:]

    func start() {
        guard handler == nil else { return }
        // A release fires once even if the key is held long enough to auto-repeat.
        var kind = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == MappingShortcuts.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let digit = Int(key.id)
            // The application event target is dispatched by the main event loop.
            MainActor.assumeIsolated { MappingShortcuts.shared.perform(digit: digit) }
            return noErr
        }, 1, &kind, nil, &handler)
        guard result == noErr else {
            log.error("Could not install global shortcut handler: \(result)")
            return
        }

        tabletObserver = TabletManager.shared.$activeContext.sink { [weak self] context in
            self?.observeProfiles(on: context?.settings)
        }
        displayObserver = NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification
        ).sink { [weak self] _ in
            self?.refreshRegistrations()
        }
    }

    func stop() {
        tabletObserver = nil
        profileObserver = nil
        displayObserver = nil
        settings = nil
        profileCount = 0
        refreshRegistrations()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.preference.name)
        refreshRegistrations()
    }

    private func observeProfiles(on settings: TabletSettings?) {
        guard settings !== self.settings else { return }
        profileObserver = nil
        self.settings = settings
        profileCount = 0
        if let settings {
            profileObserver = settings.$profiles.map(\.count).removeDuplicates().sink { [weak self] count in
                self?.profileCount = count
                self?.refreshRegistrations()
            }
        } else {
            refreshRegistrations()
        }
    }

    private func refreshRegistrations() {
        var digits: Set<Int> = []
        if handler != nil, isEnabled, settings != nil {
            digits = Set(Self.keyCodes.indices.dropFirst().prefix(profileCount))
            if NSScreen.screens.count > 1 { digits.insert(0) }
        }
        for digit in registered.keys.filter({ !digits.contains($0) }) {
            if let hotKey = registered.removeValue(forKey: digit) { UnregisterEventHotKey(hotKey) }
        }
        for digit in digits.sorted() where registered[digit] == nil {
            let key = EventHotKeyID(signature: Self.signature, id: UInt32(digit))
            var hotKey: EventHotKeyRef?
            let result = RegisterEventHotKey(
                UInt32(Self.keyCodes[digit]), UInt32(controlKey | optionKey),
                key, GetApplicationEventTarget(), 0, &hotKey)
            if result == noErr, let hotKey {
                registered[digit] = hotKey
            } else {
                log.warning("Could not register Control-Option-\(digit): \(result)")
            }
        }
    }

    private func perform(digit: Int) {
        guard registered[digit] != nil, let settings else { return }
        if digit == 0 {
            settings.temporarilySelectNextDisplay()
        } else if settings.profiles.indices.contains(digit - 1) {
            settings.activate(settings.profiles[digit - 1])
        }
    }
}
