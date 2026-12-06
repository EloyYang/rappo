// Rappo 노치 패널 — 화면 위쪽 가운데(노치가 있는 맥은 노치)에 마우스를 잠깐 올리면 아래로 펼쳐진다.
// - 폴더: 고정해 둔 폴더의 파일을 보고 열기·훑어보기·공유·옮기기·이름 바꾸기·휴지통, 끌어서 다른 앱으로
// - 추가: 입력칸 하나로 노트·회의·할 일·프로젝트(옵시디언 라포 플러그인의 obsidian://rappo-add)와 캘린더 일정(EventKit)
// 설정: UserDefaults notchOn(기본 켬) · notchPins(고정 폴더 경로) · notchRecent(최근 만든 것)
import Cocoa
import SwiftUI
import EventKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - 창

// 시험용 기록 (defaults write app.rappo.mac notchDebug -bool true 일 때만) → ~/Library/Logs/Rappo-notch.log
func notchLog(_ m: String) {
    guard UserDefaults.standard.bool(forKey: "notchDebug") else { return }
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    let line = f.string(from: Date()) + " " + m + "\n"
    let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Rappo-notch.log")
    if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.data(using: .utf8)!.write(to: u) }
}

final class NotchPanel: NSPanel {
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown || e.type == .leftMouseUp {
            notchLog("\(e.type == .leftMouseDown ? "down" : "up  ") loc=\(Int(e.locationInWindow.x)),\(Int(e.locationInWindow.y)) clicks=\(e.clickCount) key=\(isKeyWindow) ignores=\(ignoresMouseEvents)")
        }
        super.sendEvent(e)
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // 기본은 메뉴 막대 아래로 밀어 내린다 — 노치·메뉴 막대 자리에 그대로 두기
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class HoverHost<V: View>: NSHostingView<V> {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?
    required init(rootView: V) { super.init(rootView: rootView) }
    @MainActor required init?(coder: NSCoder) { fatalError() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a); area = a
    }
    override func mouseEntered(with e: NSEvent) { super.mouseEntered(with: e); onEnter?() }
    override func mouseExited(with e: NSEvent) { super.mouseExited(with: e); onExit?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class NotchController {
    let model: NotchModel
    private var panels: [(panel: NotchPanel, screen: NSScreen, id: Int)] = []
    private var dwell: Timer?
    private var closer: Timer?
    private var shrink: DispatchWorkItem?
    private var keyMonitor: Any?
    private var mouseGlobal: Any?
    private var mouseLocal: Any?
    private var screenObs: Any?
    private var poll: Timer?
    private var hoverID = -1        // 지금 마우스가 올라가 있는 노치 자리·패널 (-1 = 없음)
    static var enabled: Bool { UserDefaults.standard.object(forKey: "notchOn") as? Bool ?? true }
    // 열고 닫는 빠르기
    static let openDelay = 0.06     // 메뉴 막대를 스쳐 지나갈 때 열리지 않을 만큼만
    static let closeDelay = 0.12
    static let pad: CGFloat = 40    // 펼친 창 둘레 여유 (그림자 자리)

    init(app: AppDelegate) {
        model = NotchModel(app: app)
        model.controller = self
    }

    func apply() { NotchController.enabled ? start() : stop() }

    func start() {
        build()
        if screenObs == nil {
            screenObs = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self, NotchController.enabled else { return }
                self.build()
            }
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.key(e) ?? e }
        }
        // 마우스가 움직일 때마다 바로 본다 (권한 필요 없음). 파일을 끌고 올라와도 열린다.
        if mouseGlobal == nil {
            mouseGlobal = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in self?.track() }
            mouseLocal = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in self?.track(); return e }
        }
        // 놓친 움직임 대비 (가볍다: 점이 사각형 안인지만)
        if poll == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.track() }
            RunLoop.main.add(t, forMode: .common)
            poll = t
        }
    }

    func stop() {
        collapse(animated: false)
        for p in panels { p.panel.orderOut(nil) }
        panels = []
        if let o = screenObs { NotificationCenter.default.removeObserver(o); screenObs = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseGlobal { NSEvent.removeMonitor(m); mouseGlobal = nil }
        if let m = mouseLocal { NSEvent.removeMonitor(m); mouseLocal = nil }
        poll?.invalidate(); poll = nil; hoverID = -1
    }

    // 메뉴 막대 높이 · 노치 폭
    static func barHeight(_ s: NSScreen) -> CGFloat {
        if #available(macOS 12, *), s.safeAreaInsets.top > 0 { return s.safeAreaInsets.top }
        let h = s.frame.maxY - s.visibleFrame.maxY
        return h > 10 && h < 60 ? h : 24
    }
    static func notchWidth(_ s: NSScreen) -> CGFloat? {
        if #available(macOS 12, *), s.safeAreaInsets.top > 0,
           let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return s.frame.width - l.width - r.width
        }
        return nil
    }
    // 마우스를 대면 열리는 자리: 노치(없으면 화면 위쪽 가운데 200pt), 메뉴 막대 높이
    static func zone(_ s: NSScreen) -> NSRect {
        let h = barHeight(s), w = notchWidth(s) ?? 200
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h)
    }
    // 접혀 있을 때 창: 보이지 않고 마우스도 통과 (잠깐 알림이 뜰 때만 그만큼)
    func idleFrame(_ s: NSScreen) -> NSRect {
        let z = NotchController.zone(s)
        let w = model.toast == nil ? z.width : max(z.width, 280)
        return NSRect(x: s.frame.midX - w / 2, y: z.minY, width: w, height: z.height)
    }
    // 펼쳤을 때 창: 가장 큰 패널 + 그림자 여유. 창 크기는 그대로 두고 안의 패널만 움직인다 (부드럽게)
    func fullFrame(_ s: NSScreen) -> NSRect {
        let w = NotchModel.maxSize.width + NotchController.pad * 2, h = NotchModel.maxSize.height + NotchController.pad
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h)
    }
    // 지금 보이는 패널의 실제 자리 (마우스가 안에 있는지 볼 때)
    func panelRect(_ s: NSScreen) -> NSRect {
        let z = model.openSize
        return NSRect(x: s.frame.midX - z.width / 2, y: s.frame.maxY - z.height, width: z.width, height: z.height)
    }

    private func build() {
        for p in panels { p.panel.orderOut(nil) }
        panels = []
        model.expanded = false; model.screenID = -1
        for (i, s) in NSScreen.screens.enumerated() {
            let p = NotchPanel(contentRect: fullFrame(s), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            p.isMovable = false
            p.hidesOnDeactivate = false
            p.isFloatingPanel = true
            p.isReleasedWhenClosed = false
            p.ignoresMouseEvents = true                 // 접혀 있을 땐 메뉴 막대를 가리지 않게
            p.acceptsMouseMovedEvents = true
            p.contentView = HoverHost(rootView: NotchRoot(model: model, id: i, zone: NotchController.zone(s).size))
            p.orderFrontRegardless()
            panels.append((p, s, i))
        }
    }

    private func track() {
        let m = NSEvent.mouseLocation
        var now = -1
        for p in panels {
            let hit = model.expanded && model.screenID == p.id
                ? panelRect(p.screen).insetBy(dx: -6, dy: -6)
                : NotchController.zone(p.screen).insetBy(dx: -4, dy: -3)
            if hit.contains(m) { now = p.id; break }
        }
        guard now != hoverID else { return }
        let old = hoverID
        hoverID = now
        if old >= 0 { exited(old) }
        if now >= 0 { entered(now) }
    }

    private func entered(_ id: Int) {
        closer?.invalidate(); closer = nil
        if model.expanded && model.screenID == id { return }
        if let p = panels.first(where: { $0.id == id }), NotchController.fullScreen(on: p.screen), !NotchController.dragging { return }
        dwell?.invalidate()
        dwell = Timer.scheduledTimer(withTimeInterval: NotchController.openDelay, repeats: false) { [weak self] _ in
            guard let self = self, self.hoverID == id else { return }
            self.expand(id)
        }
    }
    private func exited(_ id: Int) {
        dwell?.invalidate(); dwell = nil
        guard model.expanded, model.screenID == id else { return }
        closer?.invalidate()
        closer = Timer.scheduledTimer(withTimeInterval: NotchController.closeDelay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.model.holdOpen { return }              // 입력 중·이름 바꾸는 중·메뉴가 열려 있으면 그대로
            if self.hoverID == id { return }
            self.collapse()
        }
    }

    /** 맥 위젯에서: 마우스가 있는 화면의 노치를 '추가'(그 종류) 또는 '폴더' 검색으로 연다. 노치를 꺼 두었으면 false. */
    func openAdd(_ k: AddKind?) -> Bool {
        let m = NSEvent.mouseLocation
        guard let p = panels.first(where: { NSMouseInRect(m, $0.screen.frame, false) }) ?? panels.first else { return false }
        if let k = k, model.kinds.contains(k) { model.kind = k }
        expand(p.id, tab: k == nil ? 0 : 1)
        if k == nil { model.searchFocus += 1 }
        return true
    }

    func expand(_ id: Int, tab: Int? = nil) {
        notchLog("expand \(id)")
        guard let p = panels.first(where: { $0.id == id }) else { return }
        if model.expanded, model.screenID != id { collapse(animated: false) }
        shrink?.cancel(); shrink = nil
        if let t = tab { model.tab = t }
        model.screenID = id
        model.topInset = NotchController.barHeight(p.screen)
        if model.items.isEmpty { model.refresh() }
        if model.isClient {
            if model.kind == .meeting { model.kind = .note }
            model.loadRemote()
        }
        // 창은 늘 그 크기 그대로(투명) — 안의 검은 패널만 노치 자리 가운데에서 스프링으로 펼쳐진다
        p.panel.ignoresMouseEvents = false
        p.panel.makeKey()
        withAnimation(NotchController.openAnim) { model.expanded = true }
        // 파일 목록은 펼쳐진 뒤에 새로 (움직이는 동안 목록이 바뀌면 끊겨 보인다)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self, self.model.expanded else { return }
            self.model.refresh()
        }
    }
    // 그 화면을 앞 앱의 창이 통째로 덮고 있으면(전체 화면 게임·영상·발표) 열지 않는다
    static var dragging: Bool { NSEvent.pressedMouseButtons & 1 == 1 }
    static func fullScreen(on s: NSScreen) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid(),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let mainH = NSScreen.screens.first?.frame.height ?? s.frame.height
        // NSScreen 좌표(아래가 0) → CG 좌표(위가 0)
        let f = s.frame
        let cg = CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == front.processIdentifier,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if abs(r.minX - cg.minX) < 1 && abs(r.minY - cg.minY) < 1 && r.width >= cg.width - 1 && r.height >= cg.height - 1 { return true }
        }
        return false
    }
    static let openAnim = Animation.spring(response: 0.36, dampingFraction: 0.84)
    static let closeAnim = Animation.spring(response: 0.28, dampingFraction: 1)

    func collapse(animated: Bool = true) {
        notchLog("collapse")
        closer?.invalidate(); closer = nil
        guard model.expanded, let p = panels.first(where: { $0.id == model.screenID }) else { model.expanded = false; return }
        model.renaming = nil
        model.menuOpen = false
        if model.renamingPin != nil { model.commitPinRename() }
        if model.editingPins { model.editingPins = false; model.savePins() }
        p.panel.ignoresMouseEvents = true
        if animated {
            withAnimation(NotchController.closeAnim) { model.expanded = false }
        } else {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { model.expanded = false }
        }
        p.panel.resignKey()
        // 닫히는 움직임이 끝난 뒤 '어느 화면' 표시를 지운다
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.model.expanded, self.model.screenID == p.id else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { self.model.screenID = -1 }
        }
        shrink = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0.4 : 0), execute: work)
    }

    // 탭·종류가 바뀌면: 창은 그대로, 패널 크기만 SwiftUI 가 움직인다 (NotchModel.openSize)
    func resize() {}
    // 잠깐 알림이 뜨고 질 때 접힌 창 크기
    func refitPills() {}

    private func key(_ e: NSEvent) -> NSEvent? {
        guard model.expanded, let w = e.window, panels.contains(where: { $0.panel === w }) else { return e }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let typing = (w.firstResponder as? NSTextView)?.isFieldEditor == true
        if typing && model.tab == 0 && [49, 36, 51].contains(e.keyCode) {
            if e.keyCode == 36, model.renaming == nil, model.renamingPin == nil, let first = model.shown.first { model.selected = first.url; model.open(first.url); return nil }
            return e
        }
        switch e.keyCode {
        case 53:                                           // esc
            if model.renaming != nil { model.renaming = nil; return nil }
            if model.renamingPin != nil { model.renamingPin = nil; return nil }
            if model.editingPins { model.toggleEditPins(); return nil }
            if model.tab == 0 && !model.query.isEmpty { model.query = ""; return nil }
            collapse(); return nil
        case 48:                                           // tab: 추가 종류 바꾸기
            if model.tab == 1 { model.cycleKind(back: mods.contains(.shift)); return nil }
            return e
        case 49:                                           // space: 훑어보기
            if model.tab == 0 && model.renaming == nil && model.selected != nil { model.quickLook(); return nil }
            return e
        case 51:                                           // ⌘⌫: 휴지통
            if model.tab == 0 && mods == .command && model.renaming == nil { model.trash(); return nil }
            return e
        case 36:                                           // ↩ (폴더): 열기
            if model.tab == 0 && model.renaming == nil, let s = model.selected { model.open(s); return nil }
            return e
        case 3:                                            // ⌘F: 이 폴더에서 찾기
            if model.tab == 0 && mods == .command { model.searchFocus += 1; return nil }
            return e
        case 18, 19:                                       // ⌘1 · ⌘2
            if mods == .command { model.setTab(e.keyCode == 18 ? 0 : 1); return nil }
            return e
        default: return e
        }
    }
}

