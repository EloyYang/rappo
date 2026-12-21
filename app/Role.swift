// Rappo — 역할: 메인(정리하는 맥) / 접속(메인 맥에 붙어서 쓰는 맥), 그리고 역할 바꾸기
//
// - 메인은 한 번에 한 대. 메인 맥만 정리(통화·카톡·메일·AI)와 서버(server.py)를 돌린다.
// - 접속 맥은 정리를 돌리지 않고, 노치 '추가'·지금 정리·라포 홈을 메인 맥 서버로 보낸다.
// - 두 맥이 같은 Synology 폴더(코드·state·볼트)를 쓰므로, 이 맥 정보는 state/macs/<id>.json 에 각자 쓴다
//   (한 파일을 두 맥이 같이 고치면 동기화 충돌이 나서 맥마다 따로).
// - 역할 바꾸기(접속 맥에서 '이 맥을 메인으로'):
//     1) 지금 메인에 yield → 그 맥은 하던 정리를 끝내고 정리 설정을 넘겨줄 준비(handover)
//     2) 이 맥이 /api/handover 로 설정을 받아 저장
//     3) release(+이 맥의 로그인 토큰) → 그 맥은 접속 모드로 다시 열림
//     4) 이 맥은 메인으로 다시 열림 (서버 켬)
// 설정: UserDefaults rappoRole(main|client) · macId · clientHosts · clientUser, 토큰은 키체인

import Cocoa
import Security

enum Role: String { case main, client }

// MARK: - 키체인 (접속 토큰)
enum Keychain {
    static let service = "app.rappo.client"
    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ account: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let v = value, !v.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(v.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - 이 맥
enum ThisMac {
    static var id: String {
        let ud = UserDefaults.standard
        if let v = ud.string(forKey: "macId"), !v.isEmpty { return v }
        let v = UUID().uuidString.lowercased()
        ud.set(v, forKey: "macId")
        return v
    }
    static var name: String { Host.current().localizedName ?? "Mac" }
}

// MARK: - 메인 맥과의 연결 (접속 모드)
final class ClientLink {
    weak var app: AppDelegate?
    private(set) var base: String? = nil          // 지금 붙은 메인 주소 http://ip:8790
    private(set) var mainName = ""
    private(set) var mainId = ""
    private(set) var connected = false            // 주소를 찾았고 로그인도 됨
    private(set) var needLogin = false
    private(set) var checking = false
    private(set) var lastSeen = Date()           // 메인 맥을 마지막으로 찾은 때 (자동 넘겨받기 판단)
    var onChange: (() -> Void)?
    var onOffer: (() -> Void)?          // 메인 맥이 이 맥을 새 메인으로 골랐을 때
    private var timer: Timer?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()

    init(app: AppDelegate) { self.app = app }

    var token: String? { Keychain.get("token") }
    var user: String { UserDefaults.standard.string(forKey: "clientUser") ?? "" }

    func start() {
        check()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.check() }
    }
    func stop() { timer?.invalidate(); timer = nil }
    /** 잠에서 깼을 때: 깨자마자는 메인을 아직 못 찾았고 공유 폴더도 덜 받았으니, 10분은 거기서부터 다시 센다. */
    func woke() { lastSeen = Date() }

    // 붙어 볼 주소들: 내가 넣은 주소 + 공유 폴더에 다른 맥들이 적어 둔 주소 (집 와이파이 · Tailscale)
    func candidates() -> [String] {
        var out: [String] = UserDefaults.standard.stringArray(forKey: "clientHosts") ?? []
        for m in app?.knownMacs() ?? [] where (m["id"] as? String) != ThisMac.id {
            for k in ["lan", "ts"] { if let a = m[k] as? String, !a.isEmpty { out.append("http://\(a):8790") } }
        }
        var seen = Set<String>()
        return out.map { ClientLink.normalize($0) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    static func normalize(_ a: String) -> String {
        var t = a.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        if !t.hasPrefix("http://") && !t.hasPrefix("https://") { t = "http://" + t }
        while t.hasSuffix("/") { t.removeLast() }
        if let u = URL(string: t), u.port == nil, let h = u.host { t = "\(u.scheme ?? "http")://\(h):8790" }
        return t
    }
    func remember(_ addr: String) {
        let a = ClientLink.normalize(addr)
        guard !a.isEmpty else { return }
        var hs = UserDefaults.standard.stringArray(forKey: "clientHosts") ?? []
        hs.removeAll { $0 == a }
        hs.insert(a, at: 0)
        UserDefaults.standard.set(Array(hs.prefix(6)), forKey: "clientHosts")
    }

    // 메인 찾기 → 로그인 확인
    func check(_ done: (() -> Void)? = nil) {
        guard !checking else { done?(); return }
        checking = true
        let list = candidates()
        guard !list.isEmpty else { finish(nil, "", "", false); done?(); return }
        // 지금 주소를 먼저, 나머지는 동시에
        let ordered = (base.map { [$0] } ?? []) + list.filter { $0 != base }
        var found: (String, String, String)? = nil
        let g = DispatchGroup()
        let lock = NSLock()
        for a in ordered {
            guard let u = URL(string: a + "/api/where") else { continue }
            g.enter()
            var r = URLRequest(url: u); r.timeoutInterval = 3
            session.dataTask(with: r) { d, resp, _ in
                defer { g.leave() }
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let d = d,
                      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
                let id = j["macId"] as? String ?? ""
                if !id.isEmpty && id == ThisMac.id { return }          // 나 자신
                lock.lock()
                if found == nil || a == ordered.first { found = (a, j["mac"] as? String ?? "", id) }
                lock.unlock()
            }.resume()
        }
        g.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            guard let f = found else { self.finish(nil, "", "", false); done?(); return }
            guard self.token != nil else { self.finish(f.0, f.1, f.2, false, needLogin: true); done?(); return }
            self.call("GET", "/api/me", base: f.0) { j, _ in
                let ok = (j?["ok"] as? Bool) == true
                self.finish(f.0, f.1, f.2, ok, needLogin: !ok)
                if ok && (j?["offer"] as? Bool) == true { self.onOffer?() }
                done?()
            }
        }
    }
    private func finish(_ b: String?, _ name: String, _ id: String, _ ok: Bool, needLogin: Bool = false) {
        checking = false
        base = b; mainName = name; mainId = id; connected = ok; self.needLogin = needLogin
        if let b = b { remember(b); lastSeen = Date() }
        onChange?()
    }

    // 로그인: 메인 맥 라포 웹의 아이디·비밀번호 → 세션(토큰)을 키체인에
    func login(_ addr: String, _ id: String, _ pw: String, _ done: @escaping (String?) -> Void) {
        let a = ClientLink.normalize(addr)
        guard let u = URL(string: a + "/api/login") else { done("주소가 맞지 않아요"); return }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("1", forHTTPHeaderField: "X-Rappo")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["id": id, "pw": pw, "keep": true])
        session.dataTask(with: r) { [weak self] d, resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let h = resp as? HTTPURLResponse else { done("메인 맥에 닿지 않아요 — 주소와 와이파이(또는 Tailscale)를 확인해 주세요" + (err.map { "\n(\($0.localizedDescription))" } ?? "")); return }
                if h.statusCode != 200 {
                    let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    done(j?["error"] as? String ?? "로그인하지 못했어요 (\(h.statusCode))"); return
                }
                let ck = (h.value(forHTTPHeaderField: "Set-Cookie") ?? "")
                guard let m = ck.range(of: "rappo_session=([^;]+)", options: .regularExpression) else { done("로그인 응답에 세션이 없어요"); return }
                let tok = String(ck[m].dropFirst("rappo_session=".count))
                Keychain.set("token", tok)
                UserDefaults.standard.set(id, forKey: "clientUser")
                self.remember(a)
                self.base = a
                self.check { done(nil) }
            }
        }.resume()
    }
    func logout() { Keychain.set("token", nil); connected = false; needLogin = true; onChange?() }

