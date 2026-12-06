import Cocoa
import SwiftUI

// 맥 바탕화면 위젯 5종: 빠른 추가 · 오늘 · 정리 · 라포 홈 · PARA (폰 위젯과 같은 모양·크기 규칙).
// - 라포 앱이 바탕화면 높이(다른 창 뒤)에 직접 띄운다. 메뉴바 라포 › 위젯 에서 하나씩 켜고 끈다.
// - 평소에는 움직이지 않는다. '위젯 편집'(메뉴바 라포 › 위젯, 또는 위젯 오른쪽 클릭)에서 끌어서 옮기고,
//   오른쪽 아래 모서리로 칸 단위(폰 홈 화면처럼) 크기를 바꾸고, − 로 빼고, 아래 '위젯 추가' 막대에서 더한다. 자리·크기·배경은 기억.
// - 메인 맥: 이 맥 라포 서버에서(앱 열쇠로), 정리 상태는 앱이 직접. 접속 맥: 메인 맥에서, 메인 맥이 꺼져 있으면 오프라인 폴더에서.

enum WKind: String, CaseIterable {
    case quick, today, mac, home, para
    var title: String { ["빠른 추가", "오늘", "정리", "라포 홈", "PARA"][WKind.allCases.firstIndex(of: self)!] }
    /** 기본 칸 수 (가로, 세로) — 폰 위젯과 같게 */
    var cells: (Int, Int) { [(4, 1), (2, 2), (4, 2), (4, 3), (4, 2)][WKind.allCases.firstIndex(of: self)!] }
    var minCells: (Int, Int) { [(3, 1), (2, 2), (3, 2), (3, 2), (3, 2)][WKind.allCases.firstIndex(of: self)!] }
    var symbol: String { ["plus.circle", "calendar", "gearshape.2", "house", "square.grid.2x2"][WKind.allCases.firstIndex(of: self)!] }
}

/** 칸 → 크기. 폰 홈 화면 칸과 비슷한 비율. */
enum WGrid {
    static let cw: CGFloat = 82, ch: CGFloat = 86, gap: CGFloat = 12
    static func size(_ c: Int, _ r: Int) -> CGSize { CGSize(width: CGFloat(c) * cw + CGFloat(c - 1) * gap, height: CGFloat(r) * ch + CGFloat(r - 1) * gap) }
    static func cells(_ s: CGSize, _ k: WKind) -> (Int, Int) {
        let c = Int(((s.width + gap) / (cw + gap)).rounded()), r = Int(((s.height + gap) / (ch + gap)).rounded())
        return (min(6, max(k.minCells.0, c)), min(5, max(k.minCells.1, r)))
    }
}

// MARK: - 색 (폰 위젯과 같은 값)
struct WTheme {
    let light: Bool      // true = 밝은 배경(어두운 글자)
    func c(_ hex: UInt32, _ a: Double = 1) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255).opacity(a)
    }
    var main: Color { light ? c(0x1D1D22) : c(0xF4F4F6) }
    var muted: Color { light ? c(0x5C5C68) : c(0xC9C9D2) }
    var accent: Color { light ? c(0x5B3FD0) : c(0xC4B5FF) }
    var pink: Color { light ? c(0xC93F72) : c(0xF19AB5) }
    var blue: Color { light ? c(0x2F6FD0) : c(0x8CB8FF) }
    var green: Color { light ? c(0x2E8B57) : c(0x8CD9A8) }
    var orange: Color { light ? c(0xC0661F) : c(0xFFB27A) }
    var red: Color { light ? c(0xC62828) : c(0xFF8A8A) }
    var tile: Color { light ? Color.black.opacity(0.08) : Color.white.opacity(0.14) }
    var pon: Color { light ? c(0x5B3FD0, 0.15) : c(0x8C86E8, 0.35) }
    var ponT: Color { light ? c(0x4A32B0) : c(0xE3E0FF) }
    var poffT: Color { light ? c(0x4A4A55) : c(0xE0E0E6) }
}

// MARK: - 데이터
final class DeskModel: ObservableObject {
    @Published var data: [WKind: [String: Any]] = [:]
    @Published var err: [WKind: String] = [:]
    @Published var checking = false
    @Published var macMsg = ""
    @Published var offline = false
    @Published var tick = 0                   // 배경·크기 설정이 바뀌면 다시 그리게
    @Published var editing = false            // 위젯 편집 중 (옮기기·크기·빼기·추가)
    weak var desk: DeskWidgets?
}

func js(_ d: [String: Any]?, _ k: String) -> String { (d?[k] as? String) ?? (d?[k].map { "\($0)" } ?? "") }
func ji(_ d: [String: Any]?, _ k: String) -> Int { (d?[k] as? NSNumber)?.intValue ?? 0 }
func jd(_ d: [String: Any]?, _ k: String) -> Double { (d?[k] as? NSNumber)?.doubleValue ?? 0 }
func ja(_ d: [String: Any]?, _ k: String) -> [[String: Any]] { (d?[k] as? [[String: Any]]) ?? [] }
func jo(_ d: [String: Any]?, _ k: String) -> [String: Any]? { d?[k] as? [String: Any] }

