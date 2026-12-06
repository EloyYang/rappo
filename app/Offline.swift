import Cocoa

// 접속 맥의 오프라인 라포.
// 메인 맥에 닿지 않을 때 '라포 홈'을 누르면, 이 맥의 동기화 폴더(NAS 가 메인 맥과 맞춰 주는 옵시디언 볼트)로
// 이 맥 안에서만(127.0.0.1) 라포 화면을 띄운다. 고친 내용은 그 폴더에 저장되고 NAS 가 메인 맥에 맞춰 준다.
// 정리·AI·맥 명령은 메인 맥이 켜질 때까지 쉰다 (서버의 RAPPO_OFFLINE). 메인 맥에 다시 붙으면 내린다.
enum Offline {
    static var server: Process?
    static let port = 8792
    static var on: Bool {
        get { UserDefaults.standard.bool(forKey: "offlineOn") }
        set { UserDefaults.standard.set(newValue, forKey: "offlineOn") }
    }
    static var vault: String {
        get { UserDefaults.standard.string(forKey: "offlineVault") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "offlineVault") }
    }
    /** 고른 폴더가 옵시디언 볼트인지 (.obsidian 이 있어야) */
    static func isVault(_ p: String) -> Bool {
        !p.isEmpty && FileManager.default.fileExists(atPath: p + "/.obsidian")
    }
    static var ready: Bool { on && isVault(vault) }
    static var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }
}