    // API 부르기 (Bearer). done 은 메인 스레드에서 (json, 오류 문구)
    func call(_ method: String, _ path: String, body: [String: Any]? = nil, base b: String? = nil, timeout: TimeInterval = 10,
              _ done: @escaping ([String: Any]?, String?) -> Void) {
        guard let root = b ?? base, let u = URL(string: root + path) else { done(nil, "메인 맥에 연결돼 있지 않아요"); return }
        var r = URLRequest(url: u)
        r.httpMethod = method
        r.timeoutInterval = timeout
        if let t = token { r.setValue("Bearer " + t, forHTTPHeaderField: "Authorization") }
        r.setValue("1", forHTTPHeaderField: "X-Rappo")
        // 이 맥이 누구인지 (메인 맥이 '지금 붙어 있는 접속 맥' 목록을 만들고, 새 메인으로 고를 때 씀)
        r.setValue(ThisMac.id, forHTTPHeaderField: "X-Rappo-Mac-Id")
        r.setValue(ThisMac.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "", forHTTPHeaderField: "X-Rappo-Mac-Name")
        if let body = body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        session.dataTask(with: r) { d, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                if code == 0 { done(nil, "메인 맥에 닿지 않아요" + (err.map { " (\($0.localizedDescription))" } ?? "")); return }
                if code == 401 { done(j, "메인 맥에 다시 로그인해 주세요 (메뉴바 라포 › 역할 › 메인 맥에 로그인…)"); return }
                if code >= 400 { done(j, j?["error"] as? String ?? "메인 맥이 거절했어요 (\(code))"); return }
                done(j ?? [:], nil)
            }
        }.resume()
    }
}

// MARK: - 앱: 역할
extension AppDelegate {
    var role: Role { Role(rawValue: UserDefaults.standard.string(forKey: "rappoRole") ?? "") ?? .main }
    var isClient: Bool { role == .client }

