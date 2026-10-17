// Menu-bar status icon for vpnc (macOS). Shows the flag of the country of the server in use,
// a red dot when mihomo is down or the server does not answer. The menu shows server, ping,
// mode, priority server and the live up/down speed (the same stream the web panel uses), and acts:
// pick a server, switch the mode (both through mihomo's API, no sudo: address/secret come from
// /etc/mihomo/control.json, readable by the admin group); the priority server, VPN on/off and the
// rules go through `vpnc` with the macOS administrator prompt.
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

/// PUT/PATCH with a JSON body; true on 2xx.
func apiSend(_ method: String, _ path: String, _ body: [String: Any], timeout: TimeInterval = 5) -> Bool {
    let c = loadControl()
    guard let url = URL(string: "http://\(c.bind)\(path)") else { return false }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    req.setValue("Bearer \(c.secret)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    var ok = false
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { _, resp, _ in
        ok = ((resp as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 1)
    return ok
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
    var mode = ""
    var primary = ""
    var proxyNow = ""                    // what the PROXY group points at (a server, AUTO, FAILOVER, DIRECT)
    var servers: [(name: String, delay: Int)] = []
    var title: String { !up ? "🔴" : (pingMs == nil ? "🔴" : (flag(of: node) ?? "🟢")) }
}

func readStatus() -> Status {
    var s = Status()
    guard let cfg = api("/configs") else { return s }
    s.up = true
    s.mode = (cfg["mode"] as? String) ?? ""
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
    if let pr = api("/proxies/PRIMARY"), let all = pr["all"] as? [String] {
        s.primary = all.first { $0 != "REJECT" } ?? ""
    }
    return s
}

/// Fills the parts of the status only the menu needs: the PROXY selection and the server list.
func readServers(into s: inout Status) {
    s.proxyNow = (api("/proxies/PROXY")?["now"] as? String) ?? ""
    let list = (api("/providers/proxies/sub")?["proxies"] as? [[String: Any]]) ?? []
    s.servers = list.compactMap { p in
        guard let n = p["name"] as? String else { return nil }
        let d = ((p["history"] as? [[String: Any]])?.last?["delay"] as? Int) ?? 0
        return (n, d)
    }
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

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var status = Status()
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
            var s = readStatus()
            if s.up { readServers(into: &s) }
            DispatchQueue.main.async {
                self.status = s
                self.item.button?.title = s.title
                self.item.button?.toolTip = s.up ? s.chain : "mihomo не отвечает"
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult
        func add(_ t: String, _ action: Selector? = nil, to m: NSMenu? = nil, obj: String? = nil, on: Bool = false) -> NSMenuItem {
            let i = (m ?? menu).addItem(withTitle: t, action: action, keyEquivalent: "")
            i.target = self; i.representedObject = obj; i.state = on ? .on : .off
            return i
        }
        func sub(_ t: String) -> NSMenu {
            let i = menu.addItem(withTitle: t, action: nil, keyEquivalent: "")
            let m = NSMenu(); i.submenu = m
            return m
        }
        let s = status
        if !s.up {
            add("VPN выключен или mihomo не отвечает")
            add("Включить VPN", #selector(vpnOn))
        } else {
            add("Сервер: \(s.node)" + (s.pingMs ?? 0 > 0 ? " · \(s.pingMs!) ms" : (s.pingMs == nil ? " · таймаут" : "")))
            let servers = sub("Серверы")
            add("Авто (быстрейший)", #selector(pickServer), to: servers, obj: "AUTO", on: s.proxyNow == "AUTO")
            if !s.primary.isEmpty { add("Приоритетный с возвратом", #selector(pickServer), to: servers, obj: "FAILOVER", on: s.proxyNow == "FAILOVER") }
            servers.addItem(.separator())
            for (n, srv) in s.servers.enumerated() {
                let d = srv.delay > 0 ? "   \(srv.delay) ms" : ""
                add("\(n + 1). \(srv.name)\(d)", #selector(pickServer), to: servers, obj: srv.name, on: s.proxyNow == srv.name)
            }
            let prio = sub("Приоритетный: \(s.primary.isEmpty ? "нет" : s.primary)")
            add("Нет", #selector(setPriority), to: prio, obj: "off", on: s.primary.isEmpty)
            prio.addItem(.separator())
            for srv in s.servers { add(srv.name, #selector(setPriority), to: prio, obj: srv.name, on: s.primary == srv.name) }
            let modes = sub("Режим: \(s.mode)")
            for (m, label) in [("rule", "rule — по правилам"), ("global", "global — всё через VPN"), ("direct", "direct — всё напрямую")] {
                add(label, #selector(pickMode), to: modes, obj: m, on: s.mode == m)
            }
        }
        menu.addItem(.separator())
        speedItem = menu.addItem(withTitle: speedTitle(), action: nil, keyEquivalent: "")
        // .common mode: a timer in the default mode does not fire while the menu is open.
        speedTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { _ in self.speedItem?.title = self.speedTitle() }
        RunLoop.main.add(t, forMode: .common)
        speedTimer = t
        menu.addItem(.separator())
        let rules = sub("Правила")
        add("Вставить из буфера обмена", #selector(rulesFromClipboard), to: rules)
        add("Из файла…", #selector(rulesFromFile), to: rules)
        add("Встроенный набор ru (русское напрямую)", #selector(rulesPreset), to: rules)
        let ui = loadControl().ui
        let iface = sub("Интерфейс: \(ui ? "значок и веб-панель" : "только значок")")
        add("Только значок", #selector(pickUI), to: iface, obj: "menubar", on: !ui)
        add("Значок и веб-панель", #selector(pickUI), to: iface, obj: "both", on: ui)
        add("Только веб-панель (значок исчезнет)", #selector(pickUI), to: iface, obj: "web")
        add("Смена перезапускает VPN на пару секунд", nil, to: iface)
        if ui { add("Открыть панель", #selector(openPanel)) }
        if s.up { add("Выключить VPN", #selector(vpnOff)) }
        menu.addItem(.separator())
        add("Выход", #selector(quit))
    }

    func speedTitle() -> String {
        traffic.live ? "↓ \(rate(traffic.down))   ↑ \(rate(traffic.up))" : "Скорость: —"
    }

    func menuDidClose(_ menu: NSMenu) { speedTimer?.invalidate(); speedTimer = nil }

    /// Tells the result of an action in the menu-bar title for a moment and refreshes the status.
    func report(_ ok: Bool, _ what: String, _ detail: String = "") {
        DispatchQueue.main.async {
            if !ok {
                let a = NSAlert(); a.messageText = "vpnc: \(what) не удалось"; a.informativeText = detail
                NSApp.activate(ignoringOtherApps: true); a.runModal()
            }
            self.refresh()
        }
    }

    @objc func pickServer(_ i: NSMenuItem) {
        guard let name = i.representedObject as? String else { return }
        DispatchQueue.global().async {
            let ok = apiSend("PUT", "/proxies/PROXY", ["name": name])
            self.report(ok, "выбор сервера")
        }
    }
    @objc func pickMode(_ i: NSMenuItem) {
        guard let m = i.representedObject as? String else { return }
        DispatchQueue.global().async { self.report(apiSend("PATCH", "/configs", ["mode": m]), "смена режима") }
    }
    @objc func setPriority(_ i: NSMenuItem) {
        guard let name = i.representedObject as? String else { return }
        DispatchQueue.global().async { let r = runVpncAdmin(["config", name]); self.report(r.0, "приоритетный сервер", r.1) }
    }
    /// menubar/both/web: the panel flag lives in the root config (`vpnc _ui`); "web" then removes the icon itself.
    @objc func pickUI(_ i: NSMenuItem) {
        guard let mode = i.representedObject as? String else { return }
        DispatchQueue.global().async {
            let r = runVpncAdmin(["_ui", mode])
            self.report(r.0, "интерфейс", r.1)
            if r.0 && mode == "web" {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/local/bin/vpnc"); p.arguments = ["menubar", "off"]
                try? p.run()
            }
        }
    }
    @objc func vpnOn() { DispatchQueue.global().async { let r = runVpncAdmin(["start"]); self.report(r.0, "включение VPN", r.1) } }
    @objc func vpnOff() { DispatchQueue.global().async { let r = runVpncAdmin(["stop"]); self.report(r.0, "выключение VPN", r.1) } }

    func importRules(_ source: String) {
        DispatchQueue.global().async {
            var r = runVpncAdmin(["rules", "import", source])
            if r.0 { r = runVpncAdmin(["rules", "apply"]) }
            self.report(r.0, "правила", r.1)
        }
    }
    @objc func rulesPreset() { importRules("ru") }
    @objc func rulesFromFile() {
        let p = NSOpenPanel(); p.canChooseFiles = true; p.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url { importRules(u.path) }
    }
    @objc func rulesFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            report(false, "правила", "Буфер обмена пуст: скопируйте список правил, ссылку или строку vpncr:…"); return
        }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A URL or a vpncr: string is passed as is; anything else is rules text, kept in a temp file.
        if (t.hasPrefix("http://") || t.hasPrefix("https://") || t.hasPrefix("vpncr:")) && !t.contains("\n") { importRules(t); return }
        let f = NSTemporaryDirectory() + "vpnc-rules-\(getpid()).txt"
        do { try text.write(toFile: f, atomically: true, encoding: .utf8) } catch { report(false, "правила", "не записать \(f)"); return }
        importRules(f)
    }

    @objc func openPanel() {
        if let u = URL(string: "http://\(loadControl().bind)/ui/") { NSWorkspace.shared.open(u) }
    }
    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--once") {
    let s = readStatus()
    print("title=\(s.title) up=\(s.up) node=\(s.node) ping=\(s.pingMs.map(String.init) ?? "timeout") mode=\(s.mode) primary=\(s.primary)")
    exit(s.up ? 0 : 1)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