final class DeskPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class DeskWidgets: NSObject, NSWindowDelegate {
    weak var app: AppDelegate?
    let model = DeskModel()
    private var panels: [WKind: DeskPanel] = [:]
    private var retries: [WKind: Int] = [:]
    private var tray: DeskPanel?
    private var escMon: Any?
    private var dragStart: (NSPoint, NSRect)?
    private var timer: Timer?
    private var macTimer: Timer?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 45      // 서버를 막 켰을 때 첫 홈은 볼트를 훑느라 20초 넘게 걸리기도
        c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }()

    init(app: AppDelegate) {
        self.app = app
        super.init()
        model.desk = self
        if let d = UserDefaults.standard.data(forKey: "deskCache"), let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] {
            for (k, v) in j { if let w = WKind(rawValue: k) { model.data[w] = v } }
        }
    }

    // MARK: 설정 (위젯마다)
    private func conf(_ k: WKind) -> [String: Any] { (UserDefaults.standard.dictionary(forKey: "deskWidgets") ?? [:])[k.rawValue] as? [String: Any] ?? [:] }
    private func setConf(_ k: WKind, _ ch: (inout [String: Any]) -> Void) {
        var all = UserDefaults.standard.dictionary(forKey: "deskWidgets") ?? [:]
        var c = all[k.rawValue] as? [String: Any] ?? [:]
        ch(&c)
        all[k.rawValue] = c
        UserDefaults.standard.set(all, forKey: "deskWidgets")
    }
    func isOn(_ k: WKind) -> Bool { (conf(k)["on"] as? Bool) ?? false }
    func alpha(_ k: WKind) -> Double { (conf(k)["alpha"] as? Double) ?? 0.82 }
    func tone(_ k: WKind) -> String { (conf(k)["tone"] as? String) ?? "dark" }
    func theme(_ k: WKind) -> WTheme { WTheme(light: tone(k) == "light" && alpha(k) >= 0.35) }

    // MARK: 켜기·끄기
    func restore() {
        for k in WKind.allCases where isOn(k) { show(k) }
        startTimers()
    }
    func toggle(_ k: WKind) {
        if isOn(k) { setConf(k) { $0["on"] = false }; panels[k]?.orderOut(nil); panels[k] = nil }
        else { setConf(k) { $0["on"] = true }; show(k); refresh(k) }
        startTimers()
        model.tick += 1
    }
    func show(_ k: WKind) {
        if let p = panels[k] { p.orderFront(nil); return }
        let c = conf(k)
        let cells = (c["cols"] as? Int ?? k.cells.0, c["rows"] as? Int ?? k.cells.1)
        let sz = WGrid.size(cells.0, cells.1)
        var origin: NSPoint
        if let x = c["x"] as? Double, let y = c["y"] as? Double { origin = NSPoint(x: x, y: y) }
        else {                                   // 처음: 주 화면 오른쪽 위부터 차례로
            let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let i = CGFloat(WKind.allCases.firstIndex(of: k)!)
            origin = NSPoint(x: vf.maxX - sz.width - 24 - (i >= 3 ? 400 : 0), y: vf.maxY - 24 - sz.height - (i >= 3 ? (i - 3) * 300 : i * 110 + (i > 1 ? 80 : 0)))
        }
        let p = DeskPanel(contentRect: NSRect(origin: origin, size: sz), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = model.editing ? .floating : DeskWidgets.deskLevel
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        p.isMovableByWindowBackground = false     // 옮기기·크기는 편집 중에만 (WidgetRoot 의 끌기)
        p.hidesOnDeactivate = false
        p.delegate = self
        let host = NSHostingView(rootView: WidgetRoot(kind: k, model: model))
        host.frame = NSRect(origin: .zero, size: sz)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        p.orderFront(nil)
        panels[k] = p
    }
    /** 크기를 칸에 맞추고 기억 */
    func snap(_ k: WKind, _ p: NSWindow?) {
        guard let p = p else { return }
        let (c, r) = WGrid.cells(p.frame.size, k)
        setSize(k, c, r)
    }
    static let deskLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)    // 바탕화면 아이콘 위, 다른 창 아래

    // MARK: 편집 (옮기기·크기·빼기·추가)
    func setEditing(_ on: Bool) {
        guard model.editing != on else { if on { tray?.makeKeyAndOrderFront(nil) }; return }
        model.editing = on
        for p in panels.values { p.level = on ? .floating : DeskWidgets.deskLevel; p.orderFront(nil) }   // 편집 중엔 다른 창 위로
        if on { showTray() } else {
            tray?.orderOut(nil); tray = nil
            if let m = escMon { NSEvent.removeMonitor(m); escMon = nil }
        }
    }
    @objc func editItem() { setEditing(true) }
    private func showTray() {
        let sz = NSSize(width: 600, height: 168)
        let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let p = DeskPanel(contentRect: NSRect(x: vf.midX - sz.width / 2, y: vf.minY + 28, width: sz.width, height: sz.height),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.contentView = NSHostingView(rootView: EditTray(model: model))
        p.makeKeyAndOrderFront(nil)
        tray = p
        escMon = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53, self?.model.editing == true { self?.setEditing(false); return nil }   // Esc
            return e
        }
    }
    /** 끌기 (편집 중): resize 면 오른쪽 아래 모서리로 크기, 아니면 옮기기. 놓으면 칸에 맞춘다. */
    func drag(_ k: WKind, resize: Bool, end: Bool = false) {
        guard let p = panels[k] else { return }
        if end {
            dragStart = nil
            if resize { snap(k, p) } else { snapPos(k) }
            return
        }
        if dragStart == nil { dragStart = (NSEvent.mouseLocation, p.frame) }
        guard let (m, f) = dragStart else { return }
        let q = NSEvent.mouseLocation, dx = q.x - m.x, dy = q.y - m.y
        if resize {
            let mn = WGrid.size(k.minCells.0, k.minCells.1), mx = WGrid.size(6, 5)
            let w = min(mx.width, max(mn.width, f.width + dx)), h = min(mx.height, max(mn.height, f.height - dy))
            p.setFrame(NSRect(x: f.minX, y: f.maxY - h, width: w, height: h), display: true)
        } else {
            p.setFrameOrigin(NSPoint(x: f.minX + dx, y: f.minY + dy))
        }
    }
    /** 자리를 화면 칸(폰 홈 화면처럼)에 맞춘다 — 왼쪽 위 기준, 화면 밖으로 나가지 않게 */
    func snapPos(_ k: WKind) {
        guard let p = panels[k] else { return }
        let vf = (p.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let sx = WGrid.cw + WGrid.gap, sy = WGrid.ch + WGrid.gap, m = WGrid.gap * 2
        var x = vf.minX + m + ((p.frame.minX - vf.minX - m) / sx).rounded() * sx
        var top = vf.maxY - m - ((vf.maxY - m - p.frame.maxY) / sy).rounded() * sy
        x = min(max(x, vf.minX + m), vf.maxX - m - p.frame.width)
        top = max(min(top, vf.maxY - m), vf.minY + m + p.frame.height)
        p.setFrame(NSRect(x: x, y: top - p.frame.height, width: p.frame.width, height: p.frame.height), display: true, animate: true)
        setConf(k) { $0["x"] = Double(p.frame.minX); $0["y"] = Double(p.frame.minY) }
    }
    func cells(_ k: WKind) -> (Int, Int) { let c = conf(k); return (c["cols"] as? Int ?? k.cells.0, c["rows"] as? Int ?? k.cells.1) }

    func setSize(_ k: WKind, _ c: Int, _ r: Int) {
        guard let p = panels[k] else { return }
        let s = WGrid.size(c, r)
        p.setFrame(NSRect(x: p.frame.minX, y: p.frame.maxY - s.height, width: s.width, height: s.height), display: true, animate: true)
        setConf(k) { $0["cols"] = c; $0["rows"] = r; $0["x"] = Double(p.frame.minX); $0["y"] = Double(p.frame.minY) }
        model.tick += 1
    }
    func windowDidMove(_ n: Notification) {
        guard let w = n.object as? NSWindow, let k = panels.first(where: { $0.value === w })?.key else { return }
        setConf(k) { $0["x"] = Double(w.frame.minX); $0["y"] = Double(w.frame.minY) }
    }
    func setLook(_ k: WKind, alpha: Double? = nil, tone: String? = nil) {
        setConf(k) { c in if let a = alpha { c["alpha"] = a }; if let t = tone { c["tone"] = t } }
        model.tick += 1
    }

    // MARK: 메뉴 (메뉴바 라포 › 위젯)
    func menuItem() -> NSMenuItem {
        let m = NSMenuItem(title: "위젯", action: nil, keyEquivalent: "")
        m.image = AppDelegate.symbol("square.grid.2x2")
        let sub = NSMenu()
        sub.delegate = self
        m.submenu = sub
        return m
    }
    @objc func toggleItem(_ s: NSMenuItem) { if let k = WKind(rawValue: s.representedObject as? String ?? "") { toggle(k) } }
    @objc func refreshAllItem() { refreshAll() }

    // MARK: 새로 고침
    func startTimers() {
        timer?.invalidate(); macTimer?.invalidate()
        guard !panels.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refreshAll(except: .mac) }
        macTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.refresh(.mac) }
        refreshAll()
    }
    func refreshAll(except: WKind? = nil) { for k in panels.keys where k != except { refresh(k) } }

    /** 부를 곳: 메인 맥이면 이 맥 서버(앱 열쇠), 접속 맥이면 메인 맥(토큰) → 안 되면 오프라인 폴더. */
    func api(_ method: String, _ path: String, body: [String: Any]? = nil, _ done: @escaping ([String: Any]?, String?) -> Void) {
        guard let app = app else { return }
        if app.isClient {
            if app.client?.connected == true {
                model.offline = false
                app.client?.call(method, path, body: body) { j, e in done(j, e) }
                return
            }
            guard Offline.ready else { done(nil, "메인 맥에 닿지 않아요"); return }
            app.startOfflineServer { [weak self] ok, why in
                guard ok else { done(nil, "오프라인 라포를 띄우지 못했어요"); return }
                self?.model.offline = true
                self?.raw(method, "http://127.0.0.1:\(Offline.port)" + path, key: nil, body: body, done)
            }
            return
        }
        guard app.server?.isRunning == true else { done(nil, "라포 서버가 꺼져 있어요 — 메뉴 › 다른 기기 접속 에서 켜 주세요"); return }
        raw(method, "http://127.0.0.1:\(app.serverPort)" + path, key: AppDelegate.appKey, body: body, done)
    }
    private func raw(_ method: String, _ url: String, key: String?, body: [String: Any]?, _ done: @escaping ([String: Any]?, String?) -> Void) {
        guard let u = URL(string: url) else { done(nil, "주소 오류"); return }
        var r = URLRequest(url: u)
        r.httpMethod = method
        r.setValue("1", forHTTPHeaderField: "X-Rappo")
        if let k = key { r.setValue(k, forHTTPHeaderField: "X-Rappo-App-Key") }
        if let b = body { r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.httpBody = try? JSONSerialization.data(withJSONObject: b) }
        session.dataTask(with: r) { d, resp, e in
            let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                if code == 200 { done(j, nil) }
                else { done(nil, (j?["error"] as? String) ?? (e == nil ? "오류 \(code)" : ((e! as NSError).code == NSURLErrorTimedOut ? "응답이 늦어요" : "연결 안 됨"))) }
            }
        }.resume()
    }

    private var busy: Set<WKind> = []
    func refresh(_ k: WKind) {
        guard panels[k] != nil, let app = app else { return }
        if k != .mac && k != .quick {      // 받는 중이면 겹쳐 보내지 않음
            if busy.contains(k) { return }
            busy.insert(k)
        }
        switch k {
        case .quick: return
        case .mac:
            if !app.isClient {                  // 메인 맥: 앱이 쓰는 상태 파일을 바로
                var st = (try? Data(contentsOf: URL(fileURLWithPath: app.bridgeDir + "/app-status.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                st["admin"] = true
                st["name"] = ThisMac.name
                st["stale"] = Date().timeIntervalSince1970 - jd(st, "at") > 40
                st["step"] = DeskWidgets.step(st["logTail"] as? [String] ?? [])
                set(k, st, nil)
                return
            }
            api("GET", "/api/mac") { [weak self] j, e in
                guard var j = j else { self?.set(k, nil, e); return }
                j["admin"] = true
                j["name"] = app.client?.mainName ?? ""
                j["step"] = DeskWidgets.step(j["logTail"] as? [String] ?? [])
                if self?.model.offline == true { self?.set(k, nil, "메인 맥에 닿지 않아요"); return }
                self?.set(k, j, nil)
            }
        case .today:
            api("GET", "/api/home") { [weak self] h, e in self?.set(k, h, e) }
        case .para:
            api("GET", "/api/para") { [weak self] p, e in self?.set(k, p, e) }
        case .home:
            api("GET", "/api/home") { [weak self] h, e in
                guard let h = h else { self?.set(k, nil, e); return }
                self?.api("GET", "/api/tasks") { t, e2 in
                    var o = h
                    o["taskItems"] = t?["items"] ?? []
                    self?.set(k, o, e2)
                }
            }
        }
    }
    private func set(_ k: WKind, _ d: [String: Any]?, _ e: String?) {
        busy.remove(k)
        if let d = d {
            model.data[k] = d
            var all: [String: Any] = [:]
            for (kk, v) in model.data where JSONSerialization.isValidJSONObject(v) { all[kk.rawValue] = v }
            if JSONSerialization.isValidJSONObject(all), let b = try? JSONSerialization.data(withJSONObject: all) { UserDefaults.standard.set(b, forKey: "deskCache") }
        }
        model.err[k] = e
        // 못 받았으면 (앱이 막 떠서 서버가 아직 준비 중일 때 등) 5초 · 10초 · 20초 … 최대 60초 간격으로 다시
        if e != nil && k != .mac {
            let n = (retries[k] ?? 0) + 1
            retries[k] = n
            let wait = min(60.0, 5.0 * pow(2.0, Double(n - 1)))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self = self, self.retries[k] == n else { return }
                self.refresh(k)
            }
        } else if e == nil { retries[k] = nil }
        if k == .mac && d != nil { model.checking = false }
        if k == .mac && e != nil && model.checking { model.checking = false }
    }

    static func step(_ tail: [String]) -> String {
        for l in tail.reversed() {
            if l.contains("카카오톡") || l.contains("카톡") { return "카톡 읽는 중…" }
            if l.contains("녹취") || l.contains("통화") || l.contains("요약") { return "녹취 정리 중…" }
            if l.contains("회의") { return "회의 정리 중…" }
        }
        return "정리 중…"
    }

    // MARK: 누르면
    /** 라포 웹의 그 화면 (메인 맥이면 이 맥 서버, 접속 맥이면 메인/오프라인) */
    func openWeb(_ hash: String) {
        guard let app = app else { return }
        if app.isClient { app.openClientHome(hash); return }
        if app.server?.isRunning == true, let u = URL(string: "http://127.0.0.1:\(app.serverPort)/" + hash) { NSWorkspace.shared.open(u) }
        else { app.openDashboard() }
    }
    /** PARA 노트·프로젝트 열기 — 경로는 볼트 기준이라 앞에 vault: (라포 웹의 PARA 화면과 같게) */
    func openNote(_ path: String) {
        guard !path.isEmpty else { openWeb("#view=para"); return }
        openWeb("#note=" + (("vault:" + path).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
    }
    func quickAdd(_ k: AddKind?) {
        if let n = app?.notch, n.openAdd(k) { return }
        openWeb(k == nil ? "#view=search" : "#view=home")
    }
    func doneTask(_ key: String) {
        api("POST", "/api/tasks/" + (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key), body: ["status": "x"]) { [weak self] _, _ in
            self?.refresh(.home); self?.refresh(.today)
        }
    }
    func macOp(_ op: String) {
        guard let app = app else { return }
        model.macMsg = ""
        if !app.isClient {                      // 메인 맥: 앱이 직접
            switch op {
            case "run": app.runNow(); model.macMsg = "정리를 시작했어요"
            case "runRecord": app.request([], manual: true); model.macMsg = "녹취 정리를 시작했어요"
            case "displayOff": DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { _ = app.displaySleep() }
            case "awakeOn", "awakeOff": app.setAwake(op == "awakeOn")
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh(.mac) }
            return
        }
        var body: [String: Any] = ["op": op]
        if op.hasPrefix("awake") { body = ["op": "keepAwake", "on": op == "awakeOn"] }
        api("POST", "/api/mac", body: body) { [weak self] j, e in
            self?.model.macMsg = e ?? (j?["msg"] as? String ?? "보냈어요")
            self?.refresh(.mac)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { self?.refresh(.mac) }
        }
    }
    func retry() {
        model.checking = true
        app?.client?.check { [weak self] in self?.refreshAll() }
        if app?.isClient != true { refreshAll() }
    }
    func close(_ k: WKind) { if isOn(k) { toggle(k) } }
    /** 문제 볼 때: 띄운 위젯을 그림 파일로 (bridge 의 widgets 폴더에 png) — 화면 기록 권한 없이 앱이 자기 창을 그린다 */
    func snapshot(_ dir: String) -> Int {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var n = 0
        for (k, p) in panels {
            guard let v = p.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            if let d = rep.representation(using: .png, properties: [:]) { try? d.write(to: URL(fileURLWithPath: dir + "/\(k.rawValue).png")); n += 1 }
        }
        if let v = tray?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            if let d = rep.representation(using: .png, properties: [:]) { try? d.write(to: URL(fileURLWithPath: dir + "/edit-tray.png")); n += 1 }
        }
        var st: [String: Any] = ["panels": panels.keys.map { $0.rawValue }, "offline": model.offline, "editing": model.editing]
        for k in WKind.allCases { st[k.rawValue] = ["data": model.data[k].map { Array($0.keys).sorted() } ?? [], "err": model.err[k] ?? ""] }
        if let d = try? JSONSerialization.data(withJSONObject: st, options: .prettyPrinted) { try? d.write(to: URL(fileURLWithPath: dir + "/state.json")) }
        return n
    }
}

extension DeskWidgets: NSMenuDelegate {
    @objc func toggleEditItem() { setEditing(!model.editing) }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for k in WKind.allCases {
            let i = NSMenuItem(title: k.title, action: #selector(toggleItem(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = k.rawValue
            i.state = isOn(k) ? .on : .off
            i.image = AppDelegate.symbol(k.symbol)
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let e = NSMenuItem(title: model.editing ? "위젯 편집 끝내기" : "위젯 편집…", action: #selector(toggleEditItem), keyEquivalent: "")
        e.target = self
        e.image = AppDelegate.symbol("slider.horizontal.3")
        menu.addItem(e)
        let r = NSMenuItem(title: "모두 새로 고침", action: #selector(refreshAllItem), keyEquivalent: "")
        r.target = self
        menu.addItem(r)
        let t = NSMenuItem(title: "편집에서 옮기기·크기·빼기·추가 · 오른쪽 클릭으로 배경", action: nil, keyEquivalent: "")
        t.isEnabled = false
        menu.addItem(t)
    }
}

// MARK: - 그리기

struct WidgetRoot: View {
    let kind: WKind
    @ObservedObject var model: DeskModel
    var body: some View {
        let desk = model.desk
        let th = desk?.theme(kind) ?? WTheme(light: false)
        let a = desk?.alpha(kind) ?? 0.82
        let light = (desk?.tone(kind) ?? "dark") == "light"
        GeometryReader { g in
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(light ? Color(red: 250 / 255, green: 250 / 255, blue: 252 / 255).opacity(a) : Color(red: 28 / 255, green: 28 / 255, blue: 34 / 255).opacity(a))
                Group {
                    switch kind {
                    case .quick: QuickW(model: model, th: th, compact: g.size.height < 120)
                    case .today: TodayW(model: model, th: th)
                    case .mac: MacW(model: model, th: th)
                    case .home: HomeW(model: model, th: th)
                    case .para: ParaW(model: model, th: th)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .shadow(color: a < 0.35 ? .black.opacity(0.45) : .clear, radius: 2, y: 1)    // 투명하면 글자에 옅은 그림자
                if model.editing { EditOverlay(kind: kind, size: g.size, desk: desk) }
            }
        }
        .contextMenu {
            Button(model.editing ? "위젯 편집 끝내기" : "위젯 편집") { desk?.setEditing(!(model.editing)) }
            Divider()
            Button("새로 고침") { desk?.refresh(kind) }
            Menu("크기") {
                ForEach(sizes(kind), id: \.self) { s in
                    Button("\(s.c)×\(s.r)") { desk?.setSize(kind, s.c, s.r) }
                }
            }
            Menu("배경") {
                Button("진하게") { desk?.setLook(kind, alpha: 0.82) }
                Button("옅게") { desk?.setLook(kind, alpha: 0.45) }
                Button("투명") { desk?.setLook(kind, alpha: 0) }
                Divider()
                Button("어둡게") { desk?.setLook(kind, tone: "dark") }
                Button("밝게") { desk?.setLook(kind, tone: "light") }
            }
            Divider()
            Button("위젯 닫기") { desk?.close(kind) }
        }
        .id(model.tick)
    }
    func sizes(_ k: WKind) -> [CellSize] {
        var o: [CellSize] = []
        for c in k.minCells.0...5 { for r in k.minCells.1...4 { o.append(CellSize(c, r)) } }
        return o
    }
}

struct CellSize: Hashable {
    let c: Int, r: Int
    init(_ c: Int, _ r: Int) { self.c = c; self.r = r }
}

/** 작은 머리줄: 왼쪽 제목 · 오른쪽 */
struct WHead: View {
    let left: String, right: String
    let th: WTheme
    var rightColor: Color? = nil
    var body: some View {
        HStack {
            Text(left).font(.system(size: 11)).foregroundColor(th.muted).lineLimit(1)
            Spacer(minLength: 6)
            Text(right).font(.system(size: 11)).foregroundColor(rightColor ?? th.muted).lineLimit(1)
        }
    }
}

struct WErr: View {
    let model: DeskModel
    let kind: WKind
    let th: WTheme
    var body: some View {
        if let e = model.err[kind] { Text("⚠ " + e).font(.system(size: 10)).foregroundColor(th.muted).lineLimit(1) }
        if model.offline && model.err[kind] == nil && kind != .quick { Text("오프라인 · 이 맥의 동기화 폴더").font(.system(size: 10)).foregroundColor(th.orange).lineLimit(1) }
    }
}

func shortDate(_ d: String) -> String {
    guard d.count >= 10 else { return "" }
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "ko_KR")
    guard let x = f.date(from: String(d.prefix(10))) else { return "" }
    let c = Calendar.current
    let wd = "일월화수목금토".map { String($0) }[c.component(.weekday, from: x) - 1]
    return "\(c.component(.month, from: x))/\(c.component(.day, from: x)) \(wd)"
}
func shortDue(_ due: String, _ today: String) -> String {
    if due.isEmpty { return "" }
    if due == today { return "오늘" }
    if due < today { return "지남" }
    guard due.count >= 10, let m = Int(due.dropFirst(5).prefix(2)), let d = Int(due.dropFirst(8).prefix(2)) else { return due }
    return "\(m)/\(d)"
}
func dueColor(_ du: String, _ th: WTheme) -> Color { du == "오늘" ? th.orange : du == "지남" ? th.red : th.muted }

struct Pill: View {
    let text: String, on: Bool
    let th: WTheme
    var body: some View {
        Text(text).font(.system(size: 10)).foregroundColor(on ? th.ponT : th.poffT)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? th.pon : th.tile))
    }
}

// 빠른 추가: 노트 검색 줄 + 다섯 칸 (낮으면 이름을 빼고)
struct QuickW: View {
    @ObservedObject var model: DeskModel
    let th: WTheme
    let compact: Bool
    let items: [(AddKind, String, String, Color?)] = [(.note, "doc.text", "노트", nil), (.meeting, "person.2", "회의", nil), (.task, "checkmark.square", "할 일", nil), (.project, "target", "프로젝트", nil), (.event, "calendar.badge.plus", "일정", nil)]
    var body: some View {
        let cols: [Color] = [th.main, th.orange, th.green, th.blue, th.pink]
        VStack(spacing: compact ? 6 : 8) {
            Button { model.desk?.quickAdd(nil) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(th.muted)
                    Text("노트 검색").font(.system(size: 13)).foregroundColor(th.muted)
                    Spacer()
                }
                .padding(.horizontal, 12).frame(height: compact ? 28 : 34)
                .background(RoundedRectangle(cornerRadius: 10).fill(th.tile))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            HStack(spacing: 0) {
                ForEach(0..<items.count, id: \.self) { i in
                    Button { model.desk?.quickAdd(items[i].0) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: items[i].1).font(.system(size: compact ? 14 : 17)).foregroundColor(cols[i])
                                .frame(width: compact ? 30 : 38, height: compact ? 30 : 38)
                                .background(RoundedRectangle(cornerRadius: 10).fill(th.tile))
                            if !compact { Text(items[i].2).font(.system(size: 11)).foregroundColor(th.main) }
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .center)
    }
}

// 오늘: 오늘 일정 전부 → 내일 → 확인할 메일 (끌어서 넘김)
struct TodayW: View {
    @ObservedObject var model: DeskModel
    let th: WTheme
    var body: some View {
        let d = model.data[.today]
        let ev = ja(d, "todayItems").filter { js($0, "type") == "cal" }.sorted { js($0, "time") < js($1, "time") }
        let tm = ja(d, "tomorrowItems")
        VStack(alignment: .leading, spacing: 2) {
            WHead(left: "오늘", right: shortDate(js(d, "today")), th: th)
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(d == nil ? "–" : "\(ev.count)").font(.system(size: 22, weight: .medium)).foregroundColor(th.main)
                Text("일정").font(.system(size: 12)).foregroundColor(th.muted)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 3) {
                    if d != nil && ev.isEmpty { Text("오늘 일정 없음").font(.system(size: 12)).foregroundColor(th.muted) }
                    ForEach(0..<ev.count, id: \.self) { i in row(ev[i], th.pink) }
                    if d?["tomorrow"] != nil {
                        WHead(left: tm.isEmpty ? "내일" : "내일 · \(tm.count)", right: shortDate(js(d, "tomorrow")), th: th).padding(.top, 5)
                        if tm.isEmpty { Text("내일 일정 없음").font(.system(size: 12)).foregroundColor(th.muted) }
                        ForEach(0..<tm.count, id: \.self) { i in row(tm[i], th.accent) }
                    }
                    if ji(d, "mailCount") > 0 {
                        HStack(spacing: 7) { Circle().fill(th.blue).frame(width: 6, height: 6); Text("확인할 메일 \(ji(d, "mailCount"))").font(.system(size: 12)).foregroundColor(th.main) }
                            .padding(.top, 3).contentShape(Rectangle()).onTapGesture { model.desk?.openWeb("#view=home") }
                    }
                }
            }
            WErr(model: model, kind: .today, th: th)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    func row(_ x: [String: Any], _ dot: Color) -> some View {
        HStack(spacing: 7) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(js(x, "time").isEmpty ? "종일" : js(x, "time")).font(.system(size: 11)).foregroundColor(th.muted)
            Text(js(x, "text")).font(.system(size: 12)).foregroundColor(th.main).lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.desk?.openWeb("#view=calendar") }
    }
}

// 정리 (메인 맥): 상태 · 큰 줄 · 작은 줄 · CPU/GPU · 버튼 넷 (닿지 않으면 '다시 연결')
struct MacW: View {
    @ObservedObject var model: DeskModel
    let th: WTheme
    var body: some View {
        let d = model.data[.mac]
        let err = model.err[.mac]
        let stale = (d?["stale"] as? Bool) == true
        let ms = js(d, "state")
        let running = ms == "running"
        let fails = ji(d, "failCount")
        let failed = fails > 0 && !running && !stale && err == nil
        let now = Date().timeIntervalSince1970
        var state = "● 대기 중", sc = th.green, big = "", sub = "", sub2 = ""
        if model.checking { state = "● 확인 중"; sc = th.muted; big = "메인 맥을 찾는 중…" }
        else if let e = err { state = "● 연결 안 됨"; sc = th.red; big = "메인 맥에 닿지 않아요"; sub = e }
        else if d == nil { state = "●"; sc = th.muted; big = "불러오는 중…" }
        else if stale { state = "● 앱 꺼짐"; sc = th.muted; big = "라포 앱이 꺼져 있어요"; sub = js(d, "lastRun").isEmpty ? "" : "마지막 정리 " + js(d, "lastRun") }
        else if running {
            state = "● 정리 중"; sc = th.accent; big = js(d, "step")
            let st = jd(d, "runStartedAt"); let min = st > 0 ? Int(now - st) / 60 : -1
            sub = st <= 0 ? "" : hm(st) + " 시작 · " + (min < 1 ? "방금" : "\(min)분째")
        } else if failed {
            state = "● 정리 실패"; sc = th.red
            let since = mdhm(jd(d, "failSince"))
            big = (since.isEmpty ? "" : since + "부터 ") + "\(fails)번 실패"
            sub = js(d, "failReason").isEmpty ? "로그를 확인해 주세요" : js(d, "failReason")
            let ok = mdhm(jd(d, "lastOK")); sub2 = ok.isEmpty ? "" : "마지막 성공 " + ok
        } else if ms == "busy" { state = "● 바빠서 미룸"; sc = th.orange; big = "맥이 바빠서 잠시 미뤘어요"; sub = js(d, "busyReason") }
        else {
            let next = jd(d, "nextAt"), last = jd(d, "lastRunAt")
            big = next > now ? "다음 정리 " + hm(next) : (ms == "deferred" ? "정해진 시간에 몰아서 정리" : "카톡이 바뀌면 정리")
            if last > 0 { let m = Int(now - last) / 60; sub = "마지막 " + mdhm(last) + " · " + (m < 1 ? "방금" : m < 60 ? "\(m)분 전" : "\(m / 60)시간 전") + " · 문제 없음" }
        }
        if !model.macMsg.isEmpty { sub = model.macMsg }
        let name = js(d, "name")
        let acts = err == nil && !stale && d != nil && !model.checking
        let aw = (d?["keepAwake"] as? Bool) == true
        let dz = (d?["displayAsleep"] as? Bool) == true
        let ld = jo(d, "load")
        return VStack(alignment: .leading, spacing: 2) {
            WHead(left: name.isEmpty ? "정리" : "정리 · " + name, right: state, th: th, rightColor: sc)
            Text(big).font(.system(size: 16, weight: .bold)).foregroundColor(failed ? th.red : th.main).lineLimit(1).padding(.top, 3)
            if !sub.isEmpty { Text(sub).font(.system(size: 11)).foregroundColor(th.muted).lineLimit(1) }
            if !sub2.isEmpty { Text(sub2).font(.system(size: 11)).foregroundColor(th.muted).lineLimit(1) }
            if acts && !failed, let ld = ld {
                HStack(spacing: 10) {
                    bar("CPU", jd(ld, "cpu"), jd(ld, "cpuMax") > 0 ? jd(ld, "cpuMax") : 50)
                    bar("GPU", jd(ld, "gpu"), jd(ld, "gpuMax") > 0 ? jd(ld, "gpuMax") : 40)
                }.padding(.top, 5)
            }
            Spacer(minLength: 4)
            if acts {
                HStack(spacing: 6) {
                    btn(running ? "arrow.clockwise" : "arrow.clockwise", running ? "정리 중" : failed ? "다시 정리" : "지금 정리", running ? th.muted : th.accent, on: false) { if !running { model.desk?.macOp("run") } }
                    btn(failed ? "doc.text.magnifyingglass" : "mic", failed ? "로그 보기" : "녹취만", th.muted, on: false) {
                        if failed { model.desk?.openWeb("#view=mac") } else { model.desk?.macOp("runRecord") }
                    }
                    btn("display", dz ? "화면 꺼짐" : "화면 끄기", dz ? th.ponT : th.muted, on: dz) { model.desk?.macOp("displayOff") }
                    btn("cup.and.saucer", "잠 안 듦", aw ? th.ponT : th.muted, on: aw) { model.desk?.macOp(aw ? "awakeOff" : "awakeOn") }
                }
            } else if d != nil || err != nil {
                Button { model.desk?.retry() } label: {
                    HStack(spacing: 6) { Image(systemName: "arrow.clockwise"); Text(model.checking ? "확인 중…" : "다시 연결") }
                        .font(.system(size: 12)).foregroundColor(th.accent)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(th.tile)).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    func bar(_ n: String, _ v: Double, _ mx: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(v < 0 ? n : "\(n) \(Int(v.rounded()))%").font(.system(size: 10)).foregroundColor(th.muted)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(th.tile)
                    RoundedRectangle(cornerRadius: 2).fill(v > mx ? th.orange : th.green).frame(width: g.size.width * CGFloat(min(100, max(0, v)) / 100))
                }
            }.frame(height: 4)
        }
    }
    func btn(_ icon: String, _ label: String, _ col: Color, on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            VStack(spacing: 1) {
                Image(systemName: icon).font(.system(size: 14)).foregroundColor(col)
                Text(label).font(.system(size: 10)).foregroundColor(on ? th.ponT : th.muted).lineLimit(1)
            }
            .frame(maxWidth: .infinity).padding(.top, 5).padding(.bottom, 4)
            .background(RoundedRectangle(cornerRadius: 10).fill(on ? th.pon : th.tile)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

func hm(_ s: Double) -> String { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: Date(timeIntervalSince1970: s)) }
func mdhm(_ s: Double) -> String {
    if s <= 0 { return "" }
    let d = Date(timeIntervalSince1970: s)
    let f = DateFormatter(); f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M/d HH:mm"
    return f.string(from: d)
}

// 라포 홈: 할 일 (지남 → 오늘 → 마감 순, 체크하면 완료) + 최근 연락
struct HomeW: View {
    @ObservedObject var model: DeskModel
    let th: WTheme
    var body: some View {
        let d = model.data[.home]
        let today = js(d, "today")
        let open = ja(d, "taskItems").filter { js($0, "status") == " " }.sorted { a, b in
            let x = js(a, "due"), y = js(b, "due")
            if x.isEmpty != y.isEmpty { return !x.isEmpty }
            return x != y ? x < y : js(a, "time") < js(b, "time")
        }
        let late = open.filter { !js($0, "due").isEmpty && js($0, "due") < today }.count
        let now = open.filter { js($0, "due") == today }.count
        let people = recent(d)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("라포 홈").font(.system(size: 11)).foregroundColor(th.muted)
                Spacer()
                if d != nil {
                    Text("할 일 \(open.count)").font(.system(size: 11)).foregroundColor(th.main)
                    if late > 0 { Text("· 지남 \(late)").font(.system(size: 11)).foregroundColor(th.red) }
                    if now > 0 { Text("· 오늘 \(now)").font(.system(size: 11)).foregroundColor(th.orange) }
                }
                Button { model.desk?.refresh(.home) } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11)).foregroundColor(th.muted) }.buttonStyle(.plain).padding(.leading, 4)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    if d != nil && open.isEmpty { Text("남은 할 일이 없어요").font(.system(size: 12)).foregroundColor(th.muted) }
                    ForEach(0..<open.count, id: \.self) { i in
                        let t = open[i]
                        HStack(spacing: 8) {
                            Button { model.desk?.doneTask(js(t, "key")) } label: {
                                RoundedRectangle(cornerRadius: 4).stroke(th.accent, lineWidth: 1.5).frame(width: 14, height: 14).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Text(js(t, "text")).font(.system(size: 13)).foregroundColor(th.main).lineLimit(1)
                                .onTapGesture { model.desk?.openWeb("#view=tasks") }
                            Spacer(minLength: 4)
                            let du = shortDue(js(t, "due"), today)
                            if !du.isEmpty { Text(du).font(.system(size: 11)).foregroundColor(dueColor(du, th)) }
                        }
                    }
                    if !people.isEmpty {
                        Text("최근 연락").font(.system(size: 11)).foregroundColor(th.muted).padding(.top, 6)
                        HStack(spacing: 14) {
                            ForEach(0..<people.count, id: \.self) { i in
                                HStack(spacing: 5) {
                                    Image(systemName: people[i].2 ? "phone" : "message").font(.system(size: 11)).foregroundColor(th.muted)
                                    Text(people[i].0).font(.system(size: 12)).foregroundColor(th.main).lineLimit(1)
                                    Text(people[i].1).font(.system(size: 11)).foregroundColor(th.muted)
                                }
                            }
                        }.onTapGesture { model.desk?.openWeb("#view=people") }
                    }
                }
            }
            WErr(model: model, kind: .home, th: th)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    /** 최근에 사람과 주고받은 것 둘 (이름, 언제, 통화인지) */
    func recent(_ d: [String: Any]?) -> [(String, String, Bool)] {
        var out: [(String, String, Bool)] = []
        var seen = Set<String>()
        let today = js(d, "today")
        for x in ja(d, "recent") where out.count < 2 {
            let k = js(x, "kind")
            guard k == "call" || k == "kakao" else { continue }
            var n = js(x, "title")
            n = k == "call" ? n.replacingOccurrences(of: "\\s·\\s[\\d/]+$", with: "", options: .regularExpression)
                            : n.replacingOccurrences(of: "\\s\\d{4}-\\d{2}$", with: "", options: .regularExpression)
            guard !n.isEmpty, seen.insert(n).inserted else { continue }
            let w = js(x, "when")
            let day = String(w.prefix(10))
            let when = day == today ? String(w.dropFirst(11).prefix(5)) : shortDue(day, "0000-00-00")
            out.append((n, when, k == "call"))
        }
        return out
    }
}

// PARA: 노트(진행 중 → 시작 전, 마감 가까운 순) 전부 → 진행 중 프로젝트 전부 (끌어서 넘김)
struct ParaW: View {
    @ObservedObject var model: DeskModel
    let th: WTheme
    var body: some View {
        let p = model.data[.para]
        let today = js(p, "today")
        let board = jo(p, "board")
        var notes: [([String: Any], String)] = []
        for st in ["진행 중", "시작 전"] {
            let l = ja(board, st).filter { js($0, "type") == "note" }.sorted { a, b in
                let x = js(a, "end"), y = js(b, "end")
                if x.isEmpty != y.isEmpty { return !x.isEmpty }
                return x < y
            }
            notes += l.map { ($0, st) }
        }
        let projects = ja(p, "doing").filter { (($0["type"] as? String) ?? "project") == "project" }
        return VStack(alignment: .leading, spacing: 3) {
            WHead(left: "PARA", right: p == nil ? "" : "노트 \(notes.count) · 프로젝트 \(projects.count)", th: th)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    if p != nil && notes.isEmpty && projects.isEmpty {
                        Text("진행 중이거나 시작 전인 노트·프로젝트가 없어요").font(.system(size: 12)).foregroundColor(th.muted)
                    }
                    if !notes.isEmpty { Text("노트").font(.system(size: 11)).foregroundColor(th.muted).padding(.top, 2) }
                    ForEach(0..<notes.count, id: \.self) { i in
                        let (x, st) = notes[i]
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text").font(.system(size: 12)).foregroundColor(th.muted)
                            Text(js(x, "name")).font(.system(size: 13)).foregroundColor(th.main).lineLimit(1)
                            Spacer(minLength: 4)
                            let du = shortDue(js(x, "end"), today)
                            if !du.isEmpty { Text(du).font(.system(size: 11)).foregroundColor(dueColor(du, th)) }
                            Pill(text: st, on: st.contains("진행"), th: th)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { model.desk?.openNote(js(x, "path")) }
                    }
                    if !projects.isEmpty { Text("프로젝트").font(.system(size: 11)).foregroundColor(th.muted).padding(.top, 5) }
                    ForEach(0..<projects.count, id: \.self) { i in
                        let x = projects[i]
                        HStack(spacing: 8) {
                            Image(systemName: "target").font(.system(size: 12)).foregroundColor(th.blue)
                            Text(js(x, "name")).font(.system(size: 13)).foregroundColor(th.main).lineLimit(1)
                            Spacer(minLength: 4)
                            Pill(text: (x["progress"] as? NSNumber).map { "\($0.intValue)%" } ?? "진행 중", on: true, th: th)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { model.desk?.openNote(js(x, "path")) }
                    }
                }
            }
            WErr(model: model, kind: .para, th: th)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}


// MARK: - 편집 모드

let editPurple = Color(red: 0xB4 / 255, green: 0xA2 / 255, blue: 0xFF / 255)

/** 편집 중 위젯 위에 덮는 것: 점선 테두리 · 왼쪽 위 − (빼기) · 오른쪽 위 칸 수 · 오른쪽 아래 둥근 손잡이(크기). 가운데를 끌면 옮긴다. */
struct EditOverlay: View {
    let kind: WKind
    let size: CGSize
    let desk: DeskWidgets?
    var body: some View {
        let (c, r) = WGrid.cells(size, kind)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.black.opacity(0.18))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { _ in desk?.drag(kind, resize: false) }
                    .onEnded { _ in desk?.drag(kind, resize: false, end: true) })
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(editPurple, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .allowsHitTesting(false)
            Button { desk?.close(kind) } label: {
                ZStack {
                    Circle().fill(Color(red: 0.89, green: 0.26, blue: 0.26))
                    Rectangle().fill(.white).frame(width: 9, height: 2).cornerRadius(1)
                }
                .frame(width: 20, height: 20)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            }
            .buttonStyle(.plain)
            .help("위젯 빼기")
            .offset(x: 7, y: 7)
            Text("\(c)×\(r)")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.55)))
                .frame(width: size.width - 10, alignment: .trailing)
                .offset(y: 8)
                .allowsHitTesting(false)
            CornerGrip()
                .stroke(editPurple, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { _ in desk?.drag(kind, resize: true) }
                    .onEnded { _ in desk?.drag(kind, resize: true, end: true) })
                .help("끌어서 크기 바꾸기")
                .offset(x: size.width - 30, y: size.height - 30)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/** 위젯의 둥근 오른쪽 아래 모서리(반지름 18)를 따라 휘어진 손잡이 */
struct CornerGrip: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let rad: CGFloat = 13, c = CGPoint(x: r.maxX - 18, y: r.maxY - 18)
        p.addArc(center: c, radius: rad, startAngle: .degrees(5), endAngle: .degrees(85), clockwise: false)
        return p
    }
}