    // 공유 폴더 state/macs — 맥마다 한 파일
    var macsDir: String { stateDir + "/macs" }
    var mainSettingsPath: String { stateDir + "/main-settings.json" }
    func knownMacs() -> [[String: Any]] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: macsDir) else { return [] }
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { n in
            guard let d = fm.contents(atPath: macsDir + "/" + n), d.count < 8192 else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
    }
    func publishMac() {
        let lan = AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }) ?? ""
        var j: [String: Any] = ["id": ThisMac.id, "name": ThisMac.name, "role": role.rawValue, "lan": lan,
                                "ts": AppDelegate.tailscaleAddress() ?? "", "at": Date().timeIntervalSince1970]
        // 원래 메인이 꺼져 자동으로 맡은 메인이면: 누구 대신인지, 돌아오면 돌려줄지
        if role == .main, let f = UserDefaults.standard.string(forKey: "autoFrom") {
            j["autoFrom"] = f
            j["giveBack"] = AppDelegate.pref("autoGiveBack")
        } else if role == .main, let o = Failover.standIn(macs: knownMacs(), me: ThisMac.id) {
            // 이 맥이 꺼진 사이 대신 맡았던 맥이 아직 메인으로 적혀 있음 (그 맥은 꺼져 있음) — 그 맥이 다시 켜지면
            // '내가 대신 맡았다'고 보고 접속으로 내려가게 적어 둔다. 돌려주지 않음 (이 맥이 원래 메인)
            j["autoFrom"] = o
            j["giveBack"] = false
        }
        if role == .main, let t = sleptOnPurposeAt {
            j["asleep"] = true                     // 일부러 재움: 다른 맥이 '꺼졌다'고 대신 맡지 않게 (Failover)
            j["sleptAt"] = t.timeIntervalSince1970
        }
        try? FileManager.default.createDirectory(atPath: macsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted]) {
            let p = macsDir + "/\(ThisMac.id).json"
            FileManager.default.createFile(atPath: p + ".tmp", contents: d, attributes: [.posixPermissions: 0o600])
            _ = rename(p + ".tmp", p)
        }
    }
    // 다른 맥도 메인이라고 적혀 있으면 (최근 20분 안) 그 맥 이름
    func otherMain() -> String? {
        let now = Date().timeIntervalSince1970
        return knownMacs().first { ($0["id"] as? String) != ThisMac.id && ($0["role"] as? String) == "main" && now - (($0["at"] as? Double) ?? 0) < 1200 }
            .map { $0["name"] as? String ?? "다른 맥" }
    }

    // 정리 설정 (메인이 바뀔 때 넘겨줌): 녹음·볼트·카톡·AI·정리 시간 등. 단축키·노치·잠자기 막기 같은 그 맥만의 것은 빼고
    static var handoverKeys: [String] {
        Array(Set(Settings.keys).union(AppDelegate.intKeys.keys).union(["kakaoOn", "summary", "busyCheck"])).sorted()
    }
    func exportSettings() -> [String: Any] {
        let ud = UserDefaults.standard
        var out: [String: Any] = [:]
        for k in AppDelegate.handoverKeys { if let v = ud.object(forKey: k), JSONSerialization.isValidJSONObject([v]) { out[k] = v } }
        return ["settings": out, "home": NSHomeDirectory(), "from": ThisMac.name, "at": Date().timeIntervalSince1970]
    }
    func saveMainSettings() {
        guard role == .main, let d = try? JSONSerialization.data(withJSONObject: exportSettings(), options: [.prettyPrinted]) else { return }
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: mainSettingsPath + ".tmp", contents: d, attributes: [.posixPermissions: 0o600])
        _ = rename(mainSettingsPath + ".tmp", mainSettingsPath)
    }
    // 받은 설정 저장. 다른 맥의 홈 폴더 경로는 이 맥 것으로 바꾼다
    func importSettings(_ h: [String: Any]) {
        guard let st = h["settings"] as? [String: Any] else { return }
        let home = h["home"] as? String ?? "", mine = NSHomeDirectory()
        let ud = UserDefaults.standard
        for k in AppDelegate.handoverKeys {
            guard let v = st[k] else { continue }
            // AI 모델은 맥마다 메모리가 달라서: 이 맥 메모리로 못 돌리는 모델(예: 9B 를 8GB 맥에서)이면 이 맥 설정을 그대로 둔다
            if k == "aiModel", let m = v as? String,
               let need = SetupWindow.models.first(where: { $0.id == m })?.ram, need > SetupWindow.ramGB { continue }
            if var s = v as? String {
                if !home.isEmpty && home != mine && s.hasPrefix(home + "/") { s = mine + s.dropFirst(home.count) }
                ud.set(s, forKey: k)
            } else { ud.set(v, forKey: k) }
        }
    }

    // 역할을 바꾸고 앱을 다시 연다 (시작할 때 역할에 맞게 켠다 — 반쯤 바뀐 상태가 남지 않게)
    func switchRole(_ r: Role, autoFrom: [String: String]? = nil) {
        UserDefaults.standard.set(r.rawValue, forKey: "rappoRole")
        for k in ["mainAwayEnd", "standInExpired"] { UserDefaults.standard.removeObject(forKey: k) }
        if r == .main { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "mainAliveAt") }
        else { UserDefaults.standard.removeObject(forKey: "mainAliveAt") }
        // 자동으로 맡을 때만 '누구 대신'을 남긴다. 손으로 바꾸거나 접속으로 가면 지운다
        if let f = autoFrom, r == .main {
            UserDefaults.standard.set(f["id"], forKey: "autoFrom")
            UserDefaults.standard.set(f["name"], forKey: "autoFromName")
            UserDefaults.standard.removeObject(forKey: "mainChosenAt")
        } else {
            // 직접(돌려받기·손으로) 메인이 될 때: 대신 맡았던 맥의 기록이 아직 안 바뀌었어도 다시 내려오지 않게
            if r == .main { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "mainChosenAt") }
            else { UserDefaults.standard.removeObject(forKey: "mainChosenAt") }
            UserDefaults.standard.removeObject(forKey: "autoFrom")
            UserDefaults.standard.removeObject(forKey: "autoFromName")
        }
        if r == .main {
            UserDefaults.standard.set(true, forKey: "serverOn")
            // 예전 'AI·보기만' 표시를 지운다 (남아 있으면 다시 접속 맥으로 돌아감)
            let cfg = codeDir + "/config.sh"
            if let t = try? String(contentsOfFile: cfg, encoding: .utf8), t.contains("RAPPO_ROLE") {
                let kept = t.components(separatedBy: "\n").filter { !$0.contains("RAPPO_ROLE") }.joined(separator: "\n")
                try? kept.write(toFile: cfg, atomically: true, encoding: .utf8)
            }
        }
        publishMac()
        relaunch()
    }
    func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 완전히 꺼진 뒤에 연다 (서버를 내리느라 몇 초 걸림 — 꺼지는 중에 열면 다시 켜지지 않는다). 30초까지 기다리고, 안 열리면 세 번까지
        p.arguments = ["-c", "n=0; while /bin/kill -0 $1 2>/dev/null && [ $n -lt 60 ]; do sleep 0.5; n=$((n+1)); done; for i in 1 2 3; do sleep 1; /usr/bin/open \"$0\" && exit 0; done",
                       Bundle.main.bundlePath, "\(ProcessInfo.processInfo.processIdentifier)"]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: 접속 모드로 시작
    func startClient() {
        if notch == nil { notch = NotchController(app: self) }
        notch?.apply()
        registerHotkey()
        setAwake(UserDefaults.standard.bool(forKey: "keepAwake"))
        client = ClientLink(app: self)
        client?.onChange = { [weak self] in
            if self?.client?.connected == true { self?.stopOfflineServer() }     // 메인 맥이 돌아오면 오프라인 라포는 내린다
            self?.refreshRoleMenu(); self?.updateStatus(); self?.writeClientStatus()
        }
        client?.onOffer = { [weak self] in self?.acceptOffer() }
        client?.start()
        publishMac()
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.publishMac() }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.autoRoleTick() }
        // 잠에서 깨면 10분을 다시 센다 (깨자마자 메인을 못 찾았다고 넘겨받지 않게)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.client?.woke() }
        refreshRoleMenu()
        updateStatus()
        // 처음이면 로그인 창
        if client?.token == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self = self, self.client?.connected != true else { return }
                self.connectMain()
            }
        }
    }
    // 접속 상태를 파일로도 (문제 볼 때): ~/Library/Application Support/Rappo/bridge/client-status.json
    func writeClientStatus() {
        let j: [String: Any] = ["at": Date().timeIntervalSince1970, "status": clientStatus, "base": client?.base ?? "",
                                "main": client?.mainName ?? "", "connected": client?.connected == true, "needLogin": client?.needLogin == true]
        try? FileManager.default.createDirectory(atPath: bridgeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted]) {
            FileManager.default.createFile(atPath: bridgeDir + "/client-status.json", contents: d, attributes: [.posixPermissions: 0o600])
        }
    }
    var clientStatus: String {
        guard let c = client else { return "● 접속" }
        if c.checking && c.base == nil { return "● 접속 · 메인 맥을 찾는 중…" }
        if c.connected { return "● 접속 · \(c.mainName.isEmpty ? "메인 맥" : c.mainName)에 연결됨" }
        if c.needLogin { return "⚠️ 접속 · 메인 맥에 로그인해 주세요" }
        return "⚠️ 접속 · 메인 맥을 못 찾았어요"
    }

    // MARK: 메뉴 (역할)
    func buildRoleMenu() {
        roleMenuItem.image = AppDelegate.symbol("arrow.left.arrow.right")
        roleMenuItem.submenu = roleMenu
        roleMenu.removeAllItems()
        roleMenu.autoenablesItems = false
        refreshRoleMenu()
    }
    func refreshRoleMenu() {
        roleMenu.removeAllItems()
        func item(_ t: String, _ sel: Selector?, _ icon: String? = nil, enabled: Bool = true) {
            let m = NSMenuItem(title: t, action: sel, keyEquivalent: "")
            m.target = self
            m.isEnabled = enabled && sel != nil
            if let i = icon { m.image = AppDelegate.symbol(i) }
            roleMenu.addItem(m)
        }
        if isClient {
            roleMenuItem.title = "역할: 접속"
            item(clientStatus.replacingOccurrences(of: "● 접속 · ", with: "").replacingOccurrences(of: "⚠️ 접속 · ", with: ""), nil, enabled: false)
            if let b = client?.base { item(b.replacingOccurrences(of: "http://", with: ""), nil, enabled: false) }
            roleMenu.addItem(.separator())
            item(client?.token == nil ? "메인 맥에 로그인…" : "메인 맥 다시 연결…", #selector(connectMain), "person.crop.circle")
            item("이 맥을 메인으로…", #selector(becomeMain), "star")
            roleMenu.addItem(.separator())
            item("메인 맥이 꺼지면 이 맥이 넘겨받기", #selector(toggleAutoTakeover))
            roleMenu.items.last?.state = AppDelegate.pref("autoTakeover") ? .on : .off
            item("원래 메인이 돌아오면 다시 돌려주기", #selector(toggleAutoGiveBack))
            roleMenu.items.last?.state = AppDelegate.pref("autoGiveBack") ? .on : .off
            addOfflineMenu(roleMenu)
        } else {
            roleMenuItem.title = "역할: 메인"
            if let o = otherMain() { item("⚠️ \(o)도 메인으로 돌고 있어요", nil, enabled: false) }
            else { item("이 맥이 정리하고 있어요", nil, enabled: false) }
            if let n = UserDefaults.standard.string(forKey: "autoFromName") {
                item("\(n)이 꺼져 있어 대신 맡았어요" + (AppDelegate.pref("autoGiveBack") ? " · 돌아오면 돌려줘요" : ""), nil, enabled: false)
            }
            roleMenu.addItem(.separator())
            item("이 맥을 접속 모드로…", #selector(becomeClient), "laptopcomputer")
        }
    }

    // MARK: 로그인 창
    @objc func connectMain() {
        let a = NSAlert()
        a.messageText = "메인 맥에 연결"
        a.informativeText = "메인 맥의 라포 주소와, 라포 웹에 로그인하는 아이디·비밀번호를 넣어 주세요.\n주소는 메인 맥 메뉴바 라포 › 다른 기기 접속 에 있어요 (집 192.168.… · 밖 100.…)."
        let box = NSStackView(); box.orientation = .vertical; box.alignment = .leading; box.spacing = 8
        let addr = NSTextField(string: client?.base?.replacingOccurrences(of: "http://", with: "") ?? (client?.candidates().first?.replacingOccurrences(of: "http://", with: "") ?? ""))
        addr.placeholderString = "192.168.0.10:8790"
        let uid = NSTextField(string: client?.user ?? ""); uid.placeholderString = "아이디"
        let pw = NSSecureTextField(string: ""); pw.placeholderString = "비밀번호"
        for f in [addr, uid, pw] { f.widthAnchor.constraint(equalToConstant: 300).isActive = true; box.addArrangedSubview(f) }
        box.frame = NSRect(x: 0, y: 0, width: 300, height: 90)
        a.accessoryView = box
        a.addButton(withTitle: "연결")
        a.addButton(withTitle: "취소")
        a.window.initialFirstResponder = addr.stringValue.isEmpty ? addr : (uid.stringValue.isEmpty ? uid : pw)
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        statusLine.title = "● 접속 · 로그인하는 중…"
        client?.login(addr.stringValue, uid.stringValue.trimmingCharacters(in: .whitespaces), pw.stringValue) { [weak self] err in
            guard let self = self else { return }
            if let e = err { self.alert("메인 맥에 연결하지 못했어요", e); self.updateStatus(); return }
            self.notify("메인 맥에 연결했어요", self.clientStatus.replacingOccurrences(of: "● 접속 · ", with: ""), header: "Rappo 접속")
            self.refreshRoleMenu(); self.updateStatus()
        }
    }

    // MARK: 이 맥을 메인으로 (접속 → 메인)
    @objc func becomeMain() {
        guard isClient, let c = client else { return }
        var warn: [String] = []
        if s.kakaoOn && !hasFullDiskAccess { warn.append("• 카톡을 읽으려면 이 맥에도 '전체 디스크 접근 권한'을 Rappo 에 허용해야 해요 (바꾼 뒤 설정 › 권한).") }
        if !FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.venvs/mlx-llm/bin/python") && !FileManager.default.fileExists(atPath: "/usr/local/bin/ollama") && !FileManager.default.fileExists(atPath: "/opt/homebrew/bin/ollama") {
            warn.append("• 이 맥에 로컬 AI 모델(MLX·Ollama)이 없어 보여요. 요약·할 일 찾기는 모델을 설치한 뒤에 돼요.")
        }
        let extra = warn.isEmpty ? "" : "\n\n" + warn.joined(separator: "\n")
        c.check { [weak self] in
            guard let self = self else { return }
            if c.connected, let b = c.base {
                let a = NSAlert()
                a.messageText = "이 맥을 메인으로 바꿀까요?"
                a.informativeText = "\(c.mainName.isEmpty ? "지금 메인 맥" : c.mainName)이 하던 정리를 마치면, 정리 설정을 넘겨받고 이 맥이 메인이 돼요. 그 맥은 자동으로 이 맥에 접속해요.\n정리 중이면 끝날 때까지 몇 분 걸릴 수 있어요." + extra
                a.addButton(withTitle: "메인으로 바꾸기"); a.addButton(withTitle: "취소")
                NSApp.activate(ignoringOtherApps: true)
                guard a.runModal() == .alertFirstButtonReturn, !self.takingOver else { return }
                self.takingOver = true
                self.takeOver(from: b)
            } else {
                let a = NSAlert()
                a.messageText = "메인 맥과 연결되지 않아요"
                a.informativeText = "지금 메인 맥이 꺼져 있거나 연결이 안 돼요. 다른 맥이 메인으로 돌고 있지 않은지 확인하셨나요? 두 맥이 함께 메인이면 노트·할 일이 겹칠 수 있어요.\n\n정리 설정은 공유 폴더에 마지막으로 저장된 것을 써요." + extra
                a.addButton(withTitle: "그래도 메인으로"); a.addButton(withTitle: "취소")
                NSApp.activate(ignoringOtherApps: true)
                guard a.runModal() == .alertFirstButtonReturn else { return }
                if let d = FileManager.default.contents(atPath: self.mainSettingsPath),
                   let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { self.importSettings(h) }
                self.switchRole(.main)
            }
        }
    }
    private func takeOver(from b: String) {
        guard let c = client else { return }
        let lan = AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }) ?? ""
        let to: [String: Any] = ["id": ThisMac.id, "name": ThisMac.name, "lan": lan, "ts": AppDelegate.tailscaleAddress() ?? ""]
        statusLine.title = "⏳ 메인 넘겨받는 중…"
        c.call("POST", "/api/mac", body: ["op": "yield", "to": to], base: b, timeout: 15) { [weak self] j, err in
            guard let self = self else { return }
            if let e = err ?? ((j?["ok"] as? Bool) == false ? (j?["msg"] as? String ?? "거절됐어요") : nil) {
                self.takingOver = false
                self.alert("메인을 넘겨받지 못했어요", e); self.updateStatus(); return
            }
            self.waitHandover(b, started: Date())
        }
    }
    private func waitHandover(_ b: String, started: Date) {
        guard let c = client else { return }
        c.call("GET", "/api/handover", base: b) { [weak self] j, err in
            guard let self = self else { return }
            let h = j?["handover"] as? [String: Any] ?? [:]
            if (h["ready"] as? Bool) == true {
                self.importSettings(h)
                self.statusLine.title = "⏳ 메인으로 바꾸는 중…"
                c.call("POST", "/api/mac", body: ["op": "release", "token": c.token ?? ""], base: b, timeout: 15) { [weak self] _, _ in
                    // 응답이 없어도 (그 맥이 바로 다시 열리며 서버가 내려감) 메인으로 — 그 맥은 release 를 받았거나, 못 받았으면 아직 넘겨주기 상태라 정리를 안 함
                    self?.switchRole(.main)
                }
                return
            }
            if Date().timeIntervalSince(started) > 3600 {
                self.takingOver = false
                // 메인 맥에 '그만둠'을 알려, 그 맥이 넘겨주기 상태로 정리를 멈춘 채 남지 않게
                c.call("POST", "/api/mac", body: ["op": "cancelYield"], base: b, timeout: 15) { _, _ in }
                self.alert("메인을 넘겨받지 못했어요", "60분을 기다려도 지금 메인 맥이 정리를 끝내지 않았어요. 그 맥은 그대로 메인이에요. 잠시 뒤 다시 해 주세요." + (err.map { "\n(\($0))" } ?? ""))
                self.updateStatus(); return
            }
            let st = j?["state"] as? String ?? ""
            let mins = Int(Date().timeIntervalSince(started) / 60)
            self.statusLine.title = st == "running" ? "⏳ 메인 맥이 정리를 마치는 중… (끝나면 넘겨받아요 · \(mins)분)" : "⏳ 메인 넘겨받는 중…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.waitHandover(b, started: started) }
        }
    }

    // MARK: 이 맥을 접속 모드로 (메인 → 접속) — 지금 붙어 있는 접속 맥 중 하나를 새 메인으로 고를 수 있다
    // 서버가 접속 맥들의 /api/me (30초마다) 를 bridge/clients.json 에 적어 둔다
    func connectedClients() -> [[String: Any]] {
        guard let d = FileManager.default.contents(atPath: bridgeDir + "/clients.json"),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = j["clients"] as? [[String: Any]] else { return [] }
        let now = Date().timeIntervalSince1970
        return list.filter { now - (($0["at"] as? Double) ?? 0) < 90 && ($0["id"] as? String) != ThisMac.id }
            .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }
    static func netLabel(_ ip: String) -> String {
        if ip.hasPrefix("100.") { return "Tailscale" }
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") || ip.hasPrefix("fe80") || ip.hasPrefix("fd") { return "같은 와이파이" }
        return "다른 망"
    }
    @objc func becomeClient() {
        let clients = connectedClients()
        let a = NSAlert()
        a.messageText = "이 맥을 접속 모드로 바꿀까요?"
        var pop: NSPopUpButton? = nil
        if clients.isEmpty {
            a.informativeText = "이 맥은 통화·카톡·메일 정리와 서버를 멈추고, 다른 메인 맥에 접속해서 써요.\n지금 이 맥에 접속해 있는 다른 맥이 없어요. 바꾸면 다른 맥에서 '이 맥을 메인으로'를 누를 때까지 정리가 멈춰요."
        } else {
            a.informativeText = "이 맥은 정리와 서버를 멈추고 접속 맥이 돼요. 지금 접속해 있는 맥 중 하나를 새 메인으로 고르면, 그 맥이 정리 설정을 넘겨받아 바로 메인이 돼요 (30초쯤 걸려요)."
            let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
            p.autoenablesItems = false
            for c in clients {
                let ip = c["ip"] as? String ?? ""
                let admin = (c["admin"] as? Bool) == true
                p.addItem(withTitle: "\(c["name"] as? String ?? "맥") — \(AppDelegate.netLabel(ip)) \(ip)" + (admin ? "" : " (관리자 계정 아님)"))
                p.lastItem?.representedObject = c
                p.lastItem?.isEnabled = admin
            }
            p.menu?.addItem(.separator())
            p.addItem(withTitle: "새 메인 없이 접속 모드로만 (정리 멈춤)")
            if let i = p.itemArray.firstIndex(where: { $0.isEnabled && $0.representedObject != nil }) { p.selectItem(at: i) }
            else { p.selectItem(at: p.numberOfItems - 1) }
            a.accessoryView = p
            pop = p
        }
        a.addButton(withTitle: "접속 모드로"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard running == nil else { alert("지금 정리 중이에요", "정리가 끝난 뒤 다시 해 주세요."); return }
        saveMainSettings()
        if let c = pop?.selectedItem?.representedObject as? [String: Any], let id = c["id"] as? String {
            sendOffer(id: id, name: c["name"] as? String ?? "다른 맥")
        } else {
            switchRole(.client)
        }
    }
    // 고른 접속 맥이 다음 확인(30초 안)에 받아 가서 '넘겨받기'를 시작한다 → handleYield · handleRelease 로 이어짐
    func sendOffer(id: String, name: String) {
        let at = Date().timeIntervalSince1970
        offerTo = ["id": id, "name": name, "at": at]
        statusLine.title = "⏳ \(name)이(가) 메인을 받아 가기를 기다리는 중…"
        writeStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 150) { [weak self] in
            guard let self = self, let o = self.offerTo, (o["at"] as? Double) == at, self.yieldingTo == nil, self.role == .main else { return }
            self.offerTo = nil; self.updateStatus(); self.writeStatus()
            self.alert("\(name)이(가) 응답하지 않아요", "그 맥에서 Rappo 가 켜져 있고 이 맥에 연결돼 있는지 확인해 주세요. 이 맥은 그대로 메인이에요.")
        }
    }

    // MARK: 접속 맥 쪽 — 메인 맥이 이 맥을 새 메인으로 골랐을 때
    func acceptOffer() {
        guard isClient, let b = client?.base, !takingOver else { return }
        takingOver = true
        notify("이 맥이 메인이 돼요", "\(client?.mainName ?? "메인 맥")에서 이 맥을 새 메인으로 골랐어요. 정리 설정을 넘겨받는 중…", header: "Rappo 역할")
        takeOver(from: b)
    }

    // MARK: 메인 쪽 — 다른 맥이 넘겨받으려 할 때 (server.py → 브리지 명령 yield · release)
    func handleYield(_ to: [String: Any]) -> String {
        guard role == .main else { return "이 맥은 메인이 아니에요" }
        yieldingTo = to
        yieldSince = Date()
        offerTo = nil
        handover = nil
        checkYield()
        return running != nil ? "지금 정리를 마치면 넘겨줄게요" : "넘겨줄 준비를 했어요"
    }
    func checkYield() {
        guard let to = yieldingTo else { return }
        if running != nil {
            // 넘겨받는 맥은 60분까지 기다린다 — 그보다 오래 걸리면 넘겨주기를 그만두고 계속 메인으로 (정리가 막히지 않게)
            if let t = yieldSince, Date().timeIntervalSince(t) > 65 * 60 { _ = cancelYield("정리가 너무 오래 걸려 넘겨주기를 그만뒀어요"); return }
            statusLine.title = "⏳ \(to["name"] as? String ?? "다른 맥")에 메인을 넘겨주려고 정리를 마치는 중…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.checkYield() }
            return
        }
        var h = exportSettings(); h["ready"] = true
        handover = h
        saveMainSettings()
        statusLine.title = "⏳ \(to["name"] as? String ?? "다른 맥")에 메인을 넘겨주는 중…"
        writeStatus()
        // 넘겨받는 맥이 10분 안에 release 를 안 보내면 (그 맥이 꺼지는 등) 원래대로
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self = self, self.yieldingTo != nil, self.role == .main else { return }
            _ = self.cancelYield("넘겨받는 맥이 10분 동안 오지 않았어요")
        }
    }
    // 넘겨주기 그만두기: 다시 평소 메인으로 (미뤄 둔 정리도 다시 돈다)
    func cancelYield(_ why: String) -> String {
        guard let to = yieldingTo else { return "넘겨주는 중이 아니었어요" }
        yieldingTo = nil; yieldSince = nil; handover = nil
        updateStatus(); writeStatus()
        notify("메인을 그대로 맡아요", "\(to["name"] as? String ?? "다른 맥")에 넘겨주기를 그만뒀어요 — \(why)", header: "Rappo 역할")
        return "넘겨주기를 그만뒀어요"
    }
    func handleRelease(_ token: String) -> String {
        guard role == .main, let to = yieldingTo else { return "넘겨주는 중이 아니에요" }
        if !token.isEmpty { Keychain.set("token", token) }
        let tmp = ClientLink(app: self)
        for k in ["ts", "lan"] { if let a = to[k] as? String, !a.isEmpty { tmp.remember(a) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.switchRole(.client) }
        return "접속 모드로 바꿔요"
    }
}

// MARK: - 자동 넘겨받기 · 돌려주기
// - 접속 맥: 메인 맥이 10분 넘게 안 닿고, 공유 폴더의 메인 신호(1분마다)도 10분 넘게 멈췄고, 이 맥이 메인 맥과 같은 집 네트워크에
//   있으면 → 이 맥이 메인을 맡는다 (마지막으로 저장된 정리 설정으로). 접속 맥이 여러 대면 정해진 순서대로 2분씩 늦게 (한 대만).
// - 원래 메인이 다시 켜지면: 다른 맥이 '나 대신' 메인이면 접속으로 시작하고, 그 맥이 돌려주기를 켜 두었으면
//   평소 역할 바꾸기(그 맥이 정리를 마친 뒤 넘겨줌)로 메인을 다시 맡는다.
extension AppDelegate {
    static func pref(_ k: String) -> Bool { UserDefaults.standard.object(forKey: k) == nil ? true : UserDefaults.standard.bool(forKey: k) }

    @objc func toggleAutoTakeover() { UserDefaults.standard.set(!AppDelegate.pref("autoTakeover"), forKey: "autoTakeover"); refreshRoleMenu() }
    @objc func toggleAutoGiveBack() { UserDefaults.standard.set(!AppDelegate.pref("autoGiveBack"), forKey: "autoGiveBack"); refreshRoleMenu(); publishMac() }

    /** 다른 맥이 '이 맥 대신' 메인으로 돌고 있으면 그 맥 정보 (신호가 5분 안). */
    func replacedBy() -> [String: Any]? {
        Failover.replacedBy(macs: knownMacs(), me: ThisMac.id, now: Date().timeIntervalSince1970,
                            chosenAt: UserDefaults.standard.double(forKey: "mainChosenAt"),
                            awayEnd: UserDefaults.standard.double(forKey: "mainAwayEnd"),
                            myAutoFrom: UserDefaults.standard.string(forKey: "autoFrom"))
    }

    /** 메인 맥: 꺼진 사이 다른 맥이 대신 맡았으면 접속으로 (시작할 때·1분마다). true 면 접속으로 바꿈. */
    @discardableResult
    func stepDownIfReplaced(atLaunch: Bool) -> Bool {
        guard !isClient else { return false }
        let ud = UserDefaults.standard, now = Date().timeIntervalSince1970
        if Failover.wasAway(lastAlive: ud.double(forKey: "mainAliveAt"), now: now) {
            ud.set(now, forKey: "mainAwayEnd")
            if ud.string(forKey: "autoFrom") != nil { ud.set(true, forKey: "standInExpired") }
        }
        ud.set(now, forKey: "mainAliveAt")
        if !atLaunch && (running != nil || yieldingTo != nil) { return false }     // 정리 중이면 끝난 뒤에
        // 이 맥이 '대신 맡은 메인'인데 10분 넘게 자거나 꺼져 있었음: 그 사이 원래 메인이 돌아왔을 수 있으니 접속으로.
        // 원래 메인이 정말 없으면 10분 뒤 다시 맡는다 (옛 기록으로 원래 메인을 밀어내지 않게)
        if ud.bool(forKey: "standInExpired") {
            for k in ["standInExpired", "autoFrom", "autoFromName", "mainAwayEnd"] { ud.removeObject(forKey: k) }
            if atLaunch { ud.set(Role.client.rawValue, forKey: "rappoRole"); return true }
            switchRole(.client)
            return true
        }
        guard let o = replacedBy() else { return false }
        let name = o["name"] as? String ?? "다른 맥"
        UserDefaults.standard.set(o["id"] as? String, forKey: "reclaimFrom")
        notify("접속 모드로 시작해요", "이 맥이 꺼져 있는 동안 \(name)이 메인을 맡았어요." + ((o["giveBack"] as? Bool) == true ? " 그 맥이 정리를 마치면 메인을 다시 넘겨받아요." : ""), header: "Rappo 역할")
        if atLaunch { UserDefaults.standard.set(Role.client.rawValue, forKey: "rappoRole"); return true }
        switchRole(.client)
        return true
    }

    // 접속 맥: 1분마다
    func autoRoleTick() {
        guard isClient, let c = client, !takingOver else { return }
        let now = Date().timeIntervalSince1970
        // 1) 돌려받기: 내가 꺼진 사이 대신 맡았던 맥에 붙었고, 그 맥이 돌려주기를 켜 두었으면
        if let r = UserDefaults.standard.string(forKey: "reclaimFrom") {
            let sub = knownMacs().first { ($0["id"] as? String) == r }
            // 대신 맡았던 맥도 이미 메인을 내려놓음 (둘 다 접속이 되어 메인이 없음): 2분 기다렸다가 이 맥이 원래대로
            if !c.connected, let role = sub?["role"] as? String, role != "main", otherMain() == nil,
               now - c.lastSeen.timeIntervalSince1970 > 120 {
                UserDefaults.standard.removeObject(forKey: "reclaimFrom")
                takingOver = true
                notify("메인을 다시 맡았어요", "메인을 맡은 맥이 없어서 이 맥이 원래대로 메인이 돼요.", header: "Rappo 역할")
                switchRole(.main)
                return
            }
            // 대신 맡았던 맥이 꺼져 버림 (신호가 10분 넘게 없음): 기다리지 말고 이 맥이 원래대로 메인을 맡는다
            if !c.connected, now - ((sub?["at"] as? Double) ?? 0) > Failover.wait,
               now - c.lastSeen.timeIntervalSince1970 > Failover.wait {
                UserDefaults.standard.removeObject(forKey: "reclaimFrom")
                takingOver = true
                let name = sub?["name"] as? String ?? "대신 맡았던 맥"
                if let d = FileManager.default.contents(atPath: mainSettingsPath),     // 그 맥이 메인일 때 바꾼 정리 설정
                   let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { importSettings(h) }
                notify("메인을 다시 맡았어요", "\(name)이 꺼져 있어서 이 맥이 원래대로 메인이 돼요. 그 맥이 켜지면 접속 모드로 붙어요.", header: "Rappo 역할")
                switchRole(.main)
                return
            }
            guard c.connected, let b = c.base else { return }
            if c.mainId != r || sub == nil || (sub?["autoFrom"] as? String) != ThisMac.id {
                UserDefaults.standard.removeObject(forKey: "reclaimFrom"); return          // 이미 다른 사정으로 바뀜
            }
            if (sub?["giveBack"] as? Bool) != true { UserDefaults.standard.removeObject(forKey: "reclaimFrom"); return }
            UserDefaults.standard.removeObject(forKey: "reclaimFrom")
            takingOver = true
            notify("메인을 다시 맡아요", "\(c.mainName.isEmpty ? "지금 메인 맥" : c.mainName)이 정리를 마치면 이 맥이 다시 메인이 돼요.", header: "Rappo 역할")
            takeOver(from: b)
            return
        }
        // 2) 넘겨받기 — 판단은 Failover.swift
        guard AppDelegate.pref("autoTakeover") else { return }
        let d = Failover.shouldTakeOver(macs: knownMacs(), me: ThisMac.id, myLans: AppDelegate.lanAddresses(), reachable: c.base != nil,
                                        quietSince: c.lastSeen.timeIntervalSince1970, now: now)
        guard let last = d.main else { return }
        let name = last["name"] as? String ?? "메인 맥"
        let mins = Int(Date().timeIntervalSince(c.lastSeen) / 60)
        if let d = FileManager.default.contents(atPath: mainSettingsPath),
           let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { importSettings(h) }
        notify("이 맥이 메인을 맡았어요", "\(name)이 \(mins)분째 응답이 없어요. 돌아오면 " + (AppDelegate.pref("autoGiveBack") ? "다시 돌려줘요." : "접속 모드로 붙어요."), header: "Rappo 역할")
        takingOver = true
        switchRole(.main, autoFrom: ["id": last["id"] as? String ?? "", "name": name])
    }
}