// MARK: - 데이터

struct FileItem: Identifiable, Equatable {
    let url: URL
    let isDir: Bool
    let date: Date
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum AddKind: Int, CaseIterable {
    case note, meeting, task, project, event
    var label: String { ["노트", "회의", "할 일", "프로젝트", "일정"][rawValue] }
    var symbol: String { ["doc.text.fill", "waveform", "checkmark", "shippingbox.fill", "calendar"][rawValue] }
    var color: Color {
        [Color(red: 1, green: 0.84, blue: 0.04), Color(red: 1, green: 0.41, blue: 0.38), Color(red: 0.2, green: 0.84, blue: 0.29),
         Color(red: 0.39, green: 0.82, blue: 1), Color(red: 1, green: 0.62, blue: 0.04)][rawValue]
    }
    var placeholder: String {
        ["새 노트 제목", "회의 이름 — ↩ 하면 녹음을 시작해요", "할 일 — 예: 금요일까지 서류 내기", "프로젝트 이름", "예: 내일 오후 3시 치과"][rawValue]
    }
}

final class NotchModel: ObservableObject {
    weak var app: AppDelegate?
    weak var controller: NotchController?
    @Published var expanded = false
    @Published var screenID = -1
    @Published var tab = 0
    @Published var toast: String? = nil
    @Published var busy = false
    // 폴더
    @Published var pins: [URL] = []
    @Published var place: URL? = nil          // nil = 최근 항목
    @Published var stack: [URL] = []          // 하위 폴더로 들어간 길
    @Published var items: [FileItem] = []
    @Published var total = 0
    @Published var loading = false
    @Published var selected: URL? = nil
    @Published var renaming: URL? = nil
    @Published var renameText = ""
    @Published var menuOpen = false
    @Published var icons: [URL: NSImage] = [:]
    // 추가
    @Published var kind: AddKind = .note
    @Published var text = ""
    @Published var recent: [[String: String]] = []
    @Published var addError: String? = nil
    @Published var notePlace = ""             // 노트 저장할 곳 ("" = Inbox, "1. Projects/X", "2. Areas/Y")
    @Published var meetPlace = ""
    // 폴더 목록 편집
    @Published var editingPins = false
    @Published var pinNames: [String: String] = [:]   // 경로 → 내가 붙인 이름
    @Published var renamingPin: URL? = nil
    @Published var pinText = ""
    var dragPin: URL? = nil             // 회의를 이어 둘 프로젝트·영역 ("" = 연결 안 함)
    @Published var calID = ""                 // 일정 넣을 캘린더 ("" = 라포 설정의 캘린더)
    // 폴더 안 찾기
    @Published var query = ""
    @Published var searchFocus = 0
    var shown: [FileItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.name.precomposedStringWithCanonicalMapping.localizedCaseInsensitiveContains(q.precomposedStringWithCanonicalMapping) }
    }
    private var toastTimer: Timer?
    private var loadSeq = 0

    init(app: AppDelegate) {
        self.app = app
        let ud = UserDefaults.standard
        if let saved = ud.stringArray(forKey: "notchPins") {
            pins = saved.map { URL(fileURLWithPath: $0) }
        } else {
            let fm = FileManager.default
            var d: [URL] = [.downloadsDirectory, .desktopDirectory, .documentDirectory].compactMap { fm.urls(for: $0, in: .userDomainMask).first }
            let inbox = URL(fileURLWithPath: app.s?.vaultDir ?? "").appendingPathComponent("0. Inbox")
            if fm.fileExists(atPath: inbox.path) { d.append(inbox) }
            pins = d
            savePins()
        }
        place = pins.first
        recent = (ud.array(forKey: "notchRecent") as? [[String: String]]) ?? []
        notePlace = ud.string(forKey: "notchNotePlace") ?? ""
        meetPlace = ud.string(forKey: "notchMeetPlace") ?? ""
        pinNames = (ud.dictionary(forKey: "notchPinNames") as? [String: String]) ?? [:]
        calID = ud.string(forKey: "notchCalId") ?? ""
        let fm = FileManager.default
        if !notePlace.isEmpty && !fm.fileExists(atPath: (vaultDir as NSString).appendingPathComponent(notePlace)) { notePlace = "" }
        if !meetPlace.isEmpty && !fm.fileExists(atPath: (vaultDir as NSString).appendingPathComponent(meetPlace)) { meetPlace = "" }
    }

