import SwiftUI

/// The firmware sheet for one device, opened from the Connections list.
struct FirmwareUpdateView: View {
    @ObservedObject var model: FirmwareUpdateModel
    let device: Device

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(device.name) Firmware").font(.headline)
            content
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(minWidth: DeviceIdiom.isPhone ? nil : 380, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        switch model.status(for: device) {
        case .checking, nil:
            progress("Checking for updates…")
        case .available(let versions):
            Text("Version \(versions.latest) is available. This device has \(versions.current).")
            Text("The device downloads and installs the update itself, then restarts. Keep it powered until it is back; any open viewer will need to reconnect.")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .upToDate(let versions):
            Text("Up to date (\(versions.current)).")
        case .installing(let versions):
            progress("Downloading and installing \(versions.latest)…")
            Text("This can take several minutes. Don't power off the device.")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .restarting:
            progress("Waiting for the device to restart…")
        case .finished(let versions):
            Text("The device is back online, running \(versions.current).")
        case .failed(let message):
            Text(message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.status(for: device) {
        case .available:
            Button("Later", role: .cancel) { model.dismiss() }
                .keyboardShortcut(.cancelAction)
                .sheetButton()
            Button("Update Now") { model.install(device) }
                .keyboardShortcut(.defaultAction)
                .sheetButton(isDefault: true)
        case .checking, .installing, .restarting, nil:
            // The work carries on; the device's row keeps showing it.
            Button("Hide") { model.dismiss() }
                .keyboardShortcut(.cancelAction)
                .sheetButton()
        case .upToDate, .finished, .failed:
            Button("Done") { model.dismiss() }
                .keyboardShortcut(.defaultAction)
                .sheetButton(isDefault: true)
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }
}

/// A row's firmware indicator: a badge when an update is waiting, a spinner while one runs, a
/// warning when a check or update failed.
struct FirmwareStatusBadge: View {
    @ObservedObject var model: FirmwareUpdateModel
    let device: Device

    var body: some View {
        switch model.status(for: device) {
        case .available(let versions):
            Button { model.present(device) } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Firmware \(versions.latest) available for \(device.name)")
            .help("Firmware \(versions.latest) is available")
        case .installing, .restarting:
            Button { model.present(device) } label: {
                ProgressView().controlSize(.small)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Updating \(device.name)'s firmware")
            .help("Updating firmware")
        case .failed(let message):
            Button { model.present(device) } label: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Firmware check failed for \(device.name)")
            .help("Firmware check failed: \(message)")
        default:
            EmptyView()
        }
    }
}
