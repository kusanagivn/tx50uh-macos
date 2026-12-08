import AppKit
import Foundation
import SwiftUI
import SystemConfiguration

struct WiFiNetwork: Identifiable, Equatable {
    enum Security: Int, Codable {
        case open = 0, unsupported, wpa2, wpa3

        var isPersonal: Bool { self == .wpa2 || self == .wpa3 }

        var label: String {
            switch self {
            case .open: "Open network"
            case .unsupported: "Unsupported security"
            case .wpa2: "WPA2 Personal"
            case .wpa3: "WPA3 Personal"
            }
        }
    }

    let name: String
    let frequency: Int
    let signal: Int
    let security: Security
    /// True when the scan saw this network on both 2.4 GHz and 5 GHz.
    var dualBand = false

    var id: String { "\(security.rawValue):\(name)" }
    var band: String { dualBand ? "2.4 + 5 GHz" : frequency < 3000 ? "2.4 GHz" : "5 GHz" }
    var profile: WiFiProfile { WiFiProfile(name: name, security: security) }
    var keychainAccount: String { profile.keychainAccount }

    static func parse(_ output: String) -> [WiFiNetwork] {
        var strongest = [String: WiFiNetwork]()
        var bandsSeen = [String: Set<Int>]()
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ")
            guard fields.count == 4, let frequency = Int(fields[0]), let signal = Int(fields[1]),
                  let kind = Int(fields[2]), let security = Security(rawValue: kind) else { continue }
            let hex = Array(fields[3].utf8)
            guard (2...64).contains(hex.count), hex.count.isMultiple(of: 2) else { continue }
            func digit(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 48...57: byte - 48
                case 97...102: byte - 87
                default: nil
                }
            }
            var nameBytes = [UInt8]()
            for index in stride(from: 0, to: hex.count, by: 2) {
                guard let left = digit(hex[index]), let right = digit(hex[index + 1]) else { break }
                nameBytes.append(left * 16 + right)
            }
            guard nameBytes.count * 2 == hex.count,
                  nameBytes.allSatisfy({ $0 >= 32 && $0 != 127 }),
                  let name = String(bytes: nameBytes, encoding: .utf8) else { continue }
            var network = WiFiNetwork(name: name, frequency: frequency, signal: signal, security: security)
            let previous = strongest[network.id]
            let bands = (bandsSeen[network.id] ?? []).union([frequency < 3000 ? 2 : 5])
            bandsSeen[network.id] = bands
            network.dualBand = bands.count == 2
            if previous.map({ $0.signal < signal }) ?? true {
                strongest[network.id] = network
            } else if network.dualBand {
                strongest[network.id]?.dualBand = true
            }
        }
        return strongest.values.sorted {
            if $0.signal != $1.signal { return $0.signal > $1.signal }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }
}

struct WiFiProfile: Codable, Equatable {
    let name: String
    let security: WiFiNetwork.Security

    var keychainAccount: String { "\(security.rawValue):\(Data(name.utf8).base64EncodedString())" }

    init(name: String, security: WiFiNetwork.Security) {
        self.name = name
        self.security = security
    }

    init?(keychainAccount: String) {
        let parts = keychainAccount.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let value = Int(parts[0]), let security = WiFiNetwork.Security(rawValue: value),
              security.isPersonal, let bytes = Data(base64Encoded: String(parts[1])),
              (1...32).contains(bytes.count), bytes.allSatisfy({ $0 >= 32 && $0 != 127 }),
              let name = String(data: bytes, encoding: .utf8) else { return nil }
        self.init(name: name, security: security)
    }
}

@MainActor
final class AdapterModel: ObservableObject {
    enum USB: Equatable { case checking, ready, disk, diskAccess, restricted, multiple, absent, error }
    enum Phase: Equatable {
        case idle, switching, scanning, restoring, authorizing, associating, addressing, online, stopping
    }