    // 패널 크기 (탭·종류마다) — 창은 maxSize 로 두고 이 크기만 움직인다
    // 메뉴 막대(노치) 높이 — 이 줄 안을 누르면 메뉴 막대가 클릭을 가져가서, 버튼은 모두 이 아래에 둔다
    @Published var topInset: CGFloat = 30
    static let maxSize = CGSize(width: 740, height: 444 + 44)     // 창 크기 (메뉴 막대가 더 높은 노치 맥북까지)
    var openSize: CGSize {
        let extra = topInset - 4
        return tab == 0 ? CGSize(width: 740, height: 424 + extra) : CGSize(width: 580, height: (kind == .event || kind == .task ? 262 : 236) + extra)
    }
    var holdOpen: Bool { renaming != nil || renamingPin != nil || menuOpen || (tab == 1 && !text.isEmpty) || (tab == 0 && !query.isEmpty) }
    var dir: URL? { stack.last ?? place }
    var vaultDir: String { app?.s?.vaultDir ?? "" }

    func setTab(_ t: Int) {
        notchLog("setTab \(t) (was \(tab))")
        guard t != tab else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { tab = t }
        controller?.resize()
        if t == 0 { refresh() }
    }
    // 접속 맥(메인 맥에 붙어서 쓰는 맥): 추가는 메인 맥 서버로. 회의 녹음은 아직 메인 맥에서만
    var isClient: Bool { app?.isClient == true }
    var kinds: [AddKind] { isClient ? AddKind.allCases.filter { $0 != .meeting } : AddKind.allCases }
    @Published var remoteProjects: [String] = []
    @Published var remoteAreas: [String] = []
    @Published var remoteCals: [(id: String, title: String)] = []
    @Published var sending = false
    func loadRemote() {
        guard isClient, let c = app?.client else { return }
        c.call("GET", "/api/paranames") { [weak self] j, _ in
            guard let self = self, let j = j else { return }
            self.remoteProjects = j["projects"] as? [String] ?? self.remoteProjects
            self.remoteAreas = j["areas"] as? [String] ?? self.remoteAreas
        }
        c.call("GET", "/api/calendar") { [weak self] j, _ in
            guard let self = self, let cs = j?["calendars"] as? [[String: Any]] else { return }
            self.remoteCals = cs.compactMap { d in (d["id"] as? String).map { (id: $0, title: d["title"] as? String ?? "") } }
        }
    }
    func cycleKind(back: Bool) {
        let all = kinds
        let cur = all.firstIndex(of: kind) ?? 0
        let i = (cur + (back ? all.count - 1 : 1)) % all.count
        let wasEvent = kind == .event
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { kind = all[i]; addError = nil }
        if wasEvent != (kind == .event) { controller?.resize() }
    }
    func pick(_ k: AddKind) {
        let wasEvent = kind == .event
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { kind = k; addError = nil }
        if wasEvent != (k == .event) { controller?.resize() }
    }

    func savePins() { UserDefaults.standard.set(pins.map { $0.path }, forKey: "notchPins") }

    func label(_ u: URL) -> String {
        if let n = pinNames[u.path], !n.isEmpty { return n }
        return defaultLabel(u)
    }
    func defaultLabel(_ u: URL) -> String {
        let fm = FileManager.default
        if u == fm.urls(for: .downloadsDirectory, in: .userDomainMask).first { return "다운로드" }
        if u == fm.urls(for: .desktopDirectory, in: .userDomainMask).first { return "데스크탑" }
        if u == fm.urls(for: .documentDirectory, in: .userDomainMask).first { return "문서" }
        if u.path == vaultDir + "/0. Inbox" { return "노트 Inbox" }
        return fm.displayName(atPath: u.path)
    }
    func symbol(_ u: URL) -> String {
        switch defaultLabel(u) {
        case "다운로드": return "arrow.down.circle"
        case "데스크탑": return "menubar.dock.rectangle"
        case "문서": return "doc"
        case "노트 Inbox": return "tray"
        default: return "folder"
        }
    }

