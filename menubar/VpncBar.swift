// Menu-bar status icon for vpnc (macOS). The title is the flag of the country of the server in use
// (red dot when mihomo is down or the server does not answer). The menu is deliberately small:
// server and ping, public IP, live speed, and three buttons — VPN off/on, restart, open the web
// panel. Everything else is in the `vpnc` CLI. Status comes from mihomo's API (address/secret from
// /etc/mihomo/control.json, readable by the admin group); VPN on/off and restart go through `vpnc`.
//
// Build:  swiftc -O -o VpncBar VpncBar.swift -framework Cocoa
// Run:    VpncBar            (menu-bar app)
//         VpncBar --once     (print the status once and exit; used by the tests)
import Cocoa
import Foundation

struct Control { var bind = "127.0.0.1:9090"; var secret = ""; var ui = false }

func loadControl() -> Control {
    var c = Control()
    if let d = FileManager.default.contents(atPath: ProcessInfo.processInfo.environment["VPNC_CONTROL_FILE"] ?? "/etc/mihomo/control.json"),
       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
        c.bind = (j["bind"] as? String) ?? c.bind
        c.secret = (j["secret"] as? String) ?? ""
        c.ui = (j["ui"] as? Bool) ?? false
    }
    return c
}

func api(_ path: String, timeout: TimeInterval = 4) -> [String: Any]? {
    let c = loadControl()
    guard let url = URL(string: "http://\(c.bind)\(path)") else { return nil }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.setValue("Bearer \(c.secret)", forHTTPHeaderField: "Authorization")
    var result: [String: Any]?
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        if let data = data, (resp as? HTTPURLResponse)?.statusCode == 200 {
            result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 1)
    return result
}

