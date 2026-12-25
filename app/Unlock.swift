// 폰에서 잠금 풀기 (기본 꺼짐) — 폰 지문을 확인한 뒤 이 맥의 잠금 화면에 로그인 비밀번호를 대신 넣는다.
//
// - 비밀번호는 설정 창에서 직접 넣고, 이 맥의 로그인 키체인에만 둔다 (동기화 안 함 · 서버·폰·NAS 로 보내지 않음 · 로그에 안 남김).
// - 폰은 지문을 대야만 쓸 수 있는 열쇠(Android Keystore, P-256)로 한 번짜리 숫자에 서명한다. 서버(server.py)는 서명을 나르기만 하고,
//   확인은 이 앱이 한다 → 라포 로그인이 새어도 등록한 폰과 지문 없이는 못 푼다.
// - 폰 등록은 이 맥의 설정 창에서 '허용'을 눌러야 끝난다. 한 번 안 풀리면 멈추고, 비밀번호를 다시 저장해야 켜진다.
// - 끄면 비밀번호와 등록한 폰을 함께 지운다.
import Cocoa
import CryptoKit
import OpenDirectory
import Security

final class Unlock {
    struct Phone: Codable { var name: String; var pub: String }
    private struct Box: Codable { var pw: String; var phones: [Phone] }
    static let shared = Unlock()
    static let notRegistered = "NEED_ENROLL"          // 폰 앱이 이 글을 보면 등록 화면으로
    private static let service = "app.rappo.unlock"

    weak var app: AppDelegate?
    private(set) var on = false
    private(set) var phones: [Phone] = []             // 비밀번호는 메모리에 남겨 두지 않는다
    private(set) var pending: (phone: Phone, at: Date)?
    private var nonce: (text: String, key: String, at: Date)?
    private(set) var busy = false
    private(set) var lastMsg = ""
    private(set) var loading = false                  // 키체인을 읽는 중 (macOS 가 허용을 묻고 있으면 답할 때까지)
    private var gen = 0                               // 읽는 동안 새로 저장하거나 끄면, 늦게 온 옛 답을 버린다
    private var tryFrom = Date.distantPast, lastSleep = Date.distantPast, wentDark = false   // 이번 풀기 동안 맥이 다시 잠들었는지
    var paused: Bool {
        get { UserDefaults.standard.bool(forKey: "unlockPaused") }
        set { UserDefaults.standard.set(newValue, forKey: "unlockPaused") }
    }
    var ready: Bool { on && !paused && !phones.isEmpty && AXIsProcessTrusted() }