    // MARK: 목록
    func refresh() {
        loadSeq += 1
        let seq = loadSeq
        let target = dir, pinsNow = pins
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .addedToDirectoryDateKey, .isPackageKey]
            func list(_ d: URL) -> [FileItem] {
                let urls = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
                return urls.map { u in
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    let isDir = (v?.isDirectory ?? false) && !(v?.isPackage ?? false)
                    return FileItem(url: u, isDir: isDir, date: v?.addedToDirectoryDate ?? v?.contentModificationDate ?? .distantPast)
                }
            }
            var all: [FileItem]
            if let d = target { all = list(d) }
            else { all = pinsNow.filter { !$0.path.hasPrefix("/Volumes/") }.flatMap { list($0) }.filter { !$0.isDir } }
            all.sort { $0.date > $1.date }
            let count = all.count
            let shown = Array(all.prefix(target == nil ? 36 : 120))
            DispatchQueue.main.async {
                guard seq == self.loadSeq else { return }
                self.items = shown; self.total = count; self.loading = false
                if let s = self.selected, !shown.contains(where: { $0.url == s }) { self.selected = nil }
                self.loadIcons(shown)
            }
        }
    }
    func loadIcons(_ list: [FileItem]) {
        for it in list where icons[it.url] == nil {
            icons[it.url] = NSWorkspace.shared.icon(forFile: it.url.path)
            guard !it.isDir else { continue }
            let ext = it.url.pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "heic", "gif", "tiff", "webp", "pdf", "mov", "mp4"].contains(ext) else { continue }
            let req = QLThumbnailGenerator.Request(fileAt: it.url, size: CGSize(width: 64, height: 64),
                                                   scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
                guard let img = rep?.nsImage else { return }
                DispatchQueue.main.async { self.icons[it.url] = img }
            }
        }
    }
    func go(_ pin: URL?) { place = pin; stack = []; selected = nil; query = ""; refresh() }
    func enter(_ u: URL) { stack.append(u); selected = nil; query = ""; refresh() }
    func up(to i: Int) { stack = Array(stack.prefix(i)); selected = nil; query = ""; refresh() }

    // MARK: 파일 일
    func open(_ u: URL) {
        if let it = items.first(where: { $0.url == u }), it.isDir { enter(u); return }
        NSWorkspace.shared.open(u)
        controller?.collapse()
    }
    func reveal(_ u: URL) { NSWorkspace.shared.activateFileViewerSelecting([u]); controller?.collapse() }
    func quickLook() {
        guard let u = selected else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        p.arguments = ["-p", u.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
    func trash(_ u: URL? = nil) {
        guard let u = u ?? selected else { return }
        do {
            try FileManager.default.trashItem(at: u, resultingItemURL: nil)
            selected = nil
            show("휴지통으로 옮겼어요")
        } catch { show("옮기지 못했어요") }
        refresh()
    }
    func startRename(_ u: URL) { renameText = u.lastPathComponent; renaming = u; selected = u }
    func commitRename() {
        guard let u = renaming else { return }
        renaming = nil
        let name = renameText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        guard !name.isEmpty, name != u.lastPathComponent else { return }
        let dst = u.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dst.path) { show("같은 이름이 있어요"); return }
        do { try FileManager.default.moveItem(at: u, to: dst); selected = dst } catch { show("이름을 바꾸지 못했어요") }
        refresh()
    }
    // 같은 디스크면 옮기고, 다른 디스크(NAS 등)면 복사 — Finder 와 같은 규칙
    @discardableResult
    func transfer(_ src: URL, into folder: URL, forceMove: Bool = false) -> Bool {
        guard src.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL, src != folder else { return false }
        let fm = FileManager.default
        var dst = folder.appendingPathComponent(src.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: dst.path) {
            let ext = src.pathExtension, stem = src.deletingPathExtension().lastPathComponent
            dst = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"); n += 1
        }
        let vol = { (u: URL) in (try? u.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) as? NSObject }
        let same = forceMove || (vol(src) != nil && vol(src) == vol(folder))
        do {
            if same { try fm.moveItem(at: src, to: dst) } else { try fm.copyItem(at: src, to: dst) }
            show(same ? "\(label(folder))(으)로 옮겼어요" : "\(label(folder))에 복사했어요")
            return true
        } catch { show("옮기지 못했어요"); return false }
    }
    func moveSelected(to folder: URL) {
        guard let u = selected else { return }
        transfer(u, into: folder, forceMove: true)
        refresh()
    }
    func drop(_ providers: [NSItemProvider], into folder: URL?) -> Bool {
        guard let folder = folder ?? dir else { return false }
        var any = false
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            any = true
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url else { return }
                DispatchQueue.main.async { self.transfer(url, into: folder); self.refresh() }
            }
        }
        return any
    }
    // 폴더를 왼쪽 목록 빈 곳에 끌어다 놓으면 목록에 추가
    func pinDrop(_ providers: [NSItemProvider]) -> Bool {
        var any = false
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            any = true
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url else { return }
                let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                DispatchQueue.main.async {
                    guard v?.isDirectory == true, v?.isPackage != true else { self.show("폴더만 목록에 넣을 수 있어요"); return }
                    let u = url.standardizedFileURL
                    if self.pins.contains(u) { self.show("이미 목록에 있어요 · " + self.label(u)); return }
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { self.pins.append(u) }
                    self.savePins()
                    self.show("목록에 추가했어요 · " + self.label(u))
                }
            }
        }
        return any
    }
    func attachToNote(_ u: URL) {
        obsidian(["kind": "attach", "path": u.path], activate: true)
        controller?.collapse()
    }
    func addPin() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.prompt = "고정하기"; panel.message = "노치 패널에 고정할 폴더를 고르세요"
        controller?.collapse()
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            for u in panel.urls where !pins.contains(u) { pins.append(u) }
            savePins()
        }
    }
    func unpin(_ u: URL) {
        withAnimation(.easeOut(duration: 0.18)) { pins.removeAll { $0 == u } }
        savePins()
        if place == u { go(pins.first) }
    }
    // 끌어서 순서 바꾸기 (편집 중)
    func movePin(_ from: URL, before to: URL) {
        guard from != to, let i = pins.firstIndex(of: from), let j = pins.firstIndex(of: to) else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            pins.remove(at: i)
            pins.insert(from, at: j)
        }
    }
    func startPinRename(_ u: URL) { pinText = label(u); renamingPin = u }
    func commitPinRename() {
        guard let u = renamingPin else { return }
        let t = pinText.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == defaultLabel(u) { pinNames[u.path] = nil } else { pinNames[u.path] = t }
        UserDefaults.standard.set(pinNames, forKey: "notchPinNames")
        renamingPin = nil
    }
    func toggleEditPins() {
        if renamingPin != nil { commitPinRename() }
        withAnimation(.easeOut(duration: 0.18)) { editingPins.toggle() }
        if !editingPins { savePins() }
    }

    // MARK: 알림 띠
    func show(_ t: String) {
        toastTimer?.invalidate()
        withAnimation(.easeOut(duration: 0.2)) { toast = t }
        controller?.refitPills()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
            withAnimation(.easeIn(duration: 0.25)) { self?.toast = nil }
            self?.controller?.refitPills()
        }
    }

    // MARK: 추가
    var eventPreview: (text: String, ok: Bool) {
        guard let p = KoreanWhen.parse(text, now: Date()) else {
            return (text.isEmpty ? "날짜·시간과 함께 적어 주세요 — 예: 금요일 저녁 7시 반 가족 모임" : "언제인지 찾지 못했어요 — '내일 오후 3시', '12/24', '금요일 10:30' 처럼", false)
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "M월 d일 (E)"
        var s = f.string(from: p.start)
        if !p.allDay {
            let t = DateFormatter(); t.locale = Locale(identifier: "ko_KR"); t.dateFormat = "a h:mm"
            s += " " + t.string(from: p.start) + " – " + t.string(from: p.end)
        } else { s += " · 하루 종일" }
        return (s + (p.title.isEmpty ? "" : " · " + p.title), !p.title.isEmpty)
    }
    var whereLabel: String {
        switch kind {
        case .note: return notePlace.isEmpty ? "Inbox" : (notePlace as NSString).lastPathComponent
        case .project: return "Projects"
        case .task: return "할 일"
        case .meeting: return meetPlace.isEmpty ? "연결 안 함" : (meetPlace as NSString).lastPathComponent
        case .event:
            if isClient { return remoteCals.first { $0.id == calID }?.title ?? (remoteCals.isEmpty ? "캘린더" : "기본 캘린더") }
            return eventCalendar?.title ?? "캘린더"
        }
    }

    // 노트 저장할 곳 고르기: 프로젝트·영역 폴더 (볼트에서 그때그때 읽는다)
    func placeChoices(_ top: String) -> [String] {
        if isClient { return top.hasPrefix("1.") ? remoteProjects : remoteAreas }
        let d = (vaultDir as NSString).appendingPathComponent(top)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []
        return names.filter { n in
            var isDir: ObjCBool = false
            return !n.hasPrefix(".") && FileManager.default.fileExists(atPath: (d as NSString).appendingPathComponent(n), isDirectory: &isDir) && isDir.boolValue
        }
        .map { $0.precomposedStringWithCanonicalMapping }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    func setPlace(_ p: String) {
        if kind == .meeting { meetPlace = p; UserDefaults.standard.set(p, forKey: "notchMeetPlace") }
        else { notePlace = p; UserDefaults.standard.set(p, forKey: "notchNotePlace") }
    }
    var curPlace: String { kind == .meeting ? meetPlace : notePlace }
    // 일정 캘린더: 노치에서 고른 것 → 라포 설정의 것 → 기본
    var calendars: [EKCalendar] { app?.writableCalendars() ?? [] }
    var eventCalendar: EKCalendar? {
        guard let a = app, a.calAccess else { return nil }
        return (calID.isEmpty ? nil : a.events.calendar(withIdentifier: calID)) ?? a.events.calendar(withIdentifier: a.s.calId) ?? a.events.defaultCalendarForNewEvents
    }
    func setCal(_ c: EKCalendar) { calID = c.calendarIdentifier; UserDefaults.standard.set(calID, forKey: "notchCalId") }

    // 할 일: '내일까지 보고서', '금요일 3시 서류 내기' → 마감 날짜·시간
    var taskWhen: (title: String, due: String, time: String)? {
        guard let p = KoreanWhen.parse(text, now: Date()) else { return nil }
        let title = p.title.replacingOccurrences(of: "^까지\\s*|\\s*까지$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.dateFormat = "yyyy-MM-dd"
        let t = DateFormatter(); t.locale = Locale(identifier: "en_US_POSIX"); t.dateFormat = "HH:mm"
        return (title, d.string(from: p.start), p.allDay ? "" : t.string(from: p.start))
    }
    var taskPreview: String? {
        guard let w = taskWhen, let p = KoreanWhen.parse(text, now: Date()) else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = w.time.isEmpty ? "M월 d일 (E)까지" : "M월 d일 (E) a h:mm까지"
        return f.string(from: p.start) + " · " + w.title
    }

    // 최근 만든 것 다시 열기
    func openRecent(_ r: [String: String]) {
        if isClient {                                    // 접속 맥: 메인 맥의 라포 웹
            app?.openClientHome()
            controller?.collapse(); return
        }
        let k = AddKind(rawValue: Int(r["kind"] ?? "0") ?? 0) ?? .note
        if k == .event {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
            controller?.collapse(); return
        }
        let kinds = ["note", "meeting", "task", "project", "event"]
        obsidian(["kind": kinds[k.rawValue], "title": r["title"] ?? "", "open": "1"], activate: true)
        controller?.collapse()
    }

    func submit() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || kind == .meeting else { return }
        addError = nil
        if isClient { remoteSubmit(t); return }
        switch kind {
        case .note, .project:
            var q = ["kind": kind == .note ? "note" : "project", "title": t]
            if kind == .note && !notePlace.isEmpty { q["place"] = notePlace }
            obsidian(q, activate: true)
            done(t, kind == .note ? "노트를 만들었어요" : "프로젝트를 만들었어요")
        case .task:
            if let w = taskWhen {
                obsidian(["kind": "task", "title": w.title, "due": w.due, "time": w.time], activate: false)
                done(w.title, "할 일에 넣었어요 · " + String(w.due.dropFirst(5)).replacingOccurrences(of: "-", with: "/") + (w.time.isEmpty ? "" : " " + w.time) + "까지")
            } else {
                obsidian(["kind": "task", "title": t], activate: false)
                done(t, "할 일에 넣었어요")
            }
        case .meeting:
            var q = ["kind": "meeting", "title": t]
            if !meetPlace.isEmpty { q["place"] = meetPlace }
            obsidian(q, activate: true)
            done(t.isEmpty ? "회의" : t, "회의 녹음을 시작했어요")
        case .event:
            addEvent(t)
        }
    }
    // 접속 맥: 메인 맥 서버로 (노트·프로젝트 /api/note/new · 할 일 /api/tasks · 일정 /api/calendar/edit)
    private func remoteSubmit(_ t: String) {
        guard !sending else { return }
        guard let c = app?.client, c.connected else { addError = "메인 맥에 연결돼 있지 않아요 — 메뉴바 라포 › 역할 에서 확인해 주세요"; return }
        var path = "", body: [String: Any] = [:], title = t, msg = ""
        switch kind {
        case .note, .project:
            path = "/api/note/new"
            body = ["kind": kind == .note ? "note" : "project", "name": t, "auto": true]
            if kind == .note {
                body["status"] = "시작 전"
                if !notePlace.isEmpty {
                    let n = (notePlace as NSString).lastPathComponent
                    body[notePlace.hasPrefix("1.") ? "project" : "area"] = n
                }
            }
            msg = kind == .note ? "노트를 만들었어요" : "프로젝트를 만들었어요"
        case .task:
            path = "/api/tasks"
            if let w = taskWhen {
                title = w.title
                body = ["text": w.title, "due": w.due, "time": w.time, "prio": "보통"]
                msg = "할 일에 넣었어요 · " + String(w.due.dropFirst(5)).replacingOccurrences(of: "-", with: "/") + (w.time.isEmpty ? "" : " " + w.time) + "까지"
            } else { body = ["text": t, "prio": "보통"]; msg = "할 일에 넣었어요" }
        case .event:
            guard let p = KoreanWhen.parse(t, now: Date()), !p.title.isEmpty else { addError = "언제, 무엇인지 함께 적어 주세요 (예: 내일 오후 3시 치과)"; return }
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm"
            path = "/api/calendar/edit"
            title = p.title
            body = ["op": "add", "title": p.title, "start": f.string(from: p.start), "end": f.string(from: p.end), "allDay": p.allDay]
            if !calID.isEmpty && remoteCals.contains(where: { $0.id == calID }) { body["calId"] = calID }
            let g = DateFormatter(); g.locale = Locale(identifier: "ko_KR"); g.dateFormat = p.allDay ? "M/d" : "M/d a h:mm"
            msg = "일정을 넣었어요 · " + g.string(from: p.start)
        case .meeting:
            addError = "회의 녹음은 지금은 메인 맥에서만 돼요"; return
        }
        sending = true
        c.call("POST", path, body: body) { [weak self] _, err in
            guard let self = self else { return }
            self.sending = false
            if let e = err { self.addError = e; return }
            self.done(title, msg)
        }
    }
    private func done(_ title: String, _ msg: String) {
        recent.insert(["kind": String(kind.rawValue), "title": title, "at": ISO8601DateFormatter().string(from: Date())], at: 0)
        recent = Array(recent.prefix(3))
        UserDefaults.standard.set(recent, forKey: "notchRecent")
        text = ""
        controller?.collapse()
        show(msg)
    }
    private func addEvent(_ t: String) {
        guard let a = app else { return }
        guard let p = KoreanWhen.parse(t, now: Date()), !p.title.isEmpty else {
            addError = "언제, 무엇인지 함께 적어 주세요 (예: 내일 오후 3시 치과)"; return
        }
        guard a.calAccess else {
            a.requestCalendar { [weak self] ok in
                if ok { self?.addEvent(t) } else { self?.addError = "캘린더 권한이 없어요 — 라포 설정 › 캘린더에서 허용해 주세요" }
            }
            return
        }
        let ev = EKEvent(eventStore: a.events)
        ev.title = p.title
        ev.startDate = p.start; ev.endDate = p.end; ev.isAllDay = p.allDay
        ev.calendar = eventCalendar
        do {
            try a.events.save(ev, span: .thisEvent, commit: true)
            let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = p.allDay ? "M/d" : "M/d a h:mm"
            done(p.title, "일정을 넣었어요 · " + f.string(from: p.start))
        } catch { addError = "일정을 넣지 못했어요: \(error.localizedDescription)" }
    }
    private func obsidian(_ q: [String: String], activate: Bool) {
        var c = URLComponents()
        c.scheme = "obsidian"; c.host = "rappo-add"
        // 파일 경로에서 꺼낸 한글은 자모가 풀린(NFD) 채라 옵시디언이 볼트를 못 찾는다 → NFC 로
        c.queryItems = [URLQueryItem(name: "vault", value: URL(fileURLWithPath: vaultDir).lastPathComponent.precomposedStringWithCanonicalMapping)]
            + q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = c.url else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        NSWorkspace.shared.open(url, configuration: cfg, completionHandler: nil)
    }
}

// MARK: - '내일 오후 3시 치과' → 날짜·시간·제목

struct KoreanWhen {
    let start: Date, end: Date, allDay: Bool, title: String

    static func parse(_ raw: String, now: Date) -> KoreanWhen? {
        var s = " " + raw + " "
        let cal = Calendar(identifier: .gregorian)
        let today = cal.startOfDay(for: now)
        var day: Date? = nil
        var hour: Int? = nil, minute = 0
        var durMin = 60
        var bareWeekday = false     // '토요일'처럼 주 없이 쓴 요일: 오늘이 그 요일인데 시간이 지났으면 다음 주
        func take(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
            var g: [String] = []
            for i in 0..<m.numberOfRanges {
                if let r = Range(m.range(at: i), in: s) { g.append(String(s[r])) } else { g.append("") }
            }
            if let r = Range(m.range, in: s) { s.replaceSubrange(r, with: " ") }
            return g
        }
        // 날짜
        if let g = take("(오늘|내일|낼|모레|글피)") {
            day = cal.date(byAdding: .day, value: ["오늘": 0, "내일": 1, "낼": 1, "모레": 2, "글피": 3][g[1]] ?? 0, to: today)
        } else if let g = take("(\\d{4})\\s*[-./년]\\s*(\\d{1,2})\\s*[-./월]\\s*(\\d{1,2})\\s*일?") {
            day = cal.date(from: DateComponents(year: Int(g[1]), month: Int(g[2]), day: Int(g[3])))
        } else if let g = take("(\\d{1,2})\\s*월\\s*(\\d{1,2})\\s*일") ?? take("(?<![\\d:])(\\d{1,2})\\s*[/.]\\s*(\\d{1,2})(?![\\d:])") {
            day = nextDate(month: Int(g[1]) ?? 1, day: Int(g[2]) ?? 1, cal: cal, today: today)
        } else if let g = take("(다음\\s*주|다다음\\s*주|담주|이번\\s*주)?\\s*([월화수목금토일])요일") {
            let wd = ["일": 1, "월": 2, "화": 3, "수": 4, "목": 5, "금": 6, "토": 7][g[2]] ?? 2
            let w = g[1].replacingOccurrences(of: " ", with: "")
            if w.isEmpty {
                // 다가오는 그 요일 (오늘이 그 요일이면 오늘)
                let cur = cal.component(.weekday, from: today)
                day = cal.date(byAdding: .day, value: (wd - cur + 7) % 7, to: today)
                bareWeekday = true
            } else {
                // 월요일 시작 주: 이번 주 = 0, 다음 주 = 1, 다다음 주 = 2
                let shift = w.hasPrefix("다다음") ? 2 : (w.hasPrefix("이번") ? 0 : 1)
                let cur = cal.component(.weekday, from: today)
                let monday = cal.date(byAdding: .day, value: -((cur + 5) % 7), to: today)!
                day = cal.date(byAdding: .day, value: shift * 7 + (wd + 5) % 7, to: monday)
            }
        } else if let g = take("(?<![\\d/])(\\d{1,2})\\s*일(?![간])") {
            let d = Int(g[1]) ?? 1
            var c = cal.dateComponents([.year, .month], from: today); c.day = d
            if let x = cal.date(from: c), x >= today { day = x }
            else if let x = cal.date(from: c), let nx = cal.date(byAdding: .month, value: 1, to: x) { day = nx }
        }
        // 시간
        if let g = take("(\\d{1,2})\\s*시간(?:\\s*(반))?") { durMin = (Int(g[1]) ?? 1) * 60 + (g[2].isEmpty ? 0 : 30) }
        if let g = take("(\\d{1,3})\\s*분\\s*(?:동안|간)") { durMin = Int(g[1]) ?? 60 }
        let mer = "(오전|오후|아침|점심|저녁|밤|새벽)?\\s*"
        if let g = take(mer + "(\\d{1,2})\\s*:\\s*(\\d{2})") {
            hour = Int(g[2]); minute = Int(g[3]) ?? 0; hour = adjust(hour!, g[1])
        } else if let g = take(mer + "(\\d{1,2})\\s*시(?:\\s*(\\d{1,2})\\s*분|\\s*(반))?") {
            hour = Int(g[2]); minute = !g[3].isEmpty ? (Int(g[3]) ?? 0) : (!g[4].isEmpty ? 30 : 0); hour = adjust(hour!, g[1])
        } else if take("정오") != nil { hour = 12 }
        guard day != nil || hour != nil else { return nil }
        let title = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,·-~에").union(.whitespaces))
        if let h = hour {
            var base = day ?? today
            var start = cal.date(bySettingHour: min(h, 23), minute: min(minute, 59), second: 0, of: base)!
            if day == nil && start < now { base = cal.date(byAdding: .day, value: 1, to: base)!; start = cal.date(byAdding: .day, value: 1, to: start)! }
            if bareWeekday && start < now { start = cal.date(byAdding: .day, value: 7, to: start)! }
            return KoreanWhen(start: start, end: start.addingTimeInterval(TimeInterval(durMin * 60)), allDay: false, title: title)
        }
        let d = day!
        return KoreanWhen(start: d, end: cal.date(byAdding: .day, value: 1, to: d)!, allDay: true, title: title)
    }
    private static func adjust(_ h: Int, _ m: String) -> Int {
        switch m {
        case "오후", "저녁", "밤": return h < 12 ? h + 12 : h
        case "점심": return h < 6 ? h + 12 : h
        case "오전", "아침", "새벽": return h == 12 ? 0 : h
        default: return (1...7).contains(h) ? h + 12 : h        // '3시' 처럼 오전·오후 없이 1~7시면 오후로
        }
    }
    private static func nextDate(month: Int, day: Int, cal: Calendar, today: Date) -> Date? {
        let y = cal.component(.year, from: today)
        guard let d = cal.date(from: DateComponents(year: y, month: month, day: day)) else { return nil }
        return d < today ? cal.date(from: DateComponents(year: y + 1, month: month, day: day)) : d
    }
}

// MARK: - 화면

// @State 는 Xcode 없이(swiftc 만으로) 빌드하면 매크로 플러그인이 없어 못 쓴다 → 작은 ObservableObject 로
final class HoverBox: ObservableObject { @Published var on = false }

// 패널 모양: 위·아래 모서리 모두 둥글게 (위는 작게, 아래는 크게)
struct PanelShape: Shape {
    var top: CGFloat, bottom: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(top, bottom) } set { top = newValue.first; bottom = newValue.second }
    }
    func path(in b: CGRect) -> Path {
        let t = min(top, b.height / 2, b.width / 2), r = min(bottom, b.height / 2, b.width / 2)
        var p = Path()
        p.move(to: CGPoint(x: b.minX + t, y: b.minY))
        p.addLine(to: CGPoint(x: b.maxX - t, y: b.minY))
        p.addQuadCurve(to: CGPoint(x: b.maxX, y: b.minY + t), control: CGPoint(x: b.maxX, y: b.minY))
        p.addLine(to: CGPoint(x: b.maxX, y: b.maxY - r))
        p.addQuadCurve(to: CGPoint(x: b.maxX - r, y: b.maxY), control: CGPoint(x: b.maxX, y: b.maxY))
        p.addLine(to: CGPoint(x: b.minX + r, y: b.maxY))
        p.addQuadCurve(to: CGPoint(x: b.minX, y: b.maxY - r), control: CGPoint(x: b.minX, y: b.maxY))
        p.addLine(to: CGPoint(x: b.minX, y: b.minY + t))
        p.addQuadCurve(to: CGPoint(x: b.minX + t, y: b.minY), control: CGPoint(x: b.minX, y: b.minY))
        p.closeSubpath()
        return p
    }
}