    private enum PreferenceKey {
        static let preferred = "preferTX50UH"
        static let autoConnect = "autoConnectOnOpen"
        static let lastNetwork = "lastConnectedNetwork"
    }

    @Published private(set) var usb: USB = .checking
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var networks: [WiFiNetwork] = []
    @Published private(set) var scanned = false
    @Published private(set) var externalConnection = false
    @Published private(set) var connectedName: String?
    @Published private(set) var connectedPasswordSaved = false
    @Published private(set) var ip = ""
    @Published private(set) var interface = ""
    @Published private(set) var routePending = false
    @Published private(set) var notice: String?
    @Published private(set) var usbEvent: String?
    @Published private(set) var reloading = false
    @Published private(set) var details = ""
    @Published private(set) var preferred: Bool
    @Published private(set) var autoConnect: Bool
    @Published private(set) var lastNetwork: WiFiProfile?

    private let defaults: UserDefaults
    private let keychain: WiFiKeychain
    private var preferredSetting: Bool
    private var registryID: UInt64?
    private var storageLocation: UInt32?
    private var currentNetwork: WiFiProfile?
    private var attemptedInitialScan = false
    private var attemptedInitialSwitch = false
    private var checkedSavedProfiles = false
    private var preparingStartup = false
    private var session: DriverSession?
    private var pending: Connection?
    private var credentialToSave: (network: WiFiNetwork, password: String)?
    private var checking = false
    private var removed = false

    struct Connection {
        enum Access {
            case open
            case entered(password: String, save: Bool)
            case saved(password: String)
        }

        let network: WiFiNetwork
        let access: Access
    }

    init(defaults: UserDefaults = .standard, keychain: WiFiKeychain = .shared) {
        self.defaults = defaults
        self.keychain = keychain
        let preferred = defaults.object(forKey: PreferenceKey.preferred) as? Bool ?? true
        self.preferred = preferred
        self.preferredSetting = preferred
        self.autoConnect = defaults.object(forKey: PreferenceKey.autoConnect) as? Bool ?? true
        self.lastNetwork = defaults.data(forKey: PreferenceKey.lastNetwork).flatMap {
            try? JSONDecoder().decode(WiFiProfile.self, from: $0)
        }
    }

    var nearbyLastNetwork: WiFiNetwork? {
        guard let lastNetwork else { return nil }
        return networks.first { $0.keychainAccount == lastNetwork.keychainAccount }
    }

    func setAutoConnect(_ enabled: Bool) {
        autoConnect = enabled
        defaults.set(enabled, forKey: PreferenceKey.autoConnect)
        if !enabled && phase == .restoring { phase = .idle }
    }

