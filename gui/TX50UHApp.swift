import SwiftUI

@main
struct TX50UHApp: App {
    @StateObject private var adapter = AdapterModel()

    var body: some Scene {
        Window("TX50UH Wi‑Fi", id: "adapter") {
            AdapterView(adapter: adapter)
                .frame(minWidth: 760, idealWidth: 900, minHeight: 550, idealHeight: 640)
        }
        .defaultSize(width: 930, height: 650)
    }
}

private let accent = Color(red: 0.08, green: 0.52, blue: 0.44)
private let warning = Color(red: 0.77, green: 0.42, blue: 0.09)

struct AdapterView: View {
    @ObservedObject var adapter: AdapterModel
    @State private var search = ""
    @State private var selection: WiFiNetwork?
    @State private var showDetails = false

    private var visibleNetworks: [WiFiNetwork] {
        search.isEmpty ? adapter.networks : adapter.networks.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 265)
                Divider()
                networks
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Divider()
                HStack {
                    Text("Created by Dzung Tran Photography")
                    Spacer()
                    Text("Version \(version)")
                }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 9)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .background(.background)
        .tint(accent)
        .task {
            await adapter.endPreviousSession()
            while !Task.isCancelled {
                await adapter.refreshOnOpen()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .sheet(item: $selection) { network in
            CredentialsView(network: network, switching: adapter.phase == .online, submit: adapter.connect)
                .tint(accent)
        }
        .sheet(isPresented: $showDetails) { diagnostics }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "wifi")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 58)
                    .background(
                        LinearGradient(colors: [accent, Color(red: 0.06, green: 0.34, blue: 0.29)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 17))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Archer TX50UH")
                        .font(.system(size: 23, weight: .bold))
                    Text("USB Wi-Fi adapter")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(statusTitle).font(.callout.weight(.semibold))
                    Spacer(minLength: 0)
                    if isBusy { ProgressView().controlSize(.small) }
                }
                if adapter.phase == .online {
                    Text(adapter.connectedName ?? "")
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    LabeledContent("IP address", value: adapter.ip)
                    LabeledContent("Interface", value: adapter.interface)
                    if adapter.connectedPasswordSaved {
                        Label("Password saved", systemImage: "key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let statusHint {
                    Text(statusHint)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if adapter.phase == .idle, !adapter.externalConnection, let profile = adapter.lastNetwork {
                    LabeledContent("Last network") {
                        Text(profile.name)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if adapter.canSwitchUSB {
                    Button("Enable Wi-Fi Mode") { Task { await adapter.switchUSB() } }
                        .buttonStyle(.borderedProminent)
                } else if adapter.phase == .online {
                    Button("Disconnect", systemImage: "wifi.slash", action: adapter.disconnect)
                        .buttonStyle(.bordered)
                } else if canCancel {
                    Button("Cancel Connection", action: adapter.disconnect)
                        .buttonStyle(.bordered)
                } else if adapter.canSelect, let last = adapter.nearbyLastNetwork {
                    Button("Reconnect", systemImage: "arrow.clockwise") { selection = last }
                        .buttonStyle(.bordered)
                }
            }
            .font(.callout)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Prefer TX50UH", isOn: Binding(
                        get: { adapter.preferred }, set: { adapter.setPreferred($0) }))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(adapter.routePending || ![.idle, .online].contains(adapter.phase))
                    Text("Use TX50UH as the primary route for IPv4 traffic.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Connect automatically", isOn: Binding(
                    get: { adapter.autoConnect }, set: { adapter.setAutoConnect($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if let event = adapter.usbEvent {
                Label(event, systemImage: "wifi")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Button("Refresh Device", systemImage: "arrow.clockwise") {
                Task { await adapter.reloadDevice() }
            }
            .buttonStyle(.bordered)
            .disabled(adapter.reloading || adapter.phase == .switching)

            if !adapter.details.isEmpty {
                Button("Diagnostics", systemImage: "text.alignleft") { showDetails = true }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(23)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var networks: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Wi-Fi Networks")
                        .font(.system(size: 28, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    if adapter.phase == .online {
                        Text("Select a different network to switch.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Select a network to connect through TX50UH.")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Scan", systemImage: "arrow.clockwise") {
                    Task { await adapter.scan() }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!adapter.canScan)
            }

            if let notice = adapter.notice {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(warning)
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(warning.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !adapter.networks.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search by network name", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Clear search")
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }

            if visibleNetworks.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleNetworks) { network in
                            networkRow(network)
                            if network.id != visibleNetworks.last?.id {
                                Divider().padding(.leading, 52)
                            }
                        }
                    }
                    .background(.background, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
                }
                .defaultScrollAnchor(.top)
            }
        }
        .padding(27)
    }

    private func networkRow(_ network: WiFiNetwork) -> some View {
        let isCurrent = adapter.phase == .online && network.name == adapter.connectedName
        let usable = adapter.canSelect && !isCurrent && network.security != .unsupported
        return Button {
            selection = network
        } label: {
            HStack(spacing: 12) {
                Image(systemName: network.signal >= -78 ? "wifi" : "wifi.exclamationmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isCurrent ? accent : .secondary)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(network.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(network.band)
                        Text("•").accessibilityHidden(true)
                        Text(network.security.label)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(network.signal) dBm")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(accent)
                        .accessibilityLabel("Connected")
                } else {
                    Image(systemName: network.security == .unsupported ? "lock.slash" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!usable)
    }

    private var emptyState: some View {
        VStack(spacing: 9) {
            if adapter.phase == .scanning {
                ProgressView().padding(.bottom, 5)
                Text("Scanning for nearby networks").font(.headline)
            } else {
                Image(systemName: search.isEmpty ? "wifi" : "magnifyingglass")
                    .font(.system(size: 31))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(search.isEmpty ? (adapter.scanned ? "No Wi-Fi networks found" : "No scan results yet") :
                        "No matching networks")
                    .font(.headline)
                if adapter.canScan && search.isEmpty {
                    Text("Select Scan to look again.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("TX50UH Diagnostics").font(.title2.weight(.semibold))
            ScrollView {
                Text(adapter.details)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Close") { showDetails = false }
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(width: 625, height: 365)
    }

    private var canCancel: Bool {
        [.restoring, .authorizing, .associating, .addressing].contains(adapter.phase)
    }

    private var isBusy: Bool {
        adapter.usb == .checking || ![.idle, .online].contains(adapter.phase)
    }

    private var statusColor: Color {
        if adapter.phase == .online { return accent }
        if [.disk, .diskAccess, .restricted, .multiple].contains(adapter.usb) || adapter.externalConnection { return warning }
        if adapter.usb == .ready { return accent }
        return .secondary
    }

    private var statusTitle: String {
        switch adapter.phase {
        case .switching: return "Enabling Wi-Fi mode"
        case .scanning: return "Scanning for Wi-Fi"
        case .restoring: return "Preparing to reconnect"
        case .authorizing: return "Waiting for authorization"
        case .associating: return "Connecting to Wi-Fi"
        case .addressing: return "Obtaining an IP address"
        case .online: return "Connected"
        case .stopping: return "Disconnecting"
        case .idle:
            if adapter.externalConnection { return "In use by Terminal" }
            switch adapter.usb {
            case .checking: return "Checking USB"
            case .ready: return "Ready"
            case .disk: return "Virtual CD mode"
            case .diskAccess: return "USB access requires an administrator"
            case .restricted: return "macOS is restricting USB access"
            case .multiple: return "Multiple matching USB devices"
            case .absent: return "TX50UH not detected"
            case .error: return "Could not read USB status"
            }
        }
    }

    private var statusHint: String? {
        if adapter.externalConnection { return "Press Control-C in Terminal to release the adapter." }
        switch adapter.phase {
        case .restoring: return adapter.lastNetwork?.name
        case .authorizing: return "Confirm in the macOS dialog."
        case .associating, .addressing: return adapter.connectedName
        case .idle:
            switch adapter.usb {
            case .disk: return "Enable Wi-Fi mode to scan for networks."
            case .absent: return "Plug the adapter into a USB port on your Mac."
            case .error: return "Check the USB port and reconnect the adapter."
            default: return nil
            }
        default: return nil
        }
    }
}

struct CredentialsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var savePassword = false
    @State private var hasSavedPassword = false
    @State private var useSavedPassword = false
    @State private var checkingKeychain = true
    @State private var working = false
    @State private var message: String?
    @FocusState private var passwordFocused: Bool
    let network: WiFiNetwork
    let switching: Bool
    let submit: (AdapterModel.Connection) -> Void

    private var isOpen: Bool { network.security == .open }
    private var busy: Bool { working || (checkingKeychain && !isOpen) }

    private var valid: Bool {
        isOpen || useSavedPassword || ((8...63).contains(password.utf8.count) &&
                   password.utf8.allSatisfy { $0 >= 32 && $0 != 127 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(network.name, systemImage: isOpen ? "wifi" : "lock.fill")
                .font(.title2.weight(.semibold))

            if !isOpen {
                if checkingKeychain {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking Keychain").foregroundStyle(.secondary)
                    }
                } else {
                    if useSavedPassword {
                        Label("Use Saved Password", systemImage: "key.fill")
                            .font(.callout.weight(.medium))
                    } else {
                        manualPassword
                    }
                    if hasSavedPassword {
                        HStack {
                            Button(useSavedPassword ? "Enter a Different Password" : "Use Saved Password") {
                                useSavedPassword.toggle()
                                password = ""
                                message = nil
                            }
                            Spacer()
                            Button("Delete Saved Password", role: .destructive) {
                                Task { await forgetPassword() }
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .disabled(working)
                    }
                }
            }

            if let message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button(switching ? "Switch Network" : "Connect") {
                    if useSavedPassword {
                        Task { await connectWithSavedPassword() }
                    } else {
                        connect(isOpen ? .open : .entered(password: password, save: savePassword))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || busy)
            }
        }
        .padding(23)
        .frame(width: 405)
        .task { await checkSavedPassword() }
    }

    private var manualPassword: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Wi-Fi password").font(.callout.weight(.medium))
            SecureField("Enter password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($passwordFocused)
                .task { passwordFocused = true }
            if !password.isEmpty && !valid {
                Text("WPA passwords must be 8 to 63 bytes long.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle("Save password", isOn: $savePassword)
                .toggleStyle(.checkbox)
            if savePassword {
                Text("Save to Keychain after a successful connection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(working)
    }

    private func checkSavedPassword() async {
        guard !isOpen else { return }
        do {
            hasSavedPassword = try await WiFiKeychain.shared.contains(network.keychainAccount)
            useSavedPassword = hasSavedPassword
            savePassword = hasSavedPassword
        } catch {
            message = "Could not check Keychain. You can enter the password."
        }
        checkingKeychain = false
    }

    private func connectWithSavedPassword() async {
        working = true
        defer { working = false }
        do {
            if let value = try await WiFiKeychain.shared.password(for: network.keychainAccount) {
                connect(.saved(password: value))
            } else {
                hasSavedPassword = false
                useSavedPassword = false
                savePassword = false
                message = "The saved password is no longer in Keychain. Re-enter it to connect."
            }
        } catch {
            useSavedPassword = false
            message = "Could not read the password from Keychain. You can enter it again."
        }
    }

    private func forgetPassword() async {
        working = true
        defer { working = false }
        do {
            try await WiFiKeychain.shared.forget(network.keychainAccount)
            hasSavedPassword = false
            useSavedPassword = false
            savePassword = false
            message = nil
        } catch {
            message = "Could not delete the password from Keychain."
        }
    }

    private func connect(_ access: AdapterModel.Connection.Access) {
        password = ""
        dismiss()
        submit(AdapterModel.Connection(network: network, access: access))
    }
}