    func start(_ app: AppDelegate) {
        self.app = app
        // 키체인 허용 팝업이 떠 있으면 답할 때까지 돌아오지 않는다 → 따로 읽어서 서버와 앱은 먼저 뜨게
        loading = true
        let g = gen
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let b = Unlock.load()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                if g == self.gen, let b = b { self.on = true; self.phones = b.phones }
                self.app?.writeStatus(); self.app?.settingsWC?.refreshStatus()
            }
        }
        for n in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {      // 위젯이 바로 알 수 있게
            DistributedNotificationCenter.default().addObserver(forName: .init(n), object: nil, queue: .main) { [weak self] _ in self?.app?.writeStatus() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.lastSleep = Date()
        }
    }

    // MARK: 키체인
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: NSUserName()]
    }
    private static func load() -> Box? {
        var q = Unlock.query
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Box.self, from: d)
    }
    private func save(_ b: Box) -> Bool {
        guard let d = try? JSONEncoder().encode(b) else { return false }
        gen += 1
        SecItemDelete(Unlock.query as CFDictionary)
        var add = Unlock.query
        add[kSecValueData as String] = d
        add[kSecAttrSynchronizable as String] = false
        add[kSecAttrLabel as String] = "Rappo 폰에서 잠금 풀기"
        let ok = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        on = ok; phones = ok ? b.phones : []
        return ok
    }

    // MARK: 설정
    /// 맞는 비밀번호인지 macOS 에 물어본 뒤 저장. 문제가 있으면 그 까닭을 돌려준다.
    func setPassword(_ pw: String) -> String? {
        guard !pw.isEmpty else { return "비밀번호를 넣어 주세요" }
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
            let rec = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try rec.verifyPassword(pw)
        } catch { return "이 맥의 로그인 비밀번호와 맞지 않아요" }
        guard save(Box(pw: pw, phones: phones)) else { return "키체인에 저장하지 못했어요" }
        paused = false
        return nil
    }
    func turnOff() {
        gen += 1
        SecItemDelete(Unlock.query as CFDictionary)
        on = false; phones = []; pending = nil; nonce = nil; paused = false
    }
    func allowPending() -> Bool {
        guard let p = pendingPhone, var b = Unlock.load() else { return false }
        b.phones.removeAll { $0.pub == p.pub }
        b.phones = Array((b.phones + [p]).suffix(4))
        pending = nil
        return save(b)
    }
    func denyPending() { pending = nil }
    func forgetPhones() { guard var b = Unlock.load() else { return }; b.phones = []; _ = save(b) }
    var pendingPhone: Phone? {
        if let p = pending, Date().timeIntervalSince(p.at) < 600 { return p.phone }
        return nil
    }

    // MARK: 폰의 요청 (bridge 명령)
    static func keyId(_ pub: Data) -> String { SHA256.hash(data: pub).map { String(format: "%02x", $0) }.joined() }
    /// 폰과 맥 양쪽에 보이는 6자리 — 같은지 눈으로 견준다
    static func code(_ pub: String) -> String {
        guard let d = Data(base64Encoded: pub) else { return "------" }
        let h = Array(SHA256.hash(data: d).prefix(4)).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let s = String(format: "%06d", h % 1_000_000)
        return s.prefix(3) + " " + s.suffix(3)
    }
    private func find(_ key: String) -> Phone? { phones.first { Data(base64Encoded: $0.pub).map(Unlock.keyId) == key } }

    private var offMsg: String {
        loading ? "맥 화면에 뜬 키체인 창에서 허용해 주세요 — 그 전에는 잠금을 풀 수 없어요" : "맥 라포 설정 › 기본에서 '폰에서 잠금 풀기'를 먼저 켜 주세요"
    }
    func enroll(pub: String, name: String) -> (Bool, String) {
        guard on else { return (false, offMsg) }
        guard pub.count < 400, let d = Data(base64Encoded: pub), (try? P256.Signing.PublicKey(derRepresentation: d)) != nil else { return (false, "폰의 열쇠를 읽지 못했어요") }
        pending = (Phone(name: name.isEmpty ? "폰" : String(name.prefix(40)), pub: pub), Date())
        app?.notify("폰 등록을 기다려요", "설정 › 기본 › 등록한 폰에서 코드 \(Unlock.code(pub)) 를 확인하고 허용해 주세요", header: "Rappo · 잠금 풀기")
        app?.settingsWC?.refreshStatus()
        return (true, "맥 라포 설정에서 허용해 주세요")
    }
    func begin(key: String) -> (Bool, String) {
        guard on else { return (false, offMsg) }
        guard find(key) != nil else { return (false, Unlock.notRegistered) }
        guard !paused else { return (false, "잠금 풀기가 멈춰 있어요 — 맥 라포 설정에서 비밀번호를 다시 저장해 주세요") }
        guard AXIsProcessTrusted() else { return (false, "맥의 시스템 설정 › 손쉬운 사용에서 Rappo 를 켜 주세요") }
        guard Unlock.locked() else { return (false, "맥은 이미 잠금이 풀려 있어요") }
        var b = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &b) == errSecSuccess else { return (false, "다시 눌러 주세요") }
        let n = b.map { String(format: "%02x", $0) }.joined()
        nonce = (n, key, Date())
        app?.fullWake("잠금 풀기")
        return (true, n)
    }
    /// 서명이 맞는지만 본다 (한 번 쓴 숫자는 맞든 틀리든 버린다)
    func verify(key: String, sig: String) -> Bool {
        guard let n = nonce else { return false }
        nonce = nil
        guard n.key == key, Date().timeIntervalSince(n.at) < 60, let p = find(key), let pub = Data(base64Encoded: p.pub), let s = Data(base64Encoded: sig),
              let k = try? P256.Signing.PublicKey(derRepresentation: pub), let e = try? P256.Signing.ECDSASignature(derRepresentation: s) else { return false }
        return k.isValidSignature(e, for: Data("rappo-unlock:\(n.text)".utf8))
    }
    func finish(key: String, sig: String) -> (Bool, String) {
        guard on, !paused, !busy, verify(key: key, sig: sig) else { return (false, "확인하지 못했어요 — 다시 눌러 주세요") }
        guard Unlock.locked() else { return (true, "맥은 이미 잠금이 풀려 있어요") }
        let name = find(key)?.name ?? "폰"
        busy = true; lastMsg = ""; tryFrom = Date(); wentDark = false
        app?.fullWake("잠금 풀기")
        waitScreen(25) { [weak self] in self?.readPassword(name) }
        return (true, "잠금을 푸는 중이에요")
    }

    // MARK: 잠금 화면에 넣기
    static func locked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true && (d["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue == true
    }
    /// 맥이 다시 잠들었으면 비밀번호를 넣지 않는다 — 잠든 맥에 넣으면 macOS 가 틀린 비밀번호로 처리한다
    private var asleep: Bool { app?.displaysAsleep() == true || lastSleep > tryFrom }
    private func waitScreen(_ left: Int, _ go: @escaping () -> Void) {
        if app?.displaysAsleep() != true {
            // 화면이 켜진 뒤 조금 기다렸다가, 그 사이 다시 잠들지 않았으면 넣는다
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                if self.asleep { self.gaveUp() } else { go() }
            }
            return
        }
        if left <= 0 { gaveUp(); return }
        if left == 12 { app?.fullWake("잠금 풀기 (다시)") }        // 5초 지나도 화면이 꺼져 있으면 한 번 더 깨운다
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.waitScreen(left - 1, go) }
    }
    /// 맥이 깨어 있지 않아 비밀번호를 넣지 않았거나, 넣는 동안 잠듦 — 비밀번호 탓이 아니니 멈추지 않는다
    private func gaveUp() {
        app?.notify("잠금을 풀지 못했어요", "맥이 깨어 있지 않았어요. 폰에서 다시 눌러 주세요", header: "Rappo · 잠금 풀기")
        end(false, "맥이 깨어 있지 않아 풀지 못했어요 — 다시 눌러 주세요")
    }
    private func key(_ code: CGKeyCode, _ text: String? = nil) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = []
            if let t = text { let u = Array(t.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            e.post(tap: .cghidEventTap)
        }
    }
    /// 키체인이 5초 안에 답하지 않으면(허용 창이 떠 있음) 그만둔다. 늦게 온 비밀번호는 쓰지 않고 버린다
    private func readPassword(_ name: String) {
        var done = false                               // 메인 스레드에서만 만진다
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let b = Unlock.load()
            DispatchQueue.main.async {
                guard let self = self, !done else { return }
                done = true
                if let b = b { self.typePassword(name, b.pw) } else { self.end(false, "저장한 비밀번호를 읽지 못했어요 — 맥 라포 설정에서 다시 저장해 주세요") }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, !done else { return }
            done = true
            self.end(false, "맥이 키체인 허용을 기다리고 있어요 — 맥에서 직접 풀고 ‘항상 허용’을 눌러 주세요")
        }
    }
    private func typePassword(_ name: String, _ pw: String) {
        // 잠금 화면이 아니면 절대 치지 않는다 (앞에 있는 앱에 비밀번호가 들어가지 않게) — 글자마다 다시 본다
        guard Unlock.locked() else { end(true, ""); return }
        guard !asleep else { gaveUp(); return }
        for ch in pw {
            guard Unlock.locked() else { end(true, ""); return }
            key(49, String(ch)); usleep(12_000)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            guard !self.asleep else { self.gaveUp(); return }     // Enter 전에 잠들었으면 누르지 않는다
            if Unlock.locked() { self.key(36) }
            self.waitUnlocked(16, name)
        }
    }
    private func waitUnlocked(_ left: Int, _ name: String) {
        if !Unlock.locked() {
            app?.notify("폰에서 잠금을 풀었어요", name, header: "Rappo · 잠금 풀기")
            end(true, "맥 잠금을 풀었어요")
        } else if left <= 0 && (wentDark || lastSleep > tryFrom) {
            gaveUp()                                   // 기다리는 동안 맥이 잠듦 — 비밀번호 탓이 아님
        } else if left <= 0 {
            paused = true
            app?.notify("잠금 풀기를 멈췄어요", "잠금이 풀리지 않았어요. 설정에서 비밀번호를 다시 저장해 주세요", header: "Rappo · 잠금 풀기")
            end(false, "잠금이 풀리지 않아서 멈췄어요 — 맥에서 비밀번호를 다시 저장해 주세요")
        } else {
            if app?.displaysAsleep() == true { wentDark = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitUnlocked(left - 1, name) }
        }
    }
    private func end(_ ok: Bool, _ msg: String) {
        busy = false; lastMsg = msg
        app?.writeStatus(); app?.settingsWC?.refreshStatus()
    }
}
