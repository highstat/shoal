// What the Mac is doing right now, for the download rules: power source, the kind of network,
// whether a VPN is up, and whether something is using the microphone (a call).

import AppKit
import CoreAudio
import IOKit.ps
import Network
import Observation

@MainActor @Observable
final class Conditions {
    static let shared = Conditions()

    private(set) var onBattery = false
    /// A phone hotspot or a network marked as metered, or Low Data Mode.
    private(set) var expensiveNetwork = false
    /// The VPN device traffic can be bound to, e.g. "utun4".
    private(set) var vpnInterface: String?
    private(set) var microphoneInUse = false

    /// Called on the main actor whenever any condition changes.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var timer: Timer?

    private init() {}

    func start() {
        guard timer == nil else { return }
        monitor.pathUpdateHandler = { path in
            let expensive = path.isExpensive || path.isConstrained
            Task { @MainActor in
                Conditions.shared.update(expensive: expensive)
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.shoal.path"))
        refresh()
        // Power, VPN devices and the microphone have no single cheap notification; a light poll is enough.
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in Conditions.shared.refresh() }
        }
    }

    private func update(expensive: Bool) {
        guard expensive != expensiveNetwork else { return }
        expensiveNetwork = expensive
        onChange?()
    }

    func refresh() {
        let battery = Self.runningOnBattery()
        let vpn = Self.findVPNInterface()
        let mic = Self.microphoneRunning()
        var changed = false
        if battery != onBattery { onBattery = battery; changed = true }
        if vpn != vpnInterface { vpnInterface = vpn; changed = true }
        if mic != microphoneInUse { microphoneInUse = mic; changed = true }
        if changed { onChange?() }
    }

    // MARK: probes

    nonisolated static func runningOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }

    /// A tunnel device that is up and carries an IPv4 or a routable IPv6 address. macOS keeps a few
    /// utun devices for its own services; those only have link-local addresses and are skipped.
    nonisolated static func findVPNInterface() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var v4: Set<String> = [], v6: Set<String> = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let address = entry.pointee.ifa_addr else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains(where: name.hasPrefix) else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                v4.insert(name)
            case AF_INET6:
                let linkLocal = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a6 in
                    withUnsafeBytes(of: a6.pointee.sin6_addr) { $0[0] == 0xfe && ($0[1] & 0xc0) == 0x80 }
                }
                if !linkLocal { v6.insert(name) }
            default:
                break
            }
        }
        return (v4.isEmpty ? v6 : v4).sorted().first
    }

    /// True while any app records from the default input device, which during a call it does.
    nonisolated static func microphoneRunning() -> Bool {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }
}
