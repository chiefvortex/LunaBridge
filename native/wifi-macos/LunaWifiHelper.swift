import CoreWLAN
import Darwin
import Foundation

private func hasCameraSubnetIp(_ ifaceName: String) -> Bool {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return false }
    defer { freeifaddrs(first) }
    var cur: UnsafeMutablePointer<ifaddrs>? = first
    while let node = cur {
        let addr = node.pointee
        let name = String(cString: addr.ifa_name)
        if name == ifaceName, let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let sin = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self)
            var ipAddr = sin.pointee.sin_addr
            if inet_ntop(AF_INET, &ipAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buf)
                if ip.hasPrefix("192.168.42.") {
                    return true
                }
            }
        }
        cur = addr.ifa_next
    }
    return false
}

private func waitForCameraIp(_ ifaceName: String, seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if hasCameraSubnetIp(ifaceName) { return true }
        Thread.sleep(forTimeInterval: 0.25)
    }
    return hasCameraSubnetIp(ifaceName)
}

private func runNetworksetup(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    } catch {
        return (-1, error.localizedDescription)
    }
}

private func resolveWifiInterface(_ preferred: String) -> CWInterface? {
    let client = CWWiFiClient.shared()
    if !preferred.isEmpty && preferred != "auto", let iface = client.interface(withName: preferred) {
        return iface
    }
    return client.interface() ?? client.interfaces()?.first
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    print("ERROR missing_command")
    exit(1)
}

switch cmd {
case "scan-luna":
    let preferredIface = args.count > 1 ? args[1] : "auto"
    guard let iface = resolveWifiInterface(preferredIface) else {
        print("NONE")
        exit(0)
    }
    do {
        let nets = try iface.scanForNetworks(withSSID: nil)
        let matches = nets
            .filter { net in
                guard let s = net.ssid else { return false }
                return s.contains("Luna Ultra") || s.hasSuffix(".OSC")
            }
            .sorted { $0.rssiValue > $1.rssiValue }
        if let best = matches.first, let ssid = best.ssid, !ssid.isEmpty {
            print("FOUND \(ssid)")
        } else {
            print("NONE")
        }
    } catch {
        print("NONE")
    }

case "join":
    guard args.count >= 3 else {
        print("ERROR missing_join_args")
        exit(1)
    }
    let ifaceName = args[1]
    let ssid = args[2]
    let password = args.count > 3 && !args[3].isEmpty ? args[3] : nil
    let activeIfaceName = resolveWifiInterface(ifaceName)?.interfaceName ?? (ifaceName == "auto" ? "en0" : ifaceName)

    if hasCameraSubnetIp(activeIfaceName) {
        print("OK")
        exit(0)
    }

    if let cwIface = resolveWifiInterface(activeIfaceName) {
        for attempt in 0..<5 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.7) }
            if let nets = try? cwIface.scanForNetworks(withSSID: ssid.data(using: .utf8)),
               let target = nets.sorted(by: { $0.rssiValue > $1.rssiValue }).first {
                do {
                    try cwIface.associate(to: target, password: password)
                    if waitForCameraIp(activeIfaceName, seconds: 4.5) {
                        print("OK")
                        exit(0)
                    }
                } catch {
                    // Fall through to retry / networksetup fallback
                }
            }
        }
    }

    var nsArgs = ["-setairportnetwork", activeIfaceName, ssid]
    if let password { nsArgs.append(password) }
    let (status, out) = runNetworksetup(nsArgs)
    if status == 0,
       !out.hasPrefix("Failed"),
       !out.hasPrefix("Could not"),
       !out.hasPrefix("Error:"),
       waitForCameraIp(activeIfaceName, seconds: 5.0) {
        print("OK")
        exit(0)
    }
    print("ERROR join_failed \(out)")
    exit(1)

case "preferred-home":
    let ifaceName = args.count > 1 && args[1] != "auto" ? args[1] : (resolveWifiInterface("auto")?.interfaceName ?? "en0")
    let (status, out) = runNetworksetup(["-listpreferredwirelessnetworks", ifaceName])
    guard status == 0 else { exit(0) }
    for rawLine in out.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("Preferred networks") { continue }
        if line.contains("Luna Ultra") || line.hasSuffix(".OSC") { continue }
        print(line)
        exit(0)
    }

default:
    print("ERROR unknown_command")
    exit(1)
}
