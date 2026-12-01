import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusBarController: NSObject {
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let preferences: SnowPreferences
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitor: Any?

    init(
        preferences: SnowPreferences,
        onSummonSnowball: @escaping () -> Void,
        onPlaceSnowplow: @escaping () -> Void,
        onTriggerLightning: @escaping () -> Void,
        onMeltSnow: @escaping () -> Void,
        onClearSnow: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.popover = NSPopover()

        super.init()

        let contentView = ControlPopoverView(
            preferences: preferences,
            onSummonSnowball: onSummonSnowball,
            onPlaceSnowplow: { [weak self] in
                self?.closePopover()
                onPlaceSnowplow()
            },
            onTriggerLightning: onTriggerLightning,
            onMeltSnow: onMeltSnow,
            onClearSnow: onClearSnow,
            onQuit: onQuit
        )
        popover.contentViewController = NSHostingController(rootView: contentView)
        popover.behavior = .transient
        popover.animates = true

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            updateStatusIcon()
        }

        preferences.$isPaused
            .combineLatest(preferences.$isPlayMode, preferences.$weatherMode)
            .sink { [weak self] _, _, _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName: String
        if preferences.isPaused {
            symbolName = preferences.weatherMode == .rain ? "cloud.rain" : "snowflake.slash"
        } else if preferences.weatherMode == .rain {
            symbolName = "cloud.rain.fill"
        } else if preferences.isPlayMode {
            symbolName = "sparkles"
        } else {
            symbolName = "snowflake"
        }

        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SnowDesk")?
            .withSymbolConfiguration(config) {
            image.isTemplate = true
            button.image = image
        } else {
            button.title = preferences.weatherMode == .rain ? "🌧" : "❄"
        }
        button.toolTip = preferences.weatherMode == .rain
            ? "SnowDesk — 비 내리는 데스크톱"
            : (preferences.isPlayMode ? "SnowDesk (눈놀이 모드 활성)" : "SnowDesk — 데스크톱 눈놀이")
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            // Ensure app popover shows cleanly on top even when other apps are active
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            startOutsideClickMonitor()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        stopOutsideClickMonitor()
    }

    private func startOutsideClickMonitor() {
        stopOutsideClickMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.closePopover()
            }
        }
    }

    private func stopOutsideClickMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}