struct BottomRounded: Shape {
    var r: CGFloat
    var animatableData: CGFloat { get { r } set { r = newValue } }
    func path(in b: CGRect) -> Path {
        var p = Path()
        let r = min(r, b.height / 2, b.width / 2)
        p.move(to: CGPoint(x: b.minX, y: b.minY))
        p.addLine(to: CGPoint(x: b.maxX, y: b.minY))
        p.addLine(to: CGPoint(x: b.maxX, y: b.maxY - r))
        p.addQuadCurve(to: CGPoint(x: b.maxX - r, y: b.maxY), control: CGPoint(x: b.maxX, y: b.maxY))
        p.addLine(to: CGPoint(x: b.minX + r, y: b.maxY))
        p.addQuadCurve(to: CGPoint(x: b.minX, y: b.maxY - r), control: CGPoint(x: b.minX, y: b.maxY))
        p.closeSubpath()
        return p
    }
}

private let fg = Color(white: 0.96)
private let fg2 = Color(white: 0.96).opacity(0.62)
private let fg3 = Color(white: 0.96).opacity(0.36)
private let fill = Color.white.opacity(0.08)

struct NotchRoot: View {
    @ObservedObject var model: NotchModel
    let id: Int
    let zone: CGSize               // 노치 자리 크기 — 여기서 펼쳐지기 시작한다
    var open: Bool { model.expanded && model.screenID == id }
    var body: some View {
        let full = model.openSize
        let size = open ? full : zone
        let shape = PanelShape(top: open ? 16 : 6, bottom: open ? 30 : 10)
        ZStack(alignment: .top) {
            // 배경(시안 B): 맨 위는 노치처럼 검정, 아래로 갈수록 뒤가 비치는 유리.
            // 유리·그라데이션은 늘 펼친 크기로 두고 모양으로만 잘라서, 움직이는 동안 크기를 다시 계산하지 않는다
            NotchGlass(full: full, top: zone.height)
                .frame(width: full.width, height: full.height)
                .frame(width: size.width, height: size.height, alignment: .top)
                .clipShape(shape)
                .overlay(shape.stroke(Color.white.opacity(open ? 0.09 : 0), lineWidth: 0.5))
                .opacity(open ? 1 : 0)
            // 내용은 늘 만들어 둔다(열 때 새로 그리지 않게) — 커지는 모양 안쪽만 보인다
            NotchContent(model: model)
                .frame(width: full.width, height: full.height, alignment: .top)
                .opacity(open ? 1 : 0)
                .animation(open ? .easeOut(duration: 0.2).delay(0.07) : .easeIn(duration: 0.08), value: open)
                .frame(width: size.width, height: size.height, alignment: .top)
                .clipShape(shape)
                .allowsHitTesting(open)
            // 알림: 접혀 있을 땐 모든 화면 위쪽에, 펼쳐져 있을 땐 그 패널 맨 위 검은 띠 안에
            if model.toast != nil && (open || !model.expanded) {
                Toast(model: model)
                    .frame(width: 280, height: zone.height)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }
}

struct NotchGlass: View {
    let full: CGSize
    let top: CGFloat               // 메뉴 막대(노치) 높이 — 이만큼은 완전한 검정
    var body: some View {
        let h = max(full.height, 1)
        let a = min(0.5, top / h), b = min(0.8, (top + 70) / h)
        ZStack {
            BlurView()
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: a),
                .init(color: Color(white: 0.04).opacity(0.80), location: b),
                .init(color: Color(white: 0.08).opacity(0.62), location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
    }
}

// 뒤쪽 창·바탕화면을 흐리게 비추는 macOS 유리 (알림 센터와 같은 재질)
struct BlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active                     // 라포가 앞에 있지 않아도 늘 유리로
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

// 노트·일정을 만든 뒤 잠깐 (평소엔 위쪽에 아무것도 그리지 않는다)
struct Toast: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundColor(Color(red: 0.2, green: 0.84, blue: 0.29))
            Text(model.toast ?? "").font(.system(size: 12, weight: .medium)).foregroundColor(fg).lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BottomRounded(r: 12).fill(Color.black))
    }
}

