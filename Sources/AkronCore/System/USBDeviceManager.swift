import Foundation
import IOKit
import IOKit.usb

/// Physical host USB device discovered via IOKit (`IOUSBHostDevice`) or `system_profiler SPUSBDataType -json`.
public struct HostUSBDevice: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String {
        if let loc = locationID, !loc.isEmpty {
            return String(format: "%04x:%04x@%@", vendorID, productID, loc)
        }
        if let serial = serialNumber, !serial.isEmpty {
            return String(format: "%04x:%04x#%@", vendorID, productID, serial)
        }
        return String(format: "%04x:%04x", vendorID, productID)
    }

    public var vendorID: UInt16
    public var productID: UInt16
    public var productName: String
    public var vendorName: String
    public var serialNumber: String?
    public var locationID: String?
    public var speed: String?

    public var displayTitle: String {
        if !vendorName.isEmpty && !productName.localizedCaseInsensitiveContains(vendorName) {
            return "\(vendorName) \(productName)"
        }
        return productName.isEmpty ? vidPidHex : productName
    }

    public var vidPidHex: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    public init(
        vendorID: UInt16,
        productID: UInt16,
        productName: String,
        vendorName: String = "",
        serialNumber: String? = nil,
        locationID: String? = nil,
        speed: String? = nil
    ) {
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.vendorName = vendorName
        self.serialNumber = serialNumber
        self.locationID = locationID
        self.speed = speed
    }

    public func asFilter() -> USBPassthroughFilter {
        USBPassthroughFilter(
            vendorID: vendorID,
            productID: productID,
            productName: productName,
            vendorName: vendorName,
            serialNumber: serialNumber
        )
    }
}

/// Enumerates connected host USB 3.0 / 2.0 devices for hot-attach passthrough into QEMU HVF (`usb-host`).
public enum USBDeviceManager {

    public static func listConnectedDevices() -> [HostUSBDevice] {
        let iokitDevices = enumerateViaIOKit()
        if !iokitDevices.isEmpty {
            return iokitDevices
        }
        return enumerateViaSystemProfiler()
    }

    private static func enumerateViaIOKit() -> [HostUSBDevice] {
        var devices: [HostUSBDevice] = []
        var seen: Set<String> = []

        for className in ["IOUSBHostDevice", "IOUSBDevice"] {
            guard let matching = IOServiceMatching(className) else { continue }
            var iter: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter)
            guard kr == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iter) }

            var service = IOIteratorNext(iter)
            while service != 0 {
                defer {
                    IOObjectRelease(service)
                    service = IOIteratorNext(iter)
                }

                var propsRef: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
                    continue
                }

                let vid = (dict["idVendor"] as? NSNumber)?.uint16Value ?? 0
                let pid = (dict["idProduct"] as? NSNumber)?.uint16Value ?? 0
                guard vid != 0 && pid != 0 else { continue }

                let deviceClass = (dict["bDeviceClass"] as? NSNumber)?.intValue ?? 0
                // Skip USB hubs & built-in Apple root/internal hubs
                if deviceClass == 9 { continue }

                let product = (dict["USB Product Name"] as? String)
                    ?? (dict["kUSBProductString"] as? String)
                    ?? (dict["IORegistryEntryName"] as? String)
                    ?? "USB Device"
                if vid == 0x05ac && (product.localizedCaseInsensitiveContains("Root Hub") || product.localizedCaseInsensitiveContains("T2") || product.localizedCaseInsensitiveContains("Bridge")) {
                    continue
                }

                let vendor = (dict["USB Vendor Name"] as? String)
                    ?? (dict["kUSBVendorString"] as? String)
                    ?? ""
                let serial = (dict["USB Serial Number"] as? String)
                    ?? (dict["kUSBSerialNumberString"] as? String)
                let locNum = (dict["locationID"] as? NSNumber)?.uint32Value
                let locStr = locNum.map { String(format: "0x%08x", $0) }
                let speedCode = (dict["Device Speed"] as? NSNumber)?.intValue
                let speedStr: String? = speedCode.map { code in
                    switch code {
                    case 0: return "Low Speed (1.5 Mbps)"
                    case 1: return "Full Speed (12 Mbps)"
                    case 2: return "High Speed (480 Mbps)"
                    case 3: return "SuperSpeed (5 Gbps)"
                    case 4: return "SuperSpeed+ (10 Gbps)"
                    default: return "USB"
                    }
                }

                let dev = HostUSBDevice(
                    vendorID: vid,
                    productID: pid,
                    productName: product,
                    vendorName: vendor,
                    serialNumber: serial,
                    locationID: locStr,
                    speed: speedStr
                )
                if seen.insert(dev.id).inserted {
                    devices.append(dev)
                }
            }
            if !devices.isEmpty { break }
        }

        return devices.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
    }

    private static func enumerateViaSystemProfiler() -> [HostUSBDevice] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        proc.arguments = ["SPUSBDataType", "-json"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return parseSystemProfilerJSON(data)
    }

    /// Parses `system_profiler SPUSBDataType -json` payloads into `[HostUSBDevice]`.
    public static func parseSystemProfilerJSON(_ data: Data) -> [HostUSBDevice] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let top = root["SPUSBDataType"] as? [[String: Any]] else {
            return []
        }

        var results: [HostUSBDevice] = []
        var seen: Set<String> = []

        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let sub = item["_items"] as? [[String: Any]] {
                    walk(sub)
                }
                guard let vid = parseHexUInt16(item["vendor_id"] as? String),
                      let pid = parseHexUInt16(item["product_id"] as? String) else {
                    continue
                }
                let name = (item["_name"] as? String) ?? "USB Device"
                if vid == 0x05ac && (name.localizedCaseInsensitiveContains("Hub") || name.localizedCaseInsensitiveContains("Root")) {
                    continue
                }
                let manufacturer = (item["manufacturer"] as? String) ?? ""
                let serial = item["serial_num"] as? String
                let loc = item["location_id"] as? String
                let speed = item["device_speed"] as? String
                let dev = HostUSBDevice(
                    vendorID: vid,
                    productID: pid,
                    productName: name,
                    vendorName: manufacturer,
                    serialNumber: serial,
                    locationID: loc,
                    speed: speed
                )
                if seen.insert(dev.id).inserted {
                    results.append(dev)
                }
            }
        }

        walk(top)
        return results.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
    }

    private static func parseHexUInt16(_ raw: String?) -> UInt16? {
        guard let raw else { return nil }
        let token = raw.split(separator: " ").first.map(String.init) ?? raw
        let cleaned = token.lowercased().replacingOccurrences(of: "0x", with: "")
        return UInt16(cleaned, radix: 16)
    }
}
