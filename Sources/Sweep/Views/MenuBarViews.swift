import AppKit
import SwiftUI

extension Prefs.Key {
    static let showMenuBar = "showMenuBar"
}

extension Prefs {
    /// Whether Sweep shows its item in the menu bar; on unless turned off in Settings.
    static var showMenuBar: Bool { UserDefaults.standard.object(forKey: Key.showMenuBar) as? Bool ?? true }
}

// MARK: - Menu bar item

/// The popover behind Sweep's menu bar item: disk space, live processor and memory figures and Smart Scan.
struct MenuBarView: View {
    @ObservedObject var state: AppState
    @ObservedObject var junk: CategoryModel
    @ObservedObject var stats: SystemStats
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Circle()
                    .fill(Accent.brand.gradient)
                    .frame(width: 22, height: 22)
                    .overlay(Image(systemName: "sparkles").font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
                    .shadow(color: Accent.brand.start.opacity(0.7), radius: 6)
                Text("Sweep").font(Theme.display(17))
                Spacer()
            }

            HStack(spacing: 14) {
                MenuBarDisk(storage: stats.storage)
                VStack(alignment: .leading, spacing: 10) {
                    figure("Processor", Fmt.percent(stats.cpu), tint: (Theme.usage(stats.cpu) ?? Section.processes.accent).start)
                    figure("Memory pressure", stats.memory.pressureName,
                           tint: stats.memory.pressureLevel >= 4 ? Theme.critical : stats.memory.pressureLevel == 2 ? Theme.caution : Theme.positive)
                }
                Spacer(minLength: 0)
            }
            .card(padding: 12, radius: 14)

            scanSummary
                .frame(maxWidth: .infinity, alignment: .leading)
                .card(padding: 12, radius: 14)

            HStack(spacing: 8) {
                Button(state.smartScanning ? "Scanning…" : "Run Smart Scan") {
                    state.section = .smartScan
                    Task { await state.smartScan() }
                }
                .buttonStyle(.primary)
                .disabled(state.smartScanning)
                Spacer()
                Button("Open Sweep", action: openMain).buttonStyle(.glass)
            }

            Hairline()
            HStack {
                Button("Settings…") {
                    dismiss()
                    NSApp.activate()
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
                Spacer()
                Button("Quit Sweep") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.white.opacity(0.6))
        }
        .padding(16)
        .frame(width: 310)
        .foregroundStyle(.white)
        .background(Backdrop(accent: Accent.brand))
        .environment(\.sectionStyle, Section.smartScan.style)
        .tint(Accent.brand.start)
        .preferredColorScheme(.dark)
        .liveStats(stats, as: .menuBar)
    }

    @ViewBuilder private var scanSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SMART SCAN").font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.white.opacity(0.42))
            if state.smartScanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(junk.progress.isEmpty ? "Scanning your Mac…" : junk.progress)
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1).truncationMode(.middle)
                }
            } else if junk.hasScanned {
                Text("\(Fmt.bytes(junk.selectedSize)) of junk ready to clean")
                    .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit())
                Text(state.smartScanFinished.map { "Scanned " + Self.relative.localizedString(for: $0, relativeTo: Date()) }
                     ?? "From the last junk scan")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            } else {
                Text("Not run yet").font(.system(size: 14, weight: .semibold, design: .rounded))
                Text("Finds junk, developer leftovers and large files.").font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func figure(_ label: String, _ value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(.white.opacity(0.42))
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(value).font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
            }
        }
    }

    private func openMain() {
        dismiss()
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate()
    }
}

private struct MenuBarDisk: View {
    @ObservedObject var storage: DiskStatus

    var body: some View {
        let disk = storage.disk
        VStack(spacing: 6) {
            Ring(fraction: disk.fraction, accent: Theme.usage(disk.fraction) ?? .brand, lineWidth: 7) {
                VStack(spacing: 0) {
                    Text(Fmt.percent(disk.fraction)).font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                    Text("used").font(.system(size: 9)).foregroundStyle(.white.opacity(0.5))
                }
            }
            .frame(width: 74, height: 74)
            Text("\(Fmt.bytes(disk.free)) free").font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
        }
    }
}