struct NotchContent: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                TabSwitch(model: model)
                if model.tab == 0 {
                    HStack(spacing: 2) {
                        Spacer()
                        RoundIcon(symbol: "arrow.clockwise", help: "새로 고침") { model.refresh() }
                    }
                }
            }
            .padding(.top, model.topInset + 4)
            if model.tab == 0 { FolderView(model: model) } else { AddView(model: model) }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 16)
    }
}

// 폴더 / 추가 — 기본 segmented 대신 직접 그린 것 (떠 있는 패널에서 기본 것은 눌림이 잘 안 먹는다)
struct TabSwitch: View {
    @ObservedObject var model: NotchModel
    static let w: CGFloat = 76
    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08))
            RoundedRectangle(cornerRadius: 6.5).fill(Color.white.opacity(0.2))
                .frame(width: TabSwitch.w - 4, height: 24)
                .offset(x: 2 + CGFloat(model.tab) * TabSwitch.w)
            HStack(spacing: 0) {
                ForEach(0..<2) { i in
                    Text(i == 0 ? "폴더" : "추가")
                        .font(.system(size: 12.5, weight: model.tab == i ? .semibold : .regular))
                        .foregroundColor(model.tab == i ? fg : fg2)
                        .frame(width: TabSwitch.w, height: 28)
                        .contentShape(Rectangle())
                        // 빠르게 여러 번 눌러도(더블클릭으로 묶여도) 매번 바뀌게: 누르는 순간 바로
                        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in if model.tab != i { model.setTab(i) } })
                }
            }
        }
        .frame(width: TabSwitch.w * 2, height: 28)
    }
}

struct RoundIcon: View {
    let symbol: String
    var help: String = ""
    var tint: Color = fg2
    let action: () -> Void
    @StateObject private var hb = HoverBox()
    private var hover: Bool { hb.on }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium)).foregroundColor(tint)
                .frame(width: 28, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Color.white.opacity(0.1) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hb.on = $0 }
        .help(help)
    }
}

// MARK: 폴더

struct FolderView: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Sidebar(model: model).frame(width: 150)
            VStack(alignment: .leading, spacing: 8) {
                Crumbs(model: model)
                FileGrid(model: model)
                Footer(model: model)
            }
        }
    }
}

