// FineTune/Views/Effects/PluginWindowController.swift
// BetterTune: windows that host Audio Unit plugin views (AUv2 and AUv3).
import AppKit
import AudioToolbox
import CoreAudioKit
import SwiftUI

@MainActor
final class PluginWindowController: NSObject, EffectsEditorPresenting, NSWindowDelegate {
    weak var controller: EffectsController?
    private var windows: [UUID: NSPanel] = [:]
    private var slotIDs: [ObjectIdentifier: UUID] = [:]

    func present(session: any EffectsEditingSession, slotID: UUID, title: String, frameName: String) {
        if let existing = windows[slotID] {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable],
                            backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentViewController = Self.makeViewController(for: session.audioUnit)
        if !panel.setFrameUsingName(frameName) { panel.center() }
        panel.setFrameAutosaveName(frameName)
        // A second window of the same plugin loads the first one's saved frame: step it aside.
        if let other = windows.values.first(where: { $0.frame.origin == panel.frame.origin }) {
            let topLeft = NSPoint(x: other.frame.minX, y: other.frame.maxY)
            panel.setFrameTopLeftPoint(panel.cascadeTopLeft(from: topLeft))
        }
        windows[slotID] = panel
        slotIDs[ObjectIdentifier(panel)] = slotID
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        // AUv3 views arrive asynchronously; replace the generic placeholder when they do.
        if let unit = session.audioUnit {
            let box = ViewControllerBox()
            let owner = self
            unit.requestViewController { vc in
                box.viewController = vc
                Task { @MainActor [weak panel] in
                    // Only the window this request was made for, not a later one for the same slot.
                    guard let panel, owner.windows[slotID] === panel, let vc = box.viewController else { return }
                    panel.contentViewController = vc
                }
            }
        }
    }

    /// The window frame of an open plugin window (tests).
    func frame(forSlot slotID: UUID) -> NSRect? { windows[slotID]?.frame }

    func dismiss(slotID: UUID) {
        guard let panel = windows.removeValue(forKey: slotID) else { return }
        slotIDs[ObjectIdentifier(panel)] = nil
        panel.delegate = nil
        panel.contentViewController = nil
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let slotID = slotIDs.removeValue(forKey: ObjectIdentifier(panel)) else { return }
        windows[slotID] = nil
        panel.contentViewController = nil
        controller?.closeEditor(slotID: slotID)
    }

    private final class ViewControllerBox: @unchecked Sendable {
        var viewController: NSViewController?
    }

    /// Generic parameter list shown while (or when) the plugin offers no view of its own.
    private static func makeViewController(for unit: AUAudioUnit?) -> NSViewController {
        let parameters = unit?.parameterTree?.allParameters ?? []
        let host = NSHostingController(rootView: GenericPluginParametersView(parameters: parameters))
        host.preferredContentSize = NSSize(width: 420, height: min(480, 60 + CGFloat(max(parameters.count, 1)) * 28))
        return host
    }
}

private struct GenericPluginParametersView: View {
    let parameters: [AUParameter]

    var body: some View {
        if parameters.isEmpty {
            Text("This plugin has no controls.")
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(parameters, id: \.address) { parameter in
                        GenericParameterRow(parameter: parameter)
                    }
                }
                .padding(12)
            }
        }
    }
}

private struct GenericParameterRow: View {
    let parameter: AUParameter
    @State private var value: Float

    init(parameter: AUParameter) {
        self.parameter = parameter
        _value = State(initialValue: parameter.value)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(parameter.displayName)
                .font(DesignTokens.Typography.pickerText)
                .frame(width: 130, alignment: .leading)
                .lineLimit(1)
            if parameter.maxValue > parameter.minValue {
                Slider(value: Binding(get: { value }, set: { value = $0; parameter.value = $0 }),
                       in: parameter.minValue...parameter.maxValue)
            }
            Text(String(format: "%.2f", value))
                .font(DesignTokens.Typography.percentage)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 52, alignment: .trailing)
        }
    }
}