extension AppDelegate {
    // MARK: 메뉴 (역할 › 오프라인)
    func addOfflineMenu(_ menu: NSMenu) {
        menu.addItem(.separator())
        let t = NSMenuItem(title: "메인 맥이 꺼지면 이 맥의 동기화 폴더로", action: #selector(toggleOffline), keyEquivalent: "")
        t.target = self
        t.state = Offline.on ? .on : .off
        menu.addItem(t)
        let v = Offline.vault
        let shown = v.isEmpty ? "볼트 폴더: 아직 안 골랐어요" : "볼트 폴더: " + (v as NSString).lastPathComponent + (Offline.isVault(v) ? "" : " (볼트가 아니에요)")
        let i = NSMenuItem(title: shown, action: nil, keyEquivalent: "")
        i.isEnabled = false
        i.toolTip = v
        menu.addItem(i)
        let p = NSMenuItem(title: v.isEmpty ? "볼트 폴더 고르기…" : "볼트 폴더 바꾸기…", action: #selector(pickOfflineVault), keyEquivalent: "")
        p.target = self
        menu.addItem(p)
        if Offline.server?.isRunning == true {
            let s = NSMenuItem(title: "지금 오프라인 라포를 띄워 두었어요", action: nil, keyEquivalent: "")
            s.isEnabled = false
            menu.addItem(s)
        }
    }

    @objc func toggleOffline() {
        Offline.on.toggle()
        if Offline.on && !Offline.isVault(Offline.vault) { pickOfflineVault() }
        if !Offline.on { stopOfflineServer() }
        refreshRoleMenu()
    }

    @objc func pickOfflineVault() {
        let o = NSOpenPanel()
        o.canChooseDirectories = true
        o.canChooseFiles = false
        o.allowsMultipleSelection = false
        o.prompt = "이 폴더로"
        o.message = "NAS 가 이 맥에 동기화해 두는 옵시디언 볼트 폴더를 골라 주세요 (안에 .obsidian 이 있는 폴더)"
        if let h = (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/Library/CloudStorage"))?.first(where: { $0.hasPrefix("SynologyDrive") }) {
            o.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/CloudStorage/" + h)
        }
        NSApp.activate(ignoringOtherApps: true)
        guard o.runModal() == .OK, let p = o.url?.path else { refreshRoleMenu(); return }
        guard Offline.isVault(p) else {
            alert("옵시디언 볼트가 아니에요", "고른 폴더 안에 .obsidian 폴더가 없어요. 볼트 맨 위 폴더(예: 옵시디언)를 골라 주세요.\n\n숨김 폴더 .obsidian 이 동기화에서 빠져 있으면 일정·메일도 보이지 않아요.")
            refreshRoleMenu()
            return
        }
        Offline.vault = p
        Offline.on = true
        stopOfflineServer()          // 다른 폴더로 다시 띄우게
        refreshRoleMenu()
    }

    // MARK: 라포 홈 열기 (접속 맥)
    /** 메인 맥에 붙어 있으면 메인 맥 라포, 아니면 (켜 두었으면) 이 맥의 오프라인 라포, 둘 다 아니면 연결 창. */
    func openClientHome(_ hash: String = "") {
        if client?.connected == true, let b = client?.base, let u = URL(string: b + "/" + hash) {
            NSWorkspace.shared.open(u); return
        }
        guard Offline.ready else {
            if Offline.on {
                alert("오프라인 볼트 폴더를 골라 주세요", "메뉴바 라포 › 역할 › 볼트 폴더 고르기… 에서 NAS 가 동기화해 두는 옵시디언 볼트를 골라 주세요.")
            } else { connectMain() }
            return
        }
        // 한 번 더 메인 맥을 찾아보고, 그래도 없으면 오프라인으로
        client?.check { [weak self] in
            guard let self = self else { return }
            if self.client?.connected == true, let b = self.client?.base, let u = URL(string: b + "/" + hash) {
                NSWorkspace.shared.open(u); return
            }
            self.startOfflineServer { ok, why in
                if ok { NSWorkspace.shared.open(URL(string: Offline.url.absoluteString + hash)!) }
                else { self.alert("오프라인 라포를 띄우지 못했어요", why) }
            }
        }
    }

    func startOfflineServer(_ done: @escaping (Bool, String) -> Void) {
        if Offline.server?.isRunning == true { done(true, ""); return }
        let bridge = NSHomeDirectory() + "/Library/Application Support/Rappo/offline-bridge"
        try? FileManager.default.createDirectory(atPath: bridge, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [serverDir + "/server.sh"]
        p.currentDirectoryURL = URL(fileURLWithPath: serverDir)
        var env = ProcessInfo.processInfo.environment
        env.merge(["RAPPO_CONFIG": codeDir + "/config.sh", "RAPPO_STATE": stateDir, "RAPPO_BRIDGE": bridge,
                   "RAPPO_VAULT": Offline.vault, "APP_RAPPO_VAULT": Offline.vault,      // config.sh 의 메인 맥 볼트보다 우선
                   "RAPPO_SERVER_PORT": String(Offline.port), "RAPPO_SERVER_BIND": "127.0.0.1",
                   "RAPPO_OFFLINE": "1", "RAPPO_OFFLINE_USER": client?.user ?? "",
                   "RAPPO_MAC_NAME": ThisMac.name, "RAPPO_MAC_ID": ThisMac.id]) { $1 }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var tail = ""
        let lock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty, let t = String(data: d, encoding: .utf8) else { return }
            lock.lock(); tail = String((tail + t).suffix(800)); lock.unlock()
        }
        p.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in Offline.server = nil; self?.refreshRoleMenu() }
        }
        do { try p.run() } catch { done(false, error.localizedDescription); return }
        Offline.server = p
        // 뜰 때까지 (최대 15초) 기다렸다가 연다
        DispatchQueue.global().async {
            var ok = false
            for _ in 0..<60 {
                if !p.isRunning { break }
                var r = URLRequest(url: URL(string: "http://127.0.0.1:\(Offline.port)/api/where")!)
                r.timeoutInterval = 1
                let s = DispatchSemaphore(value: 0)
                URLSession.shared.dataTask(with: r) { _, resp, _ in
                    if (resp as? HTTPURLResponse)?.statusCode == 200 { ok = true }
                    s.signal()
                }.resume()
                s.wait()
                if ok { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            lock.lock(); let t = tail; lock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.refreshRoleMenu()
                done(ok, ok ? "" : (t.isEmpty ? "서버가 대답하지 않아요" : String(t.suffix(400))))
            }
        }
    }

    func stopOfflineServer() {
        guard let p = Offline.server, p.isRunning else { Offline.server = nil; return }
        p.terminate()
        Offline.server = nil
    }
}