struct Sidebar: View {
    @ObservedObject var model: NotchModel
    @StateObject private var drop = HoverBox()      // 폴더를 끌고 빈 곳 위에 있을 때
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    if !model.editingPins {
                        SideRow(symbol: "clock", title: "최근 항목", on: model.place == nil && model.stack.isEmpty) { model.go(nil) }
                    }
                    ForEach(model.pins, id: \.self) { u in
                        if model.editingPins {
                            PinEditRow(model: model, url: u)
                                .onDrag { model.dragPin = u; return NSItemProvider(object: u.path as NSString) }
                                .onDrop(of: [UTType.text], delegate: PinDrop(model: model, target: u))
                        } else {
                            SideRow(symbol: model.symbol(u), title: model.label(u), on: model.place == u && model.stack.isEmpty) { model.go(u) }
                                .onDrop(of: [UTType.fileURL], isTargeted: nil) { model.drop($0, into: u) }
                                .contextMenu {
                                    Button("Finder에서 열기") { NSWorkspace.shared.open(u) }
                                    Button("이름 바꾸기") { model.editingPins = true; model.startPinRename(u) }
                                    Button("목록 편집") { model.toggleEditPins() }
                                    Divider()
                                    Button("고정 해제") { model.unpin(u) }
                                }
                        }
                    }
                    if model.editingPins {
                        AddPinRow { model.addPin() }
                            .transition(.opacity)
                    }
                    if drop.on {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill").font(.system(size: 13))
                            Text("놓으면 목록에 추가").font(.system(size: 12.5))
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(Color(red: 0.04, green: 0.52, blue: 1))
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(red: 0.04, green: 0.52, blue: 1).opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            // 폴더 줄 위에 놓으면 그 폴더 안으로 옮기고, 빈 곳에 놓으면 목록에 추가
            .onDrop(of: [UTType.fileURL], isTargeted: Binding(get: { drop.on }, set: { v in withAnimation(.easeOut(duration: 0.12)) { drop.on = v } })) { model.pinDrop($0) }
            // 편집 하나로: 누르면 폴더 추가 · 빼기 · 순서 · 이름
            SideRow(symbol: model.editingPins ? "checkmark" : "slider.horizontal.3",
                    title: model.editingPins ? "완료" : "편집", on: false, faint: !model.editingPins) { model.toggleEditPins() }
                .help(model.editingPins ? "편집 끝내기" : "폴더 추가 · 빼기 · 순서 바꾸기 · 이름 바꾸기")
        }
    }
}

// 편집 중 한 줄: ⊖ 빼기 · 이름(눌러서 바꾸기) · ≡ 끌어서 순서
struct PinEditRow: View {
    @ObservedObject var model: NotchModel
    let url: URL
    @FocusState private var focus: Bool
    var body: some View {
        HStack(spacing: 8) {
            Button { model.unpin(url) } label: {
                Image(systemName: "minus.circle.fill").font(.system(size: 13))
                    .foregroundColor(Color(red: 1, green: 0.27, blue: 0.23))
            }
            .buttonStyle(.plain)
            .help("목록에서 빼기 (폴더는 그대로)")
            if model.renamingPin == url {
                TextField("", text: $model.pinText)
                    .onSubmit { model.commitPinRename() }
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(fg)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.14)))
                    .focused($focus)
                    .onAppear { DispatchQueue.main.async { focus = true } }
            } else {
                Text(model.label(url)).font(.system(size: 13)).foregroundColor(fg2).lineLimit(1)
                    .contentShape(Rectangle())
                    .onTapGesture { model.startPinRename(url) }
                    .help("눌러서 이름 바꾸기")
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal").font(.system(size: 11, weight: .medium)).foregroundColor(fg3)
                .help("끌어서 순서 바꾸기")
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
        .contentShape(Rectangle())
    }
}

// 편집 중 목록 끝: ⊕ 폴더 추가
struct AddPinRow: View {
    let action: () -> Void
    @StateObject private var hb = HoverBox()
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill").font(.system(size: 13))
                    .foregroundColor(Color(red: 0.2, green: 0.78, blue: 0.35))
                Text("폴더 추가").font(.system(size: 13)).foregroundColor(fg2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(hb.on ? 0.08 : 0.03)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hb.on = $0 }
    }
}

struct PinDrop: DropDelegate {
    let model: NotchModel
    let target: URL
    func validateDrop(info: DropInfo) -> Bool { model.dragPin != nil }
    func dropEntered(info: DropInfo) { if let f = model.dragPin { model.movePin(f, before: target) } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { model.dragPin = nil; model.savePins(); return true }
}

struct SideRow: View {
    let symbol: String, title: String, on: Bool
    var faint = false
    let action: () -> Void
    @StateObject private var hb = HoverBox()
    private var hover: Bool { hb.on }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 13)).frame(width: 18)
                    .foregroundColor(faint ? fg3 : Color(red: 0.04, green: 0.52, blue: 1))
                Text(title).font(.system(size: 13)).foregroundColor(faint ? fg3 : (on ? fg : fg2)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.white.opacity(0.11) : (hover ? Color.white.opacity(0.05) : .clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hb.on = $0 }
    }
}

struct Crumbs: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        HStack(spacing: 5) {
            if model.place == nil && model.stack.isEmpty {
                Text("최근 항목").font(.system(size: 12, weight: .medium)).foregroundColor(fg)
            } else if let p = model.place {
                Button(model.label(p)) { model.up(to: 0) }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: model.stack.isEmpty ? .medium : .regular))
                    .foregroundColor(model.stack.isEmpty ? fg : fg3)
                ForEach(Array(model.stack.enumerated()), id: \.offset) { i, u in
                    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundColor(fg3)
                    Button(u.lastPathComponent) { model.up(to: i + 1) }.buttonStyle(.plain)
                        .font(.system(size: 12, weight: i == model.stack.count - 1 ? .medium : .regular))
                        .foregroundColor(i == model.stack.count - 1 ? fg : fg3)
                        .lineLimit(1)
                }
            }
            Spacer()
            if model.loading { ProgressView().controlSize(.small).scaleEffect(0.6) }
            SearchField(model: model)
        }
        .frame(height: 22)
    }
}

struct SearchField: View {
    @ObservedObject var model: NotchModel
    @FocusState private var focus: Bool
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.system(size: 10.5, weight: .medium)).foregroundColor(fg3)
            TextField("찾기", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(fg)
                .focused($focus)
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundColor(fg3)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: focus || !model.query.isEmpty ? 170 : 110, height: 22)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(focus ? 0.1 : 0.06)))
        .animation(.easeOut(duration: 0.15), value: focus)
        .onChange(of: model.searchFocus) { _ in focus = true }
        .onChange(of: model.query) { _ in
            if let s = model.selected, !model.shown.contains(where: { $0.url == s }) { model.selected = nil }
        }
    }
}

struct FileGrid: View {
    @ObservedObject var model: NotchModel
    let cols = Array(repeating: GridItem(.flexible(), spacing: 4), count: 6)
    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            if model.shown.isEmpty && !model.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 22, weight: .light)).foregroundColor(fg3)
                    Text("'\(model.query)' 와 맞는 파일이 없어요").font(.system(size: 12)).foregroundColor(fg3)
                }.frame(maxWidth: .infinity).padding(.top, 70)
            }
            if model.items.isEmpty && !model.loading {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 22, weight: .light)).foregroundColor(fg3)
                    Text(model.dir == nil ? "최근 파일이 없어요" : "비어 있어요 — 파일을 여기로 끌어 놓으면 옮겨져요").font(.system(size: 12)).foregroundColor(fg3)
                }.frame(maxWidth: .infinity).padding(.top, 70)
            }
            LazyVGrid(columns: cols, spacing: 6) {
                ForEach(model.shown) { it in FileCell(model: model, it: it) }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 296)
        .contentShape(Rectangle())
        .onTapGesture { model.selected = nil; model.renaming = nil }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { model.drop($0, into: nil) }
    }
}

struct FileCell: View {
    @ObservedObject var model: NotchModel
    let it: FileItem
    @FocusState private var focus: Bool
    var sel: Bool { model.selected == it.url }
    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let img = model.icons[it.url] {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                } else { Color.clear }
            }
            .frame(width: 50, height: 50)
            .padding(5)
            .background(RoundedRectangle(cornerRadius: 8).fill(sel ? Color.white.opacity(0.12) : .clear))
            if model.renaming == it.url {
                TextField("", text: $model.renameText)
                    .onSubmit { model.commitRename() }
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.14)))
                    .focused($focus)
                    .onAppear { DispatchQueue.main.async { focus = true } }
            } else {
                Text(it.name)
                    .font(.system(size: 11.5))
                    .foregroundColor(sel ? .white : fg.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(sel ? Color(red: 0.04, green: 0.39, blue: 0.85) : .clear))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.open(it.url) }
        .simultaneousGesture(TapGesture().onEnded { if model.renaming != it.url { model.renaming = nil }; model.selected = it.url })
        .onDrag { model.selected = it.url; return NSItemProvider(object: it.url as NSURL) }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { it.isDir ? model.drop($0, into: it.url) : model.drop($0, into: nil) }
        .contextMenu { FileMenu(model: model, url: it.url, isDir: it.isDir) }
        .help(it.name)
    }
}

struct FileMenu: View {
    @ObservedObject var model: NotchModel
    let url: URL
    let isDir: Bool
    var body: some View {
        Button(isDir ? "열기" : "열기") { model.open(url) }
        Button("훑어보기") { model.selected = url; model.quickLook() }
        Button("Finder에서 보기") { model.reveal(url) }
        Divider()
        Button("이름 바꾸기") { model.startRename(url) }
        Menu("옮기기") {
            ForEach(model.pins.filter { $0 != url.deletingLastPathComponent() }, id: \.self) { p in
                Button(model.label(p)) { model.selected = url; model.moveSelected(to: p) }
            }
        }
        if !isDir { Button("옵시디언 노트에 붙이기") { model.attachToNote(url) } }
        Divider()
        Button("휴지통으로") { model.trash(url) }
    }
}