    /// Ends an earlier copy of the app and any privileged helper it left running. Called once at launch.
    /// macOS asks for an administrator only when a helper owned by root is still alive.
    func endPreviousSession() async {
        let current = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != current.processIdentifier }
        others.forEach { $0.terminate() }
        for _ in 0..<20 where others.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }

        // A helper whose app just quit ends by itself after cleaning up its routes.
        for _ in 0..<8 {
            guard await hasRootHelpers() else { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let result = await DriverTools.run(DriverTools.osascript,
            DriverTools.authorization(DriverTools.usb, ["cleanup"]))
        details = result.output
        if await hasRootHelpers() {
            notice = "A previous session is still running. Reopen the app and authorize it to end that session."
        }
    }

    private func hasRootHelpers() async -> Bool {
        // ps can read the arguments of root processes without privileges.
        let result = await DriverTools.run(URL(fileURLWithPath: "/bin/ps"), ["axww", "-o", "user=,command="], separateErrors: true)
        return result.output.split(whereSeparator: \.isNewline).contains { line in
            line.hasPrefix("root") && (line.hasSuffix("/bin/tx50uh-usb switch") ||
                line.contains("/bin/tx50uh gui-session "))
        }
    }

    func refreshOnOpen() async {
        await refresh()
        guard phase == .idle, !externalConnection, !attemptedInitialScan, !preparingStartup, !reloading,
              usb == .ready || usb == .disk else { return }

        preparingStartup = true
        Task {
            defer { preparingStartup = false }
            await prepareDetectedAdapter()
        }
    }

    private func prepareDetectedAdapter() async {
        if lastNetwork == nil, !checkedSavedProfiles {
            checkedSavedProfiles = true
            // An earlier version saved only credentials from successful connections.
            if let accounts = try? await keychain.savedAccounts(), accounts.count == 1,
               let profile = WiFiProfile(keychainAccount: accounts[0]), lastNetwork == nil {
                remember(profile)
            }
        }
        guard !Task.isCancelled, phase == .idle, !externalConnection else { return }

        if canScan {
            await scan()
        } else if usb == .disk, autoConnect, !attemptedInitialSwitch,
                  let profile = lastNetwork, profile.security.isPersonal {
            attemptedInitialSwitch = true
            let hasPassword = (try? await keychain.contains(profile.keychainAccount)) == true
            guard hasPassword, autoConnect, !Task.isCancelled else { return }
            await switchUSB()
        }
    }

    private func remember(_ profile: WiFiProfile) {
        lastNetwork = profile
        if let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: PreferenceKey.lastNetwork)
        }
    }

    private func reconnectOnOpen() async {
        guard canScan, autoConnect, !Task.isCancelled,
              let network = nearbyLastNetwork, network.security.isPersonal else { return }
        phase = .restoring

        do {
            let password = try await keychain.password(for: network.keychainAccount)
            guard phase == .restoring else { return }
            phase = .idle
            guard !Task.isCancelled, autoConnect, let password else { return }
            connect(Connection(network: network, access: .saved(password: password)))
        } catch {
            guard phase == .restoring else { return }
            phase = .idle
            if !Task.isCancelled {
                notice = "The saved password could not be read. Select the network to enter it again."
            }
        }
    }

    var canSwitchUSB: Bool { (usb == .disk || usb == .diskAccess) && phase == .idle }
    var canScan: Bool { usb == .ready && phase == .idle && !externalConnection }
    var canSelect: Bool { usb == .ready && (phase == .idle || phase == .online) && !externalConnection }

    func refresh() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let result = await DriverTools.run(DriverTools.usb, ["detect"])
        let previous = usb
        let fields = result.output.split(whereSeparator: \.isWhitespace)
        let detectedID = fields.count == 3 ? UInt64(fields[1]).flatMap { $0 == 0 ? nil : $0 } : nil
        let location = fields.count == 3 ? UInt32(fields[2]).flatMap { $0 == 0 ? nil : $0 } : nil
        switch (result.status, fields.first) {
        case (0, "wifi") where detectedID != nil: usb = .ready
        case (2, "storage") where detectedID != nil: usb = .disk
        case (3, "restricted") where detectedID != nil: usb = .restricted
        case (6, "storage-access") where detectedID != nil: usb = .diskAccess
        case (4, "multiple"): usb = .multiple
        case (1, "absent"): usb = .absent
        default: usb = .error
        }

        let key = "State:/Network/Service/tx50uh/IPv4" as CFString
        let active = SCDynamicStoreCopyValue(nil, key) as? [String: Any]
        externalConnection = session == nil && active?["InterfaceName"] as? String != nil

        // A new IORegistry entry can replace the old one between two polls.
        guard usb != .error, usb != .multiple else { return }
        // The kernel resets a misbehaving virtual CD, which replaces its registry entry on the same port.
        let inStorage = usb == .disk || usb == .diskAccess
        let resetInPlace = inStorage && location != nil && location == storageLocation &&
            !(previous == .diskAccess && usb == .disk)
        storageLocation = inStorage ? location : nil
        if detectedID != registryID || ([.restricted, .diskAccess].contains(previous) && usb == .disk) {
            if previous == .ready, registryID != nil, detectedID != registryID {
                if session == nil {
                    if usbEvent == nil { usbEvent = "TX50UH was unplugged. macOS is managing network connections." }
                } else {
                    markUSBRemoved()
                    disconnect()
                }
            }
            registryID = detectedID
            attemptedInitialScan = false
            if !resetInPlace { attemptedInitialSwitch = false }
            networks = []
            scanned = false
        }
    }

    func reloadDevice() async {
        guard !reloading, phase != .switching else { return }
        reloading = true
        defer { reloading = false }
        while checking && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard !Task.isCancelled else { return }
        await refresh()
        guard phase == .idle, !externalConnection else { return }
        attemptedInitialScan = false
        attemptedInitialSwitch = false
        if canSwitchUSB {
            await switchUSB()
        } else if canScan {
            await scan()
        }
    }

    private func markUSBRemoved() {
        if !removed { usbEvent = "TX50UH was unplugged. Restoring macOS network connectivity." }
        removed = true
    }

    func switchUSB() async {
        guard canSwitchUSB else { return }
        attemptedInitialSwitch = true
        phase = .switching
        notice = nil
        let result = await DriverTools.run(DriverTools.osascript,
            DriverTools.authorizationInUserSession(DriverTools.usb, ["switch"]))
        details = result.output
        await refresh()
        phase = .idle
        if usb == .ready {
            await scan()
        } else if result.status != 0 && usb != .restricted {
            attemptedInitialSwitch = true
            notice = result.output.contains("REMOVABLE_VOLUMES_DENIED") ?
                "macOS denied access to removable volumes. Check Files and Folders under Privacy & Security in System Settings." :
                result.output.contains("(-128)") ? "Administrator authorization was canceled." : "Could not switch TX50UH to Wi-Fi mode. See Diagnostics for details."
        }
    }

    func scan() async {
        guard canScan else { return }
        let originalID = registryID
        let firstScan = !attemptedInitialScan
        attemptedInitialScan = true
        phase = .scanning
        notice = nil
        let result = await DriverTools.run(DriverTools.driver, ["scan", "--list"], separateErrors: true)
        await refresh()
        phase = .idle
        guard usb == .ready, registryID == originalID else { return }
        if result.status == 0 {
            networks = WiFiNetwork.parse(result.output)
            scanned = true
            if firstScan { await reconnectOnOpen() }
        } else {
            notice = externalConnection ? "TX50UH is in use by a Terminal session." :
                "Wi-Fi scan failed. Check the USB connection and try again."
        }
    }

    func connect(_ connection: Connection) {
        guard canSelect else { return }
        if phase == .online {
            guard connection.network.name != connectedName else { return }
            pending = connection
            endSession()
        } else {
            start(connection)
        }
    }

    private func start(_ connection: Connection) {
        phase = .authorizing
        notice = nil
        details = ""
        currentNetwork = connection.network.profile
        connectedName = connection.network.name
        connectedPasswordSaved = false
        credentialToSave = nil
        let password: String
        let open: Bool
        switch connection.access {
        case .open:
            password = ""
            open = true
        case .entered(let value, let save):
            password = value
            open = false
            if save { credentialToSave = (connection.network, value) }
        case .saved(let value):
            password = value
            open = false
            connectedPasswordSaved = true
        }
        let session = DriverSession { [weak self] in self?.receive($0) }
        self.session = session
        do {
            try session.start(ssid: connection.network.name, password: password,
                              open: open, preferred: preferredSetting)
        } catch {
            session.closeSocket()
            self.session = nil
            credentialToSave = nil
            connectedPasswordSaved = false
            connectedName = nil
            currentNetwork = nil
            phase = .idle
            notice = "Could not start the TX50UH connection."
            details = error.localizedDescription
        }
    }

    func disconnect() {
        pending = nil
        if phase == .restoring {
            phase = .idle
        } else {
            endSession()
        }
    }

    private func endSession() {
        guard let session, phase != .stopping else { return }
        let online = phase == .online
        credentialToSave = nil
        phase = .stopping
        session.stop(online: online)
    }

    func setPreferred(_ enabled: Bool) {
        if phase == .idle {
            rememberPriority(enabled)
            return
        }
        guard phase == .online, !routePending else { return }
        routePending = session?.setPreferred(enabled) == true
        if !routePending { notice = "Could not request a routing change." }
    }

    private func rememberPriority(_ enabled: Bool) {
        preferred = enabled
        preferredSetting = enabled
        defaults.set(enabled, forKey: PreferenceKey.preferred)
    }

    private func saveConnectedPassword() {
        guard let credential = credentialToSave, let session else { return }
        credentialToSave = nil

        Task { [weak self, weak session, keychain] in
            do {
                try await keychain.save(credential.password,
                    for: credential.network.keychainAccount, networkName: credential.network.name)
                guard let self, let session, self.session === session else { return }
                self.connectedPasswordSaved = true
            } catch {
                guard let self, let session, self.session === session else { return }
                self.notice = "Wi-Fi is connected. Keychain could not save the password."
            }
        }
    }

    private func receive(_ event: DriverSession.Event) {
        switch event {
        case .message(let line):
            let fields = line.split(separator: " ")
            guard let event = fields.first else { return }
            if event == "USB_REMOVED" {
                markUSBRemoved()
                return
            }
            if event == "WIFI_FALLBACK", fields.count == 2 {
                markUSBRemoved()
                usbEvent = fields[1] == "1" ?
                    "TX50UH was unplugged. Built-in Wi-Fi is on." :
                    "TX50UH was unplugged. Check built-in Wi-Fi in System Settings."
                return
            }
            if phase == .stopping { return }
            switch event {
            case "ASSOCIATING": phase = .associating
            case "ADDRESS": phase = .addressing
            case "ONLINE" where fields.count == 4:
                interface = String(fields[1])
                ip = String(fields[2])
                preferred = fields[3] == "1"
                phase = .online
                usbEvent = nil
                if let currentNetwork { remember(currentNetwork) }
                saveConnectedPassword()
            case "ROUTE" where fields.count == 2:
                rememberPriority(fields[1] == "1")
                routePending = false
                notice = nil
            case "ROUTE_ERROR":
                routePending = false
                notice = "Could not apply IPv4 priority. Wi-Fi is still connected."
            default: break
            }
        case .finished(let status, let output):
            let prior = phase
            let voluntary = prior == .stopping
            let next = pending
            pending = nil
            session = nil
            credentialToSave = nil
            connectedPasswordSaved = false
            connectedName = nil
            currentNetwork = nil
            phase = .idle
            routePending = false
            preferred = preferredSetting
            ip = ""
            interface = ""
            details = output.trimmingCharacters(in: .whitespacesAndNewlines)

            let detached = removed || output.contains("[usb] system Wi-Fi")
            if detached {
                if output.contains("[usb] system Wi-Fi on after removal.") {
                    usbEvent = "TX50UH was unplugged. Built-in Wi-Fi is on."
                } else if output.contains("[usb] system Wi-Fi unavailable after removal.") {
                    usbEvent = "TX50UH was unplugged. Check built-in Wi-Fi in System Settings."
                } else {
                    usbEvent = "TX50UH was unplugged. macOS is managing network connections."
                }
                removed = false
            } else if !voluntary && status != 0 {
                if output.contains("(-128)") {
                    notice = "Administrator authorization was canceled."
                } else if prior == .addressing {
                    notice = "Wi-Fi authentication succeeded. The Mac did not receive an IP configuration."
                } else if prior == .associating {
                    notice = "Wi-Fi connection failed. Check the password and try again."
                } else {
                    notice = "Could not start the driver. See Diagnostics for details."
                }
            } else if prior == .online {
                notice = "The TX50UH session ended."
            }

            if let next, voluntary, usb == .ready, !detached {
                start(next)
            } else {
                Task { await refreshOnOpen() }
            }
        }
    }
}
