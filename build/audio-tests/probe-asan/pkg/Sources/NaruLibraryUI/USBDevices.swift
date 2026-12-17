import Foundation
import IOKit
import IOKit.usb
import NaruModel
import SwiftUI

// USB device list for the profile editor (USB redirection, see build/handoff/usb.md).
// IOKit only — the library UI never loads libusb; the session engine does, when a profile
// actually redirects a device.

/// Whether this build ships the libusb library the engine loads for USB redirection.
enum USBRedirectionSupport {
    static let libraryName = "libusb-1.0.0.dylib"

    static var isBundled: Bool {
        var candidates: [URL] = []
        if let frameworks = Bundle.main.privateFrameworksURL {
            candidates.append(frameworks.appendingPathComponent(libraryName))
        }
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent(libraryName))
        }
        return candidates.contains { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// One attached USB device as IOKit reports it.
struct USBDeviceInfo: Identifiable, Hashable {
    enum Kind: Hashable {
        case hub, input, storage, audio, video, communications, network, printer, smartCard,
             wireless, vendorSpecific, other
    }

    /// IORegistry entry id: stable while the device stays plugged in.
    let id: UInt64
    let vendorID: UInt16
    let productID: UInt16
    let productName: String
    let vendorName: String
    let serial: String
    let locationID: UInt32
    let deviceClass: UInt8
    let interfaceClasses: [UInt8]
    /// A macOS driver (kext or DriverKit) is bound to at least one interface. Such a device
    /// cannot be taken over without root or the com.apple.vm.device-access entitlement.
    let driverBound: Bool

    var displayName: String {
        let product = productName.trimmingCharacters(in: .whitespaces)
        let vendor = vendorName.trimmingCharacters(in: .whitespaces)
        if product.isEmpty { return vendor.isEmpty ? L10n.usbUnknownDevice : vendor }
        if vendor.isEmpty || product.localizedCaseInsensitiveContains(vendor) { return product }
        return "\(vendor) \(product)"
    }

    var idString: String { String(format: "%04x:%04x", vendorID, productID) }

    /// The most telling class of the device (interface classes win over the device class,
    /// which is 0 for most devices).
    var kind: Kind {
        let classes = interfaceClasses + [deviceClass]
        func has(_ c: UInt8) -> Bool { classes.contains(c) }
        if deviceClass == 0x09 { return .hub }
        if has(0x0B) { return .smartCard }
        if has(0x08) { return .storage }
        if has(0x0E) { return .video }
        if has(0x01) { return .audio }
        if has(0x03) { return .input }
        if has(0x07) { return .printer }
        if has(0x02) || has(0x0A) {
            // CDC: ECM/NCM/EEM network adapters announce data + comm; treat as network
            // when no serial-looking subclass can be told apart — the hint is the same.
            return .communications
        }
        if has(0xE0) { return .wireless }
        if has(0xFF) { return .vendorSpecific }
        return .other
    }

    /// Short explanation shown next to the device.
    var hint: String {
        if kind == .hub { return L10n.usbHintHub }
        guard driverBound else { return L10n.usbHintAvailable }
        switch kind {
        case .input: return L10n.usbHintInput
        case .storage: return L10n.usbHintStorage
        case .audio: return L10n.usbHintAudio
        case .video: return L10n.usbHintVideo
        case .smartCard: return L10n.usbHintSmartCard
        case .printer: return L10n.usbHintPrinter
        case .communications, .network: return L10n.usbHintCommunications
        default: return L10n.usbHintInUse
        }
    }

    /// True when redirection can be expected to work for an ordinary (non-root) user.
    var probablyRedirectable: Bool { kind != .hub && !driverBound }

    func matches(_ selection: USBDeviceSelection) -> Bool {
        guard vendorID == selection.vendorID, productID == selection.productID else { return false }
        return selection.serial.isEmpty || selection.serial == serial
    }
}

/// Lists attached USB devices and keeps the list current on plug / unplug.
@MainActor
final class USBDeviceMonitor: ObservableObject {
    @Published private(set) var devices: [USBDeviceInfo] = []

    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var pendingRefresh: DispatchWorkItem?

    init() {
        start()
        refresh()
    }

    deinit {
        for it in iterators { IOObjectRelease(it) }
        if let port { IONotificationPortDestroy(port) }
    }

    private func start() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            // Drain the iterator to re-arm the notification.
            while case let entry = IOIteratorNext(iterator), entry != 0 { IOObjectRelease(entry) }
            guard let refcon else { return }
            let monitor = Unmanaged<USBDeviceMonitor>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.scheduleRefresh() }
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let kr = IOServiceAddMatchingNotification(port, type, IOServiceMatching("IOUSBHostDevice"),
                                                      callback, context, &iterator)
            guard kr == KERN_SUCCESS else { continue }
            while case let entry = IOIteratorNext(iterator), entry != 0 { IOObjectRelease(entry) }
            iterators.append(iterator)
        }
    }

    /// Drivers bind a moment after a device arrives: refresh now and once more shortly after.
    private func scheduleRefresh() {
        refresh()
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func refresh() {
        let list = Self.enumerate()
        if list != devices { devices = list }
    }

    nonisolated static func enumerate() -> [USBDeviceInfo] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [USBDeviceInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let info = describe(service) { result.append(info) }
        }
        return result.sorted {
            ($0.kind == .hub ? 1 : 0, $0.displayName.lowercased(), $0.locationID)
                < ($1.kind == .hub ? 1 : 0, $1.displayName.lowercased(), $1.locationID)
        }
    }

    private nonisolated static func describe(_ service: io_service_t) -> USBDeviceInfo? {
        func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue()
        }
        func number(_ entry: io_registry_entry_t, _ key: String) -> Int? {
            (property(entry, key) as? NSNumber)?.intValue
        }
        func string(_ key: String) -> String { (property(service, key) as? String) ?? "" }

        guard let vendor = number(service, "idVendor"), let product = number(service, "idProduct")
        else { return nil }
        var entryID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &entryID)

        // Interfaces are children of the device in the service plane; a driver bound to an
        // interface is a child of the interface (the same test libusb uses). User clients
        // (e.g. another app talking to it) are not drivers.
        var classes: [UInt8] = []
        var bound = false
        var children: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS {
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                guard IOObjectConformsTo(child, "IOUSBHostInterface") != 0 else { continue }
                if let c = number(child, "bInterfaceClass") { classes.append(UInt8(truncatingIfNeeded: c)) }
                var grandChildren: io_iterator_t = 0
                guard IORegistryEntryGetChildIterator(child, kIOServicePlane, &grandChildren) == KERN_SUCCESS
                else { continue }
                while case let driver = IOIteratorNext(grandChildren), driver != 0 {
                    if IOObjectConformsTo(driver, "IOUserClient") == 0 { bound = true }
                    IOObjectRelease(driver)
                }
                IOObjectRelease(grandChildren)
            }
            IOObjectRelease(children)
        }

        let productName = (property(service, "USB Product Name") as? String)
            ?? (property(service, "kUSBProductString") as? String) ?? ""
        let vendorName = (property(service, "USB Vendor Name") as? String)
            ?? (property(service, "kUSBVendorString") as? String) ?? ""
        return USBDeviceInfo(
            id: entryID,
            vendorID: UInt16(truncatingIfNeeded: vendor),
            productID: UInt16(truncatingIfNeeded: product),
            productName: productName,
            vendorName: vendorName,
            serial: string("kUSBSerialNumberString"),
            locationID: UInt32(truncatingIfNeeded: number(service, "locationID") ?? 0),
            deviceClass: UInt8(truncatingIfNeeded: number(service, "bDeviceClass") ?? 0),
            interfaceClasses: classes,
            driverBound: bound
        )
    }
}

