import AppKit
import Observation
import SwiftUI

@MainActor
final class DictationHUD {
    private static let size = NSSize(width: 168, height: 44)
    private let model = DictationHUDModel()
    private var panel: DictationHUDPanel?

    func show(_ status: DictationStatus) {
        model.status = status
        guard status.phase != .idle else {
            panel?.orderOut(nil)
            return
        }

        let panel = panel ?? makePanel()
        guard !panel.isVisible else { return }
        if let frame = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 24))
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> DictationHUDPanel {
        let frame = NSRect(origin: .zero, size: Self.size)
        let panel = DictationHUDPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: DictationHUDContent(model: model))
        host.frame = frame
        host.sizingOptions = []
        panel.contentView = host
        panel.title = "Dictation"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        self.panel = panel
        return panel
    }
}

private final class DictationHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
private final class DictationHUDModel {
    var status = DictationStatus()
}

private struct DictationHUDContent: View {
    private static let barShape: [CGFloat] = [0.14, 0.25, 0.36, 0.55, 0.80, 0.94, 1, 0.88, 0.72, 0.53, 0.39, 0.24, 0.14]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: DictationHUDModel

    var body: some View {
        let status = model.status

        Group {
            if status.phase == .preparing {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
                    let cycles = timeline.date.timeIntervalSinceReferenceDate / 1.1
                    let position = reduceMotion ? 0.5 : cycles.truncatingRemainder(dividingBy: 1)
                    meter(amplitude: 0) { index in
                        let offset = Double(index) / Double(Self.barShape.count)
                        let pulse = (1 + cos(2 * .pi * (position - offset))) / 2
                        return 0.18 + 0.74 * pow(pulse, 4)
                    }
                }
            } else if status.phase == .recording {
                let level = status.level.isFinite ? status.level : 0
                let amplitude = CGFloat(min(max(level, 0), 1))
                meter(amplitude: amplitude) { _ in 0.60 + 0.38 * amplitude }
            } else {
                meter(amplitude: 0) { _ in 0.36 }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 11)
                .fill(Color(red: 0.125, green: 0.131, blue: 0.146))
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(status.message))
        .accessibilityIdentifier("dictation-audio-level")
    }

    private func meter(amplitude: CGFloat, opacity: @escaping (Int) -> Double) -> some View {
        HStack(spacing: 4) {
            ForEach(Self.barShape.indices, id: \.self) { index in
                Capsule()
                    .fill(.white.opacity(opacity(index)))
                    .frame(width: 3, height: 3 + 22 * amplitude * Self.barShape[index])
            }
        }
    }
}