struct Footer: View {
    @ObservedObject var model: NotchModel
    var body: some View {
        HStack(spacing: 2) {
            Text((model.query.isEmpty ? "\(model.total)개 항목" : "\(model.shown.count)개 찾음") + (model.selected == nil ? "" : " · 1개 선택됨"))
                .font(.system(size: 11.5)).foregroundColor(fg3)
            Spacer()
            if let u = model.selected {
                RoundIcon(symbol: "eye", help: "훑어보기 (스페이스)") { model.quickLook() }
                ShareButton(url: u).frame(width: 28, height: 26).help("공유")
                RoundIcon(symbol: "trash", help: "휴지통으로 (⌘⌫)") { model.trash() }
                Menu {
                    FileMenu(model: model, url: u, isDir: model.items.first { $0.url == u }?.isDir ?? false)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12.5, weight: .medium)).foregroundColor(fg2)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 28, height: 26)
                .fixedSize()
            }
        }
        .frame(height: 26)
        .animation(.easeOut(duration: 0.15), value: model.selected)
    }
}

struct ShareButton: NSViewRepresentable {
    let url: URL
    final class Coord: NSObject {
        var url: URL?
        @objc func tap(_ b: NSButton) {
            guard let u = url else { return }
            NSSharingServicePicker(items: [u]).show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        }
    }
    func makeCoordinator() -> Coord { Coord() }
    func makeNSView(context: Context) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "공유")!,
                         target: context.coordinator, action: #selector(Coord.tap(_:)))
        b.isBordered = false
        b.contentTintColor = NSColor(white: 0.96, alpha: 0.62)
        b.symbolConfiguration = .init(pointSize: 12.5, weight: .medium)
        return b
    }
    func updateNSView(_ b: NSButton, context: Context) { context.coordinator.url = url }
}

// MARK: 추가

struct AddView: View {
    @ObservedObject var model: NotchModel
    @FocusState private var focus: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7).fill(model.kind.color)
                    Image(systemName: model.kind.symbol).font(.system(size: 13, weight: .semibold)).foregroundColor(.black.opacity(0.82))
                }
                .frame(width: 26, height: 26)
                TextField(model.kind.placeholder, text: $model.text)
                    .onSubmit { model.submit() }
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .foregroundColor(fg)
                    .focused($focus)
                if model.kind == .note || model.kind == .meeting {
                    Menu {
                        Button { model.setPlace("") } label: { Label(model.kind == .note ? "Inbox" : "연결 안 함", systemImage: model.curPlace.isEmpty ? "checkmark" : (model.kind == .note ? "tray" : "minus")) }
                        Menu("프로젝트") {
                            ForEach(model.placeChoices("1. Projects"), id: \.self) { n in
                                Button { model.setPlace("1. Projects/" + n) } label: {
                                    if model.curPlace == "1. Projects/" + n { Label(n, systemImage: "checkmark") } else { Text(n) }
                                }
                            }
                        }
                        Menu("영역") {
                            ForEach(model.placeChoices("2. Areas"), id: \.self) { n in
                                Button { model.setPlace("2. Areas/" + n) } label: {
                                    if model.curPlace == "2. Areas/" + n { Label(n, systemImage: "checkmark") } else { Text(n) }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: model.curPlace.isEmpty ? (model.kind == .note ? "tray" : "link") : (model.curPlace.hasPrefix("1.") ? "shippingbox" : "square.stack"))
                                .font(.system(size: 11))
                            Text(model.whereLabel).font(.system(size: 12)).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundColor(fg3)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(model.kind == .note ? "노트를 저장할 곳" : "회의를 이어 둘 프로젝트·영역")
                } else if model.kind == .event && model.isClient && !model.remoteCals.isEmpty {
                    Menu {
                        ForEach(model.remoteCals, id: \.id) { c in
                            Button { model.calID = c.id; UserDefaults.standard.set(c.id, forKey: "notchCalId") } label: {
                                if model.calID == c.id { Label(c.title, systemImage: "checkmark") } else { Text(c.title) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar").font(.system(size: 11))
                            Text(model.whereLabel).font(.system(size: 12)).lineLimit(1)
                        }
                        .foregroundColor(fg3)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("일정을 넣을 캘린더 (메인 맥)")
                } else if model.kind == .event && !model.calendars.isEmpty {
                    Menu {
                        ForEach(model.calendars, id: \.calendarIdentifier) { c in
                            Button { model.setCal(c) } label: {
                                if model.eventCalendar?.calendarIdentifier == c.calendarIdentifier { Label(model.app?.calLabel(c) ?? c.title, systemImage: "checkmark") }
                                else { Text(model.app?.calLabel(c) ?? c.title) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar").font(.system(size: 11))
                            Text(model.whereLabel).font(.system(size: 12)).lineLimit(1)
                        }
                        .foregroundColor(fg3)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("일정을 넣을 캘린더")
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: model.kind == .event ? "calendar" : (model.kind == .task ? "checklist" : (model.kind == .meeting ? "record.circle" : "tray")))
                            .font(.system(size: 11))
                        Text(model.whereLabel).font(.system(size: 12)).lineLimit(1)
                    }
                    .foregroundColor(fg3)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(fill))

            HStack(spacing: 4) {
                ForEach(model.kinds, id: \.rawValue) { k in
                    Button { model.pick(k); focus = true } label: {
                        HStack(spacing: 7) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6).fill(k.color)
                                Image(systemName: k.symbol).font(.system(size: 10, weight: .bold)).foregroundColor(.black.opacity(0.8))
                            }.frame(width: 20, height: 20)
                            Text(k.label).font(.system(size: 12.5)).foregroundColor(model.kind == k ? fg : fg2)
                        }
                        .padding(.leading, 6).padding(.trailing, 11).padding(.vertical, 5)
                        .background(Capsule().fill(model.kind == k ? Color.white.opacity(0.12) : .clear))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                HStack(spacing: 5) {
                    Keycap("⇥"); Text("바꾸기")
                    Keycap("↩").padding(.leading, 4); Text("만들기")
                }
                .font(.system(size: 11.5)).foregroundColor(fg3)
            }

            if model.kind == .task, let tp = model.taskPreview {
                HStack(spacing: 7) {
                    Image(systemName: "calendar.badge.checkmark").font(.system(size: 12))
                    Text(tp).font(.system(size: 12.5)).lineLimit(1)
                }
                .foregroundColor(fg)
                .padding(.horizontal, 4)
            }
            if model.kind == .event {
                let pv = model.eventPreview
                HStack(spacing: 7) {
                    Image(systemName: pv.ok ? "calendar.badge.clock" : "text.cursor").font(.system(size: 12))
                    Text(pv.text).font(.system(size: 12.5)).lineLimit(1)
                }
                .foregroundColor(pv.ok ? fg : fg3)
                .padding(.horizontal, 4)
            }
            if let e = model.addError {
                Text(e).font(.system(size: 12)).foregroundColor(Color(red: 1, green: 0.45, blue: 0.4)).padding(.horizontal, 4)
            } else if !model.recent.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1).padding(.bottom, 8)
                    Text("최근 만든 것").font(.system(size: 11)).foregroundColor(fg3).padding(.horizontal, 4).padding(.bottom, 2)
                    ForEach(Array(model.recent.prefix(2).enumerated()), id: \.offset) { _, r in
                        let k = AddKind(rawValue: Int(r["kind"] ?? "0") ?? 0) ?? .note
                        RecentRow(model: model, r: r, k: k, when: ago(r["at"]))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focus = true } }
        .onChange(of: model.expanded) { v in if v { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { focus = true } } }
        .onChange(of: model.text) { _ in if model.addError != nil { model.addError = nil } }
    }
    func ago(_ s: String?) -> String { NotchModel.ago(s) }
}

struct RecentRow: View {
    @ObservedObject var model: NotchModel
    let r: [String: String], k: AddKind, when: String
    @StateObject private var hb = HoverBox()
    var body: some View {
        Button { model.openRecent(r) } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(k.color)
                    Image(systemName: k.symbol).font(.system(size: 8.5, weight: .bold)).foregroundColor(.black.opacity(0.8))
                }.frame(width: 18, height: 18)
                Text(r["title"] ?? "").font(.system(size: 12.5)).foregroundColor(fg.opacity(0.85)).lineLimit(1)
                Spacer()
                if hb.on { Image(systemName: k == .event ? "calendar" : "arrow.up.forward.app").font(.system(size: 10.5)).foregroundColor(fg2) }
                Text(when).font(.system(size: 11.5)).foregroundColor(fg3)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(hb.on ? Color.white.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hb.on = $0 }
        .help(k == .event ? "캘린더에서 보기" : "옵시디언에서 열기")
    }
}

extension NotchModel {
    static func ago(_ s: String?) -> String {
        guard let s = s, let d = ISO8601DateFormatter().date(from: s) else { return "" }
        let m = Int(Date().timeIntervalSince(d) / 60)
        if m < 1 { return "방금" }
        if m < 60 { return "\(m)분 전" }
        if m < 60 * 24 { return "\(m / 60)시간 전" }
        return Calendar.current.isDateInYesterday(d) ? "어제" : "\(m / 1440)일 전"
    }
}

struct Keycap: View {
    let t: String
    init(_ t: String) { self.t = t }
    var body: some View {
        Text(t).font(.system(size: 10.5, weight: .medium)).foregroundColor(fg2)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.1)))
    }
}