// MARK: - Editor section

/// "USB Devices" section of the profile editor's Devices & Audio tab.
struct USBRedirectionSection: View {
    @Binding var settings: USBRedirectionSettings
    @StateObject private var monitor = USBDeviceMonitor()

    private var available: Bool { USBRedirectionSupport.isBundled }

    var body: some View {
        Section {
            Picker(L10n.usbFieldMode, selection: $settings.mode) {
                Text(L10n.usbModeOff).tag(USBRedirectionSettings.Mode.off)
                Text(L10n.usbModeSelected).tag(USBRedirectionSettings.Mode.selected)
            }
            .disabled(!available && settings.mode == .off)

            if settings.mode == .selected {
                if settings.devices.isEmpty {
                    Caption(L10n.usbNoDevicesSelected)
                }
                ForEach(settings.devices) { selection in
                    selectedRow(selection)
                }
                HStack {
                    Spacer()
                    addMenu
                }
                Toggle(L10n.usbFieldNewDevices, isOn: $settings.redirectNewDevices)
                    .help(L10n.usbNewDevicesHelp)
            }
        } header: {
            Text(L10n.sectionUSB)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !available { Caption(L10n.usbNotInBuild, footer: true) }
                Caption(L10n.usbCaption, footer: true)
                Caption(L10n.usbHostCaption, footer: true)
            }
        }
    }

    private func selectedRow(_ selection: USBDeviceSelection) -> some View {
        let attached = monitor.devices.first { $0.matches(selection) }
        return HStack(spacing: 8) {
            Image(systemName: "cable.connector")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(selection.name.isEmpty ? selection.idString : selection.name)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(selection.idString).monospacedDigit()
                    Text("·")
                    if let attached {
                        if attached.probablyRedirectable {
                            Text(L10n.usbStatusReady)
                        } else {
                            Label(attached.hint, systemImage: "exclamationmark.triangle")
                                .labelStyle(.titleAndIcon)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Text(L10n.usbStatusNotConnected)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
            Spacer()
            Button {
                settings.devices.removeAll { $0.id == selection.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help(L10n.usbActionRemove)
            .accessibilityLabel(L10n.usbActionRemove)
        }
    }

    private var candidates: [USBDeviceInfo] {
        monitor.devices.filter { device in
            device.kind != .hub && !settings.devices.contains { device.matches($0) }
        }
    }

    private var addMenu: some View {
        Menu(L10n.usbActionAddEllipsis) {
            let list = candidates
            if list.isEmpty {
                Text(L10n.usbNoAttachedDevices)
            }
            let ready = list.filter(\.probablyRedirectable)
            let busy = list.filter { !$0.probablyRedirectable }
            if !ready.isEmpty {
                Section(L10n.usbMenuAvailable) {
                    ForEach(ready) { device in menuItem(device) }
                }
            }
            if !busy.isEmpty {
                Section(L10n.usbMenuInUse) {
                    ForEach(busy) { device in menuItem(device) }
                }
            }
        }
        .fixedSize()
        .onAppear { monitor.refresh() }
    }

    private func menuItem(_ device: USBDeviceInfo) -> some View {
        Button {
            settings.devices.append(USBDeviceSelection(vendorID: device.vendorID, productID: device.productID,
                                                       serial: device.serial, name: device.displayName))
        } label: {
            Text("\(device.displayName) (\(device.idString)) — \(device.hint)")
        }
    }
}