/** 편집 중 화면 아래 가운데: 위젯 추가 막대 */
struct EditTray: View {
    @ObservedObject var model: DeskModel
    var body: some View {
        let desk = model.desk
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("위젯 추가").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                Text("끌어서 옮기고 · 모서리로 크기 · − 로 빼기").font(.system(size: 11.5)).foregroundColor(.white.opacity(0.55))
                Spacer()
                Button { desk?.setEditing(false) } label: {
                    Text("완료").font(.system(size: 12.5, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        .background(Capsule().fill(Color(red: 0x6A / 255, green: 0x4F / 255, blue: 0xE0 / 255)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
            }
            HStack(spacing: 10) {
                ForEach(WKind.allCases, id: \.self) { k in
                    let on = desk?.isOn(k) ?? false
                    let cs = desk?.cells(k) ?? k.cells
                    Button { if !on { desk?.toggle(k) } } label: {
                        VStack(spacing: 5) {
                            Image(systemName: k.symbol).font(.system(size: 19, weight: .regular)).foregroundColor(on ? .white : editPurple)
                            Text(k.title).font(.system(size: 12, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                            Text(on ? "✓ 있음" : "+ \(cs.0)×\(cs.1)").font(.system(size: 10.5).monospacedDigit())
                                .foregroundColor(on ? .white.opacity(0.6) : editPurple)
                        }
                        .frame(maxWidth: .infinity).frame(height: 86)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(on ? 0.05 : 0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(on ? 0.04 : 0.12), lineWidth: 1))
                        .opacity(on ? 0.5 : 1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(on)
                    .help(on ? "이미 바탕화면에 있어요" : "바탕화면에 더하기")
                }
            }
        }
        .padding(16)
        .frame(width: 600, height: 168)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(red: 28 / 255, green: 28 / 255, blue: 34 / 255).opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .id(model.tick)
    }
}