func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// `sudo -n` works for the manager only when install.sh put the rule in /etc/sudoers.d/vpnc.
func runVpncSudo(_ args: [String]) -> (Bool, String)? {
    let vpnc = "/usr/local/bin/vpnc"
    func sudo(_ a: [String]) -> (Int32, String)? {
        let p = Process(); let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo"); p.arguments = ["-n"] + a
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
    guard let probe = sudo(["-l", vpnc]), probe.0 == 0 else { return nil }
    guard let r = sudo([vpnc] + args) else { return nil }
    return (r.0 == 0, r.1.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Runs `vpnc <args>` as root: silently through sudo when the rule exists, otherwise through the
/// macOS administrator prompt; (success, output).
func runVpncAdmin(_ args: [String]) -> (Bool, String) {
    if let r = runVpncSudo(args) { return r }
    let cmd = "/usr/local/bin/vpnc " + args.map(shq).joined(separator: " ")
    let esc = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    var err: NSDictionary?
    let out = NSAppleScript(source: "do shell script \"\(esc)\" with administrator privileges")?.executeAndReturnError(&err)
    if let err = err { return (false, (err[NSAppleScript.errorMessage] as? String) ?? "ошибка") }
    return (true, out?.stringValue ?? "")
}

func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)?.replacingOccurrences(of: "&", with: "%26") ?? s }

/// First emoji flag (two regional-indicator scalars) of a server name, e.g. "🇺🇸 США N1" -> "🇺🇸".
func flag(of name: String) -> String? {
    let sc = Array(name.unicodeScalars)
    guard sc.count >= 2, (0x1F1E6...0x1F1FF).contains(sc[0].value), (0x1F1E6...0x1F1FF).contains(sc[1].value) else { return nil }
    return String(String.UnicodeScalarView([sc[0], sc[1]]))
}

struct Status {
    var up = false
    var node = ""
    var chain = ""
    var pingMs: Int? = nil
    var title: String { !up ? "🔴" : (pingMs == nil ? "🔴" : (flag(of: node) ?? "🟢")) }
}

func readStatus() -> Status {
    var s = Status()
    guard api("/configs") != nil else { return s }
    s.up = true
    var node = "PROXY"; var chain = ["PROXY"]
    for _ in 0..<5 {
        guard let p = api("/proxies/\(enc(node))"), let next = p["now"] as? String, !next.isEmpty else { break }
        chain.append(next); node = next
    }
    s.node = node; s.chain = chain.joined(separator: " → ")
    if node == "DIRECT" || node == "PROXY" { s.pingMs = 0; return s }
    // No probe of our own: mihomo's groups already measure the node, and an extra probe from here
    // would add load to a flaky server. Read the history instead; red only after 3 failed in a row.
    let h = history(of: node)
    if let last = h.last(where: { $0 > 0 }), !h.suffix(3).allSatisfy({ $0 == 0 }) || h.count < 3 { s.pingMs = last }
    else if h.isEmpty { s.pingMs = 0 }
    return s
}

/// Delays (ms, 0 = failed) of mihomo's recent health checks of a node, oldest first.
func history(of node: String) -> [Int] {
    // Subscription servers live in the provider; a single server is a top-level proxy.
    let p = api("/providers/proxies/sub/\(enc(node))") ?? api("/proxies/\(enc(node))")
    return (p?["history"] as? [[String: Any]])?.compactMap { $0["delay"] as? Int } ?? []
}

/// Live throughput from mihomo's /traffic stream (one JSON line per second, bytes/s) — the same
/// number the web panel shows. Always on while the app runs, so the menu has it the moment it opens.
final class TrafficStream: NSObject, URLSessionDataDelegate {
    var up = 0, down = 0, live = false
    private var buffer = Data()
    private var session: URLSession?

    func start() {
        stop()
        let c = loadControl()
        guard let url = URL(string: "http://\(c.bind)/traffic") else { return }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("Bearer \(c.secret)", forHTTPHeaderField: "Authorization")
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        session?.dataTask(with: req).resume()
    }

    func stop() { session?.invalidateAndCancel(); session = nil; live = false; buffer = Data() }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            up = (j["up"] as? NSNumber)?.intValue ?? 0
            down = (j["down"] as? NSNumber)?.intValue ?? 0
            live = true
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { live = false }
}

func rate(_ bytesPerSec: Int) -> String {
    let v = Double(bytesPerSec)
    return v >= 1_048_576 ? String(format: "%.1f MB/s", v / 1_048_576) : String(format: "%.0f KB/s", v / 1024)
}

/// Public address as seen from outside (through whatever path the system uses, i.e. the VPN when it is on).
func fetchIP() -> String? {
    guard let url = URL(string: "https://api.ipify.org") else { return nil }
    var out: String?
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 5)) { data, resp, _ in
        if let data = data, (resp as? HTTPURLResponse)?.statusCode == 200 {
            out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 6)
    return out
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var status = Status()
    var ip = "—"
    var ipAt = Date.distantPast
    let traffic = TrafficStream()
    var speedItem: NSMenuItem?
    var speedTimer: Timer?
    let menu = NSMenu()

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        item.menu = menu
        item.button?.title = "…"
        traffic.start()
        refresh()
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            if !self.traffic.live { self.traffic.start() }   // mihomo was restarted or not up yet
            self.refresh()
        }
    }

    func refresh() {
        DispatchQueue.global().async {
            let s = readStatus()
            // The address changes only when the server does: look it up at most once a minute.
            let newIP: String? = (s.up && Date().timeIntervalSince(self.ipAt) > 60) ? fetchIP() : nil
            DispatchQueue.main.async {
                self.status = s
                if let v = newIP { self.ip = v; self.ipAt = Date() }
                if !s.up { self.ip = "—" }
                self.item.button?.title = s.title
                self.item.button?.toolTip = s.up ? s.chain : "mihomo не отвечает"
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ t: String, _ action: Selector? = nil) -> NSMenuItem {
            let i = menu.addItem(withTitle: t, action: action, keyEquivalent: "")
            i.target = self
            return i
        }
        let s = status
        if s.up {
            add("Сервер: \(s.node)" + (s.pingMs ?? 0 > 0 ? " · \(s.pingMs!) ms" : (s.pingMs == nil ? " · таймаут" : "")))
            add("IP: \(ip)")
        } else {
            add("VPN выключен или mihomo не отвечает")
        }
        speedItem = menu.addItem(withTitle: speedTitle(), action: nil, keyEquivalent: "")
        // .common mode: a timer in the default mode does not fire while the menu is open.
        speedTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { _ in self.speedItem?.title = self.speedTitle() }
        RunLoop.main.add(t, forMode: .common)
        speedTimer = t
        menu.addItem(.separator())
        if s.up {
            add("Выключить VPN", #selector(vpnOff))
            add("Перезапустить VPN", #selector(vpnRestart))
        } else {
            add("Включить VPN", #selector(vpnOn))
        }
        let panel = add("Открыть веб-панель", loadControl().ui ? #selector(openPanel) : nil)
        if !loadControl().ui { panel.title = "Веб-панель выключена (vpnc configure -a)" }
        menu.addItem(.separator())
        add("Выход", #selector(quit))
    }

    func speedTitle() -> String {
        traffic.live ? "↓ \(rate(traffic.down))   ↑ \(rate(traffic.up))" : "Скорость: —"
    }

    func menuDidClose(_ menu: NSMenu) { speedTimer?.invalidate(); speedTimer = nil }

    /// Shows a failed action in an alert and refreshes the status either way.
    func report(_ ok: Bool, _ what: String, _ detail: String = "") {
        DispatchQueue.main.async {
            if !ok {
                let a = NSAlert(); a.messageText = "vpnc: \(what) не удалось"; a.informativeText = detail
                NSApp.activate(ignoringOtherApps: true); a.runModal()
            }
            self.refresh()
        }
    }

    @objc func vpnOn() { DispatchQueue.global().async { let r = runVpncAdmin(["start"]); self.report(r.0, "включение VPN", r.1) } }
    @objc func vpnOff() { DispatchQueue.global().async { let r = runVpncAdmin(["stop"]); self.report(r.0, "выключение VPN", r.1) } }
    @objc func vpnRestart() { DispatchQueue.global().async { let r = runVpncAdmin(["restart"]); self.report(r.0, "перезапуск VPN", r.1) } }

    @objc func openPanel() {
        if let u = URL(string: "http://\(loadControl().bind)/ui/") { NSWorkspace.shared.open(u) }
    }
    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--once") {
    let s = readStatus()
    print("title=\(s.title) up=\(s.up) node=\(s.node) ping=\(s.pingMs.map(String.init) ?? "timeout")")
    exit(s.up ? 0 : 1)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
