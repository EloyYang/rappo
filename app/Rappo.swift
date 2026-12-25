// Rappo(라포) 메뉴막대 앱 — 녹취·카카오톡을 옵시디언 노트로.
// - 녹취 폴더를 감시해 새 파일이 들어오면 run.sh 실행
// - 카카오톡: DB 파일이 바뀌면(변경 감지) 그리고/또는 일정 주기로 run.sh --kakao-db 실행
// - 설정 창에서 폴더·반영 방식 등을 바꾸면 run.sh 에 APP_RAPPO_* 환경변수로 전달
// - 앱이 직접 python 을 띄우므로, '전체 디스크 접근 권한'은 이 앱 하나에만 주면 된다.
import Cocoa
import ServiceManagement
import UniformTypeIdentifiers
import EventKit
import IOKit
import IOKit.pwr_mgt
import Carbon
import Network

// MARK: - 컴퓨터가 바쁜지 (게임 등) — 10초마다 재서 최근 1분 평균으로 본다
final class LoadMonitor {
    // %: 이보다 높으면 바쁨 (게임·영상 작업 등). 폰의 '맥 관리'에서 바꿀 수 있음 (busyCpu · busyGpu)
    static var cpuMax: Double { let v = UserDefaults.standard.double(forKey: "busyCpu"); return v > 0 ? v : 50 }
    static var gpuMax: Double { let v = UserDefaults.standard.double(forKey: "busyGpu"); return v > 0 ? v : 40 }
    static var enabled: Bool { UserDefaults.standard.object(forKey: "busyCheck") == nil ? true : UserDefaults.standard.bool(forKey: "busyCheck") }
    var cpuAvg: Double? { cpu.isEmpty ? nil : avg(cpu) }
    var gpuAvg: Double? { gpu.isEmpty ? nil : avg(gpu) }
    private var prev: (busy: UInt64, total: UInt64)?
    private var cpu: [Double] = [], gpu: [Double] = []
    private(set) var pressure = 1               // 메모리 압박: 1 정상 · 2 경고 · 4 위험
    private var timer: Timer?

    func start() {
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.sample() }
    }
    private func push(_ a: inout [Double], _ v: Double) { a.append(v); if a.count > 6 { a.removeFirst() } }
    private func sample() {
        var info = host_cpu_load_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &n) }
        }
        if r == KERN_SUCCESS {
            let t = info.cpu_ticks
            let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3), total = busy + UInt64(t.2)   // user+system+nice / +idle
            if let p = prev, total > p.total { push(&cpu, Double(busy - p.busy) / Double(total - p.total) * 100) }
            prev = (busy, total)
        }
        if let g = LoadMonitor.gpuNow() { push(&gpu, g) }
        var lvl: Int32 = 1; var sz = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &lvl, &sz, nil, 0) == 0 { pressure = Int(lvl) }
    }
    static func gpuNow() -> Double? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var best: Double? = nil
        while case let e = IOIteratorNext(it), e != 0 {
            defer { IOObjectRelease(e) }
            if let d = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let u = d["Device Utilization %"] as? NSNumber {
                best = max(best ?? 0, u.doubleValue)
            }
        }
        return best
    }
    private func avg(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
    /// 바쁘면 이유 한 줄 (예: "CPU 72%"), 아니면 nil
    func busyReason() -> String? {
        guard LoadMonitor.enabled else { return nil }
        let c = avg(cpu), g = avg(gpu)
        if pressure >= 2 { return "메모리 부족" }
        if cpu.count >= 3 && c > LoadMonitor.cpuMax { return "CPU \(Int(c))%" }
        if gpu.count >= 3 && g > LoadMonitor.gpuMax { return "GPU \(Int(g))%" }
        return nil
    }
}

let kakaoDBDir = NSHomeDirectory() + "/Library/Containers/com.kakao.KakaoTalkMac/Data/Library/Application Support/com.kakao.KakaoTalkMac"

enum KakaoMode: Int { case change = 0, interval = 1, both = 2 }
// 녹취 폴더 감시: 자동 = 로컬 폴더면 변경 감지, 네트워크 드라이브면 주기 확인
enum RecordMode: Int { case auto = 0, change = 1, poll = 2, both = 3 }

func isNetworkVolume(_ path: String) -> Bool {
    // 로그인 직후엔 나스가 아직 안 붙어 있어 값을 못 읽는다. 그때 '로컬'로 보면 주기 확인이 꺼진 채로 남으니,
    // 모르면 네트워크로 보고 주기 확인을 켠다 (폴더가 없으면 확인만 조용히 건너뜀)
    guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsLocalKey]),
          let local = v.volumeIsLocal else { return true }
    return !local
}

// MARK: - 설정 (UserDefaults, 비어 있으면 config.sh 값)

final class Settings {
    let d = UserDefaults.standard
    var base: [String: String] = [:]      // config.sh 값
    var homeDir = NSHomeDirectory() + "/.venvs/rappo"

    init(codeDir: String) {
        if let text = try? String(contentsOfFile: codeDir + "/config.sh", encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard line.hasPrefix("export "), let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[line.index(line.startIndex, offsetBy: 7)..<eq])
                base[key] = line[line.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        if let h = base["RAPPO_HOME"] { homeDir = h }
        // 예전 이름(CallNotes) 시절 설정을 한 번 옮겨 온다
        if d.object(forKey: "migratedFromCallNotes") == nil, let old = UserDefaults(suiteName: "com.eloy.callnotes") {
            for k in Settings.keys { if let v = old.object(forKey: k) { d.set(v, forKey: k) } }
            d.set(true, forKey: "migratedFromCallNotes")
        }
        d.register(defaults: ["kakaoMode": KakaoMode.change.rawValue, "intervalMin": 30,
                              "quietSec": 60, "minGapMin": 5, "summary": true, "pollMin": 5, "recordMode": 0, "kakaoOn": true])
    }

    private func path(_ key: String, _ envKey: String) -> String {
        let v = d.string(forKey: key) ?? ""
        return v.isEmpty ? (base[envKey] ?? "") : v
    }
    var recordDir: String { get { path("recordDir", "RAPPO_RECORD") } set { d.set(newValue, forKey: "recordDir") } }
    var vaultDir: String { get { path("vaultDir", "RAPPO_VAULT") } set { d.set(newValue, forKey: "vaultDir") } }
    var kakaoDir: String { get { path("kakaoDir", "RAPPO_KAKAO") } set { d.set(newValue, forKey: "kakaoDir") } }
    var kakaoMe: String { get { d.string(forKey: "kakaoMe") ?? "" } set { d.set(newValue, forKey: "kakaoMe") } }
    var kakaoMode: KakaoMode {
        get { KakaoMode(rawValue: d.integer(forKey: "kakaoMode")) ?? .change }
        set { d.set(newValue.rawValue, forKey: "kakaoMode") }
    }
    var intervalMin: Int { get { max(5, d.integer(forKey: "intervalMin")) } set { d.set(newValue, forKey: "intervalMin") } }
    var quietSec: Int { get { max(10, d.integer(forKey: "quietSec")) } set { d.set(newValue, forKey: "quietSec") } }
    var minGapMin: Int { get { max(0, d.integer(forKey: "minGapMin")) } set { d.set(newValue, forKey: "minGapMin") } }
    var summary: Bool { get { d.bool(forKey: "summary") } set { d.set(newValue, forKey: "summary") } }
    var kakaoOn: Bool { get { d.bool(forKey: "kakaoOn") } set { d.set(newValue, forKey: "kakaoOn") } }
    // 요약 AI: 0 자동(로컬 모델이 켜져 있으면 로컬) · 1 로컬(Ollama) · 2 Claude Code
    var aiEngine: Int { get { d.integer(forKey: "aiEngine") } set { d.set(newValue, forKey: "aiEngine") } }
    // 비우면 자동: MLX 가 있으면 mlx-community/Qwen3.5-4B-MLX-4bit, 아니면 Ollama qwen3.5:4b
    var aiModel: String { get { d.string(forKey: "aiModel") ?? "" } set { d.set(newValue, forKey: "aiModel") } }
    // 캘린더: 챙길 날·대화 일정을 넣을 캘린더 (EventKit — 맥 캘린더에 연결된 구글 캘린더 포함)
    // 정리 시간: 0 실시간 · 1 받아 적기는 바로, AI 정리는 정해진 시간에 · 2 모두 정해진 시간에 몰아서
    var runMode: Int { get { d.integer(forKey: "runMode") } set { d.set(newValue, forKey: "runMode") } }
    var winStart: Int { get { d.object(forKey: "winStart") == nil ? 2 : d.integer(forKey: "winStart") } set { d.set(newValue, forKey: "winStart") } }
    var winEnd: Int { get { d.object(forKey: "winEnd") == nil ? 6 : d.integer(forKey: "winEnd") } set { d.set(newValue, forKey: "winEnd") } }
    func inWindow(_ date: Date = Date()) -> Bool {
        let h = Calendar.current.component(.hour, from: date)
        return winStart <= winEnd ? (h >= winStart && h < winEnd) : (h >= winStart || h < winEnd)
    }
    var calOn: Bool { get { d.bool(forKey: "calOn") } set { d.set(newValue, forKey: "calOn") } }
    var calId: String { get { d.string(forKey: "calId") ?? "" } set { d.set(newValue, forKey: "calId") } }
    // 이 시각(통화 시각) 이전 녹취는 건너뜀. "yyyy-MM-dd HH:mm", 비우면 전부
    var since: String { get { d.string(forKey: "since") ?? "" } set { d.set(newValue, forKey: "since") } }
    var recordMode: RecordMode {
        get { RecordMode(rawValue: d.integer(forKey: "recordMode")) ?? .auto }
        set { d.set(newValue.rawValue, forKey: "recordMode") }
    }
    var pollMin: Int { get { max(1, d.integer(forKey: "pollMin")) } set { d.set(newValue, forKey: "pollMin") } }

    static func nowStamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    static let keys = ["recordDir", "vaultDir", "kakaoDir", "kakaoMe", "kakaoMode", "intervalMin", "quietSec", "minGapMin", "summary", "since", "pollMin", "recordMode", "kakaoOn", "aiEngine", "aiModel", "calOn", "calId", "runMode", "winStart", "winEnd"]
    // 볼트 안에서 노트를 모아 두는 폴더 (install.sh 가 config.sh 에 적음)
    var baseDir: String { let b = base["RAPPO_BASE"] ?? ""; return b.isEmpty ? "2. Areas/통화기록" : b }

    func reset() {
        for k in Settings.keys {
            d.removeObject(forKey: k)
        }
    }

    // run.sh 에 넘길 환경변수 (사용자가 직접 지정한 값만)
    var env: [String: String] {
        var e: [String: String] = [:]
        for (k, envKey) in [("recordDir", "RECORD"), ("vaultDir", "VAULT"), ("kakaoDir", "KAKAO"), ("kakaoMe", "KAKAO_ME"), ("since", "SINCE")] {
            if let v = d.string(forKey: k), !v.isEmpty { e["APP_RAPPO_" + envKey] = v }
        }
        e["APP_RAPPO_AI"] = ["auto", "local", "claude"][max(0, min(2, aiEngine))]
        if !aiModel.isEmpty && aiModel != "qwen3.5:4b" { e["APP_RAPPO_AI_MODEL"] = aiModel }
        return e
    }
}

// MARK: - FSEvents 감시

final class Watcher {
    private var stream: FSEventStreamRef?
    private let handler: ([String]) -> Void

    init?(path: String, handler: @escaping ([String]) -> Void) {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        self.handler = handler
        var ctx = FSEventStreamContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        ctx.info = Unmanaged.passUnretained(self).toOpaque()
        let cb: FSEventStreamCallback = { _, info, n, paths, _, _ in
            let me = Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            me.handler(Array(arr.prefix(n)))
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                     FSEventStreamCreateFlags(flags))
        guard let s = stream else { return nil }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
        FSEventStreamStart(s)
    }

    deinit {
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
    }
}

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let statusLine = NSMenuItem(title: "대기 중", action: nil, keyEquivalent: "")
    let lastLine = NSMenuItem(title: "마지막 실행: -", action: nil, keyEquivalent: "")
    let modeLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let recordLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let loginItem = NSMenuItem(title: "로그인 시 자동 실행", action: #selector(toggleLogin), keyEquivalent: "")

    var codeDir = ""
    // 서버(server.sh · web) 코드 폴더. 보통 codeDir 와 같고, 시험판 빌드는 따로 지정(Info.plist CNServerDir)
    var serverDir: String {
        let d = Bundle.main.infoDictionary?["CNServerDir"] as? String ?? ""
        return !d.isEmpty && FileManager.default.fileExists(atPath: d + "/server.sh") ? d : codeDir
    }
    // 맥끼리 함께 쓰는 state 폴더 (접속 계정·로그인·맥 목록·정리 설정 넘겨주기).
    // 동기화 폴더의 코드로 빌드한 앱은 그 폴더의 state. dmg 로 설치한 앱은 코드가 이 맥에만 있어서
    // (Application Support/Rappo/code) Synology 의 1.Short/Rappo…/state 를 찾아 함께 쓴다 → 맥마다 계정이 달라지지 않게.
    // 직접 정하려면: defaults write app.rappo.mac sharedStateDir <폴더>
    var stateDir: String {
        let fm = FileManager.default
        let own = serverDir + "/state"
        let pick = UserDefaults.standard.string(forKey: "sharedStateDir") ?? ""
        if !pick.isEmpty, fm.fileExists(atPath: pick) { return pick }
        guard serverDir == AppDelegate.supportCode else { return own }
        let cloud = NSHomeDirectory() + "/Library/CloudStorage"
        let bases = ((try? fm.contentsOfDirectory(atPath: cloud)) ?? []).filter { $0.hasPrefix("SynologyDrive-") }.sorted()
        var cands: [String] = []
        for b in bases { for d in ["Rappo-server-mode", "Rappo"] { cands.append("\(cloud)/\(b)/1.Short/\(d)/state") } }
        if let c = cands.first(where: { fm.fileExists(atPath: $0 + "/server-users.json") }) ?? cands.first(where: { fm.fileExists(atPath: $0 + "/macs") }) {
            return c
        }
        return own
    }
    // server.sh 에 넘길 환경: 앱 설정 + config.sh 위치(서버 폴더에 config.sh 가 없을 때 씀)
    // 맥 위젯이 이 맥 서버를 부를 때 쓰는 열쇠 (앱이 켤 때마다 새로, 서버에만 알려 줌)
    static let appKey: String = { var b = [UInt8](repeating: 0, count: 24); _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b); return b.map { String(format: "%02x", $0) }.joined() }()
    var desk: DeskWidgets?           // 바탕화면 위젯 (DeskWidgets.swift)
    var serverEnv: [String: String] { s.env.merging(["RAPPO_CONFIG": codeDir + "/config.sh", "RAPPO_BRIDGE": bridgeDir, "RAPPO_STATE": stateDir, "RAPPO_APP_KEY": AppDelegate.appKey,
                                                     "RAPPO_MAC_NAME": ThisMac.name, "RAPPO_MAC_ID": ThisMac.id]) { $1 } }
    var s: Settings!
    var settingsWC: SettingsWindow?

    var running: Process?
    var pendingArgs: [String]? = nil
    let load = LoadMonitor()
    var busyArgs: [String]? = nil     // 컴퓨터가 바빠서 미뤄 둔 정리
    var busyTimer: Timer?
    var busyNow: String? = nil
    var lastKakaoRun = Date.distantPast

    var timer: Timer?
    var recordDebounce: Timer?
    var kakaoDebounce: Timer?
    var watchers: [Watcher] = []
    var pollTimer: Timer?
    var knownRecords: Set<String>? = nil   // 주기 확인용: 마지막으로 본 녹취 파일 목록
    var dayTimer: Timer?
    var windowTimer: Timer?
    var deferredWork = false      // 정해진 시간까지 미뤄 둔 일이 있음
    var fdaWarned = false
    var catchUpQueued = false
    let events = EKEventStore()
    var calWatcher: Watcher?
    var calDebounce: Timer?
    var dayItems: [NSMenuItem] = []

    var setupWC: SetupWindow?
    var notch: NotchController?      // 화면 위쪽 가운데의 노치 패널 (Notch.swift)
    var accountsWC: AccountsWindow?
    // 역할 (Role.swift): 메인 / 접속
    var client: ClientLink?
    let roleMenuItem = NSMenuItem(title: "역할", action: nil, keyEquivalent: "")
    let roleMenu = NSMenu()
    var yieldingTo: [String: Any]? = nil      // 다른 맥에 메인을 넘겨주는 중
    var yieldSince: Date? = nil               // 넘겨주기를 시작한 때 (너무 오래 걸리면 그만둠)
    var handover: [String: Any]? = nil        // 넘겨줄 정리 설정 (준비되면)
    var takingOver = false                    // 접속 맥: 메인을 넘겨받는 중
    var offerTo: [String: Any]? = nil         // 메인 → 접속으로 바꾸며 새 메인으로 고른 접속 맥 (그 맥이 받아 가기를 기다림)

    // MARK: 서버 모드 — 이 맥이 볼트를 들고, 다른 기기는 브라우저로 접속 (server.sh → server.py)
    let serverMenuItem = NSMenuItem(title: "다른 기기 접속", action: nil, keyEquivalent: "")
    let serverMenu = NSMenu()
    let serverItem = NSMenuItem(title: "켜기", action: #selector(toggleServer), keyEquivalent: "")
    let serverAddrItem = NSMenuItem(title: "", action: #selector(copyServerAddress), keyEquivalent: "")
    let serverOpenItem = NSMenuItem(title: "웹 열기", action: #selector(openServerPage), keyEquivalent: "")
    let serverAccItem = NSMenuItem(title: "계정…", action: #selector(openAccounts), keyEquivalent: "")
    let awakeItem = NSMenuItem(title: "잠자기 막기", action: #selector(toggleAwake), keyEquivalent: "")
    let displayOffItem = NSMenuItem(title: "화면 끄기", action: #selector(displayOff), keyEquivalent: "")
    var wakeTimer: DispatchSourceTimer?, wakeSocket: DispatchSourceRead?
    var lastWakeTime = 0, lastFullWake = Date.distantPast, wakeActivity: IOPMAssertionID = 0, holdActivity: IOPMAssertionID = 0, holdTimer: DispatchSourceTimer?
    // 잠자기: 기다리는 잠자기(폰 명령 3초) · 일부러 재운 때 (화면이 다시 켜지면 지움)
    var sleepPendingAt: Date?, sleptOnPurposeAt: Date?
    /// 일부러 재워서 아직 잠들어 있거나 잠드는 중 (1분 안이거나 화면이 꺼져 있음)
    var asleepOnPurpose: Bool {
        guard let t = sleptOnPurposeAt else { return false }
        return Date().timeIntervalSince(t) < 60 || displaysAsleep()
    }
    let sleepItem = NSMenuItem(title: "잠자기…", action: #selector(confirmSleep), keyEquivalent: "")
    let shutdownItem = NSMenuItem(title: "맥 끄기…", action: #selector(confirmShutdown), keyEquivalent: "")
    var awakeID: IOPMAssertionID = 0
    var napGuard: NSObjectProtocol?      // 화면이 꺼져도 앱 낮잠(App Nap)으로 폰 요청·명령 처리가 늦어지지 않게
    var bridgeTimer: Timer?
    var statusTimer: Timer?
    var acks: [[String: Any]] = []
    let serverRemoteItem = NSMenuItem(title: "", action: #selector(remoteAccess), keyEquivalent: "")
    var server: Process?
    var serverTail = ""
    var serverStopping = false
    let serverPort = 8790

    // 코드 폴더: install.sh 로 만든 앱은 Info.plist 의 CNCodeDir, dmg 로 받은 앱은 앱 안의 코드를
    // ~/Library/Application Support/Rappo/code 로 옮겨 쓴다 (새 버전 앱이면 코드만 바꾸고 config.sh·state 는 그대로)
    static var supportCode: String {
        ProcessInfo.processInfo.environment["RAPPO_SUPPORT_DIR"] ?? (NSHomeDirectory() + "/Library/Application Support/Rappo/code")
    }
    func resolveCodeDir() -> String {
        let baked = Bundle.main.infoDictionary?["CNCodeDir"] as? String ?? ""
        let fm = FileManager.default
        if !baked.isEmpty, fm.fileExists(atPath: baked + "/run.sh") { return baked }
        guard let res = Bundle.main.resourcePath, fm.fileExists(atPath: res + "/code/run.sh") else { return baked }
        let dst = AppDelegate.supportCode
        let stamp = { (d: String) in (try? String(contentsOfFile: d + "/.bundle-stamp", encoding: .utf8)) ?? "" }
        if stamp(res + "/code") != stamp(dst) || !fm.fileExists(atPath: dst + "/run.sh") {
            try? fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
            p.arguments = ["-a", "--delete", "--exclude", "config.sh", "--exclude", "state/", res + "/code/", dst + "/"]
            try? p.run(); p.waitUntilExit()
        }
        return dst
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // 맥이 잠드는 것은 막지 않고(잠자기·자동 잠은 그대로), 낮잠만 막는다
        napGuard = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Rappo: 폰 요청에 바로 답하기")
        // dmg 안에서 바로 연 경우: 응용 프로그램 폴더로 옮기라고 안내
        if Bundle.main.bundlePath.hasPrefix("/Volumes/"), Bundle.main.infoDictionary?["CNCodeDir"] == nil {
            let a = NSAlert()
            a.messageText = "Rappo 를 응용 프로그램 폴더로 옮겨 주세요"
            a.informativeText = "디스크 이미지(dmg) 창에서 Rappo 아이콘을 'Applications' 폴더로 끌어다 놓은 뒤, 응용 프로그램 폴더에서 Rappo 를 열어 주세요."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        codeDir = resolveCodeDir()
        s = Settings(codeDir: codeDir)
        buildMenu()
        setIcon(busy: false)
        startUpdater()                               // 메인·접속 맥 모두 (dmg 로 설치한 앱만 실제로 함)
        // 예전 'AI·보기만'으로 설치한 맥 = 이제 접속 맥 (정리는 메인 맥이 하고, 이 맥은 노치·메뉴로 메인에 붙는다)
        if isViewer && UserDefaults.standard.string(forKey: "rappoRole") != Role.client.rawValue {
            UserDefaults.standard.set(Role.client.rawValue, forKey: "rappoRole")
            buildRoleMenu(); serverMenuItem.isHidden = true
        }
        // 처음 여는 맥: 다른 맥이 이미 메인으로 돌고 있으면 접속 모드로 시작 (메인 두 대 막기)
        if UserDefaults.standard.string(forKey: "rappoRole") == nil {
            UserDefaults.standard.set(otherMain() != nil ? Role.client.rawValue : Role.main.rawValue, forKey: "rappoRole")
            buildRoleMenu(); serverMenuItem.isHidden = isClient
        }
        // 메인이었는데 꺼진 사이 다른 맥이 대신 맡았으면: 접속으로 시작 (메인 두 대 막기) — 돌려주기는 접속 모드에서
        if stepDownIfReplaced(atLaunch: true) { buildRoleMenu(); serverMenuItem.isHidden = true }
        // 접속 모드: 정리·서버는 메인 맥이 한다 — 여기서는 노치·메뉴만
        if isClient { startClient(); return }
        // 아직 설치 전(config.sh 없음)이면 설치 창부터
        if !FileManager.default.fileExists(atPath: codeDir + "/config.sh") {
            statusLine.title = "⚠️ 설치 필요 — Rappo 를 다시 여세요"
            openSetup()
            return
        }
        startServices()
        if UserDefaults.standard.bool(forKey: "serverOn") { startServer() }
    }

    func openSetup() {
        if setupWC == nil { setupWC = SetupWindow(codeDir: codeDir, app: self) }
        NSApp.activate(ignoringOtherApps: true)
        setupWC?.showWindow(nil)
        setupWC?.window?.makeKeyAndOrderFront(nil)
    }
    // 설치 창에서 설치를 마치면
    func setupDone() {
        s = Settings(codeDir: codeDir)
        startServices()
    }

    var isViewer: Bool { s.base["RAPPO_ROLE"] == "viewer" }

    func startServices() {
        if notch == nil { notch = NotchController(app: self) }
        notch?.apply()
        // AI·보기만으로 설치한 맥: 녹음·카톡 정리와 캘린더 반영은 다른 맥이 한다 (겹치지 않게 여기서는 아무것도 돌리지 않음)
        if isViewer {
            // 설치 창에서 'AI·보기만'을 고른 경우: 접속 맥으로 (설치 창이 없으면 바로 다시 열어 접속 모드로)
            UserDefaults.standard.set(Role.client.rawValue, forKey: "rappoRole")
            if setupWC == nil { relaunch() }
            return
        }
        applySettings()
        load.start()
        setAwake(UserDefaults.standard.bool(forKey: "keepAwake"))
        startBridge()
        // 메인: 이 맥 정보·정리 설정을 공유 폴더에 (다른 맥이 메인을 찾고, 넘겨받을 때 씀)
        publishMac(); saveMainSettings(); refreshRoleMenu()
        try? FileManager.default.removeItem(atPath: bridgeDir + "/client-status.json")   // 접속 맥이던 때의 상태 (헷갈리지 않게)
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.saveMainSettings(); self?.refreshRoleMenu() }
        // 화면이 꺼지고 켜질 때 바로 상태를 남긴다 (폰 위젯의 '화면 꺼짐' 표시)
        for nm in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: nm, object: nil, queue: .main) { [weak self] _ in
                if nm == NSWorkspace.screensDidWakeNotification, let self = self, self.sleptOnPurposeAt != nil, !self.displaysAsleep() {
                    self.sleptOnPurposeAt = nil
                    if !self.isClient, !self.stepDownIfReplaced(atLaunch: false) { self.publishMac() }       // 깼다 — '일부러 재움' 표시를 지운다
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.writeStatus() }
            }
        }
        // 1분마다 '살아 있음' 신호 (접속 맥이 메인이 꺼졌는지 판단) + 꺼진 사이(잠자기 등) 다른 맥이 대신 맡았는지
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self = self, !self.isClient else { return }
            if !self.stepDownIfReplaced(atLaunch: false) { self.publishMac() }
        }
        // 시작 직후 한 번 (동기화가 붙을 시간을 조금 준다)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.request(["--kakao-db"]) }
        startKakaoFinder()                           // 카톡 내보내기 파일 자동으로 찾아 가져오기 — KakaoFind.swift
        // 챙길 날 알림: 시작 30초 뒤, 그다음 1시간마다 (7·3·1일 전과 당일, 한 번씩)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkDays() }
        dayTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in self?.checkDays(); self?.syncCalendar(); self?.exportEvents() }
        windowTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.checkWindow() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 35) { [weak self] in self?.syncCalendar(); self?.exportEvents() }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: events, queue: .main) { [weak self] _ in
            self?.calDebounce?.invalidate()
            self?.calDebounce = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in self?.exportEvents() }
        }
    }

    // 이미 실행 중일 때 앱을 다시 열면(Finder 더블클릭 등) 설정 창
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if isClient { if client?.connected != true { connectMain() } else { openSettings() }; return false }
        if !FileManager.default.fileExists(atPath: codeDir + "/config.sh") { openSetup(); return false }
        openSettings()
        return false
    }

    // 설정이 바뀔 때마다 감시·타이머를 다시 건다
    func applySettings() {
        registerHotkey()
        watchers.removeAll()
        // 옵시디언에서 녹음한 회의 (볼트/<저장 폴더>/회의/녹음)
        let meetDir = s.vaultDir + "/" + s.baseDir + "/회의/녹음"
        if FileManager.default.fileExists(atPath: s.vaultDir + "/.obsidian") {
            try? FileManager.default.createDirectory(atPath: meetDir, withIntermediateDirectories: true)
            if let w = Watcher(path: meetDir, handler: { [weak self] _ in self?.recordChanged() }) { watchers.append(w) }
        }
        // 옵시디언 플러그인이 calendar.json 을 고치면 바로 캘린더에 반영
        calWatcher = Watcher(path: pluginDir) { [weak self] paths in
            if paths.contains(where: { $0.hasSuffix("calendar-edits.json") }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.applyEdits() }
            }
            guard paths.contains(where: { $0.hasSuffix("calendar.json") }) else { return }
            self?.calDebounce?.invalidate()
            self?.calDebounce = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.syncCalendar() }
        }
        timer?.invalidate(); timer = nil
        recordDebounce?.invalidate(); kakaoDebounce?.invalidate()
        pollTimer?.invalidate()
        knownRecords = nil
        // 네트워크 드라이브(SMB 등)는 다른 기기가 넣은 파일을 FSEvents 로 알려주지 않으므로 직접 확인
        let network = isNetworkVolume(s.recordDir)
        var useWatch = true, usePoll = true
        switch s.recordMode {
        case .auto: useWatch = !network; usePoll = network
        case .change: usePoll = false
        case .poll: useWatch = false
        case .both: break
        }
        if usePoll {
            pollRecords()
            pollTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(s.pollMin * 60), repeats: true) { [weak self] _ in
                self?.pollRecords()
            }
        }
        var watching = false
        if useWatch, let w = Watcher(path: s.recordDir, handler: { [weak self] _ in self?.recordChanged() }) {
            watchers.append(w)
            watching = true
        }
        let where_ = network ? "네트워크 드라이브" : "로컬 폴더"
        switch (watching, usePoll) {
        case (true, true): recordLine.title = "녹취: 변경 감지 + \(s.pollMin)분마다 확인 (\(where_))"
        case (true, false): recordLine.title = "녹취: 변경 감지 (\(where_))"
        case (false, true): recordLine.title = "녹취: \(s.pollMin)분마다 새 파일 확인 (\(where_))"
        case (false, false): recordLine.title = "녹취: 감시 안 함 — 폴더를 확인하세요"
        }
        let mode = s.kakaoMode
        if !s.kakaoOn { modeLine.title = "카톡: 가져오지 않음"; return }
        if mode != .interval {
            if let w = Watcher(path: kakaoDBDir, handler: { [weak self] paths in self?.kakaoDBChanged(paths) }) {
                watchers.append(w)
            }
            if let w = Watcher(path: s.kakaoDir, handler: { [weak self] _ in self?.kakaoChanged() }) {
                watchers.append(w)
            }
        }
        if mode != .change {
            timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(s.intervalMin * 60), repeats: true) { [weak self] _ in
                self?.request(["--kakao-db"])
            }
        }
        switch mode {
        case .change: modeLine.title = "카톡: 변경 감지"
        case .interval: modeLine.title = "카톡: \(s.intervalMin)분마다"
        case .both: modeLine.title = "카톡: 변경 감지 + \(s.intervalMin)분마다"
        }
    }

    func buildMenu() {
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        add("지금 정리", #selector(runNow), "r", icon: "arrow.clockwise")
        add("라포 홈", #selector(openDashboard), "d", icon: "house")
        menu.addItem(.separator())
        // 다른 기기 접속: 켜기 · 주소 복사 · 웹 열기 · 계정 은 하위 메뉴로
        // 역할: 메인 / 접속 · 역할 바꾸기
        buildRoleMenu()
        menu.addItem(roleMenuItem)
        serverMenuItem.image = AppDelegate.symbol("antenna.radiowaves.left.and.right")
        serverMenuItem.submenu = serverMenu
        menu.addItem(serverMenuItem)
        serverItem.target = self
        serverMenu.addItem(serverItem)
        serverMenu.addItem(.separator())
        for (m, icon) in [(serverAddrItem, "house"), (serverRemoteItem, "globe"), (serverOpenItem, "safari"), (serverAccItem, "person.2")] {
            m.target = self
            m.image = AppDelegate.symbol(icon)
            serverMenu.addItem(m)
        }
        menu.addItem(.separator())
        awakeItem.target = self
        awakeItem.image = AppDelegate.symbol("cup.and.saucer")
        awakeItem.toolTip = "맥은 깨어 있고 화면만 꺼져요"
        menu.addItem(awakeItem)
        displayOffItem.target = self
        displayOffItem.image = AppDelegate.symbol("moon")
        menu.addItem(displayOffItem)
        sleepItem.target = self
        sleepItem.image = AppDelegate.symbol("zzz")
        sleepItem.toolTip = "3초 뒤 맥이 잠들어요. 폰 라포의 '맥 깨우기'로 다시 깨워요"
        menu.addItem(sleepItem)
        shutdownItem.target = self
        shutdownItem.image = AppDelegate.symbol("power")
        shutdownItem.toolTip = "맥을 완전히 꺼요. 폰으로는 다시 켤 수 없어요"
        menu.addItem(shutdownItem)
        if desk == nil { desk = DeskWidgets(app: self) }
        menu.addItem(desk!.menuItem())
        menu.addItem(.separator())
        if canSelfUpdate { menu.addItem(buildUpdateMenu()) }      // 자동 업데이트 (dmg 설치) — Update.swift
        add("설정", #selector(openSettings), ",", icon: "gearshape")
        add("종료", #selector(quit), "q", icon: "power")
        item.menu = menu
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.desk?.restore() }    // 켜 둔 위젯 다시 (서버가 뜬 뒤)
        refreshServerMenu()
        serverMenuItem.isHidden = isClient        // 접속 맥은 서버를 돌리지 않음
        updateStatus()
    }

    // 메뉴·설정창에 쓰는 SF Symbol (없으면 nil — 글만 보임)
    static func symbol(_ name: String, size: CGFloat = 13) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    }

    // 메뉴 맨 위 한 줄: 지금 상태 · 마지막 정리 시각
    var lastRun = ""
    var lastError = false
    // 정리 실패가 이어지면: 몇 번째인지·언제부터·왜 (메뉴·폰 위젯에 보임). 앱을 다시 열어도 남게 저장.
    var failCount: Int { get { UserDefaults.standard.integer(forKey: "failCount") } set { UserDefaults.standard.set(newValue, forKey: "failCount") } }
    var failSince: Double { get { UserDefaults.standard.double(forKey: "failSince") } set { UserDefaults.standard.set(newValue, forKey: "failSince") } }
    var lastOK: Double { get { UserDefaults.standard.double(forKey: "lastOK") } set { UserDefaults.standard.set(newValue, forKey: "lastOK") } }
    var failReason: String { get { UserDefaults.standard.string(forKey: "failReason") ?? "" } set { UserDefaults.standard.set(newValue, forKey: "failReason") } }
    var lastRunAt: Double { get { UserDefaults.standard.double(forKey: "lastRunAt") } set { UserDefaults.standard.set(newValue, forKey: "lastRunAt") } }
    var runStartedAt = 0.0

    /// 로그 끝부분만 (10초마다 상태를 쓸 때 몇 MB 로그를 통째로 읽지 않게)
    func logEnd(_ bytes: Int) -> String? {
        guard let h = FileHandle(forReadingAtPath: s.homeDir + "/logs/rappo.log") else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        guard let d = try? h.readToEnd() else { return nil }
        var s = String(decoding: d, as: UTF8.self)
        if size > UInt64(bytes), let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }   // 잘린 첫 줄 버림
        return s
    }

    /// 로그의 마지막 실행에서 실패 이유 한 줄 (경로는 폴더 이름만 — 폰에 보여도 되게)
    func failReasonFromLog() -> String {
        guard let t = logEnd(64_000) else { return "" }
        let lines = t.split(separator: "\n").map(String.init)
        let start = lines.lastIndex(where: { $0.hasPrefix("────────") }) ?? 0
        let run = lines[start...]
        guard let l = run.last(where: { $0.range(of: "^[A-Za-z.]*(Error|Exception)\\b", options: .regularExpression) != nil })
                ?? run.last(where: { $0.contains("실패") }) else { return "" }
        let kind = String(l.prefix(while: { $0 != ":" }))
        var folder = ""
        if let q = l.range(of: "'(/[^']+)'", options: .regularExpression) {
            let path = String(l[q]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            folder = (path as NSString).deletingLastPathComponent.components(separatedBy: "/").last ?? ""
        }
        let names = ["FileNotFoundError": "파일을 찾지 못함", "PermissionError": "권한 없음", "FileExistsError": "이미 있는 파일과 충돌",
                     "TimeoutError": "시간 초과", "ConnectionError": "연결 안 됨", "MemoryError": "메모리 부족"]
        if let k = names[kind] { return folder.isEmpty ? k : "\(k) · \(folder) 폴더" }
        return String(l.trimmingCharacters(in: .whitespaces).prefix(60))
    }
    func updateStatus(_ now: String? = nil) {
        if isClient { statusLine.title = now ?? clientStatus; statusLine.toolTip = client?.base; notch?.model.busy = false; return }
        let state = now ?? (running != nil ? "정리 중…" : "대기")
        var t = "● " + state
        if s.kakaoOn && !hasFullDiskAccess { t = "⚠️ 권한 필요 — 카톡 못 읽음" }
        if s.runMode != 0 && running == nil {
            t += s.inWindow() ? " · 정리 시간" : (deferredWork ? " · 🌙 \(s.winStart)시에 정리" : "")
        }
        if running == nil, let why = busyNow, busyArgs != nil { t = "⏸ 바빠서 미룸 (\(why))" }
        if !lastRun.isEmpty { t += " · \(lastRun) 정리함" + (lastError ? " ⚠️" : "") }
        statusLine.title = t
        notch?.model.busy = running != nil
        if failCount > 1, !lastRun.isEmpty { statusLine.title = t.replacingOccurrences(of: " ⚠️", with: " ⚠️ \(failCount)번째 실패") }
        statusLine.toolTip = lastError ? "마지막 정리에 문제가 있었어요" + (failReason.isEmpty ? "" : " (\(failReason))") + " — 설정 › 로그 에서 확인" : nil
    }

    func add(_ title: String, _ sel: Selector, _ key: String, icon: String? = nil) {
        let m = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        m.target = self
        if let i = icon { m.image = AppDelegate.symbol(i) }
        menu.addItem(m)
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateStatus()
        // 상태 줄 아래에 14일 안의 챙길 날 (최대 3개)
        for m in dayItems { menu.removeItem(m) }
        dayItems = upcomingDays().filter { $0.dday <= 14 }.prefix(3).map { e in
            let m = NSMenuItem(title: "\(e.icon) \(e.dday == 0 ? "오늘" : "D-\(e.dday)") · \(e.title)", action: #selector(openDashboard), keyEquivalent: "")
            m.target = self
            m.toolTip = e.sub
            return m
        }
        for (i, m) in dayItems.enumerated() { menu.insertItem(m, at: 1 + i) }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        refreshServerMenu()
    }

    func setIcon(busy: Bool) {
        item.button?.image = AppDelegate.barIcon(busy: busy)
        item.button?.toolTip = "Rappo"
        updateStatus()
    }

    // 로고와 같은 모양: 대각선으로 다가선 두 원의 교집합
    static func barIcon(busy: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            let l = NSRect(x: 2.2, y: 6.0, width: 10.6, height: 10.6)   // 왼쪽 위
            let r = NSRect(x: 7.4, y: 1.4, width: 10.6, height: 10.6)   // 오른쪽 아래
            NSColor.black.set()
            let lp = NSBezierPath(ovalIn: l), rp = NSBezierPath(ovalIn: r)
            lp.lineWidth = 1.1; rp.lineWidth = 1.1
            if busy { lp.stroke() } else { lp.fill() }   // 기본: 왼쪽 원 채움, 정리 중: 겹친 곳만
            rp.stroke()
            NSGraphicsContext.saveGraphicsState()
            lp.addClip()
            NSBezierPath(ovalIn: r).fill()   // 교집합
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Rappo"
        return img
    }

    // MARK: 변경 감지

    func recordChanged() {
        recordDebounce?.invalidate()
        recordDebounce = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            self?.request([])
        }
    }

    func pollRecords() {
        let dir = s.recordDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
            let now = Set(names.filter { !$0.hasPrefix(".") })
            DispatchQueue.main.async {
                guard let self = self, dir == self.s.recordDir else { return }
                if let old = self.knownRecords, !now.subtracting(old).isEmpty { self.recordChanged() }
                self.knownRecords = now
            }
        }
    }

    // 카톡 DB 파일(78자리 hex 이름, -wal/-shm 포함)만 반응
    func kakaoDBChanged(_ paths: [String]) {
        let hit = paths.contains { p in
            let name = (p as NSString).lastPathComponent
            let stem = name.split(separator: "-").first.map(String.init) ?? name
            return stem.count == 78 && stem.allSatisfy { $0.isHexDigit }
        }
        if hit { kakaoChanged() }
    }

    // 대화 중엔 계속 바뀌므로, 조용해진 뒤 + 최소 간격을 지켜서 실행
    func kakaoChanged() {
        kakaoDebounce?.invalidate()
        let earliest = lastKakaoRun.addingTimeInterval(TimeInterval(s.minGapMin * 60))
        let wait = max(TimeInterval(s.quietSec), earliest.timeIntervalSinceNow)
        kakaoDebounce = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            self?.request(["--kakao-db"])
        }
        if running == nil { updateStatus("카톡 새 대화 — 곧 정리") }
    }

    // MARK: 실행

    func request(_ args: [String], manual: Bool = false) {
        if isClient { return }                       // 접속 맥은 정리하지 않음 (지금 정리 → 메인 맥에)
        if yieldingTo != nil { return }              // 메인을 넘겨주는 중: 새 정리는 시작하지 않음
        if isViewer { alert("이 맥은 AI·보기만이에요", "녹음·카톡 정리는 다른 맥에서 해요. 이 맥에서도 정리하려면 Rappo 를 다시 설치하며 '이 맥에서 정리하기'를 골라 주세요."); return }
        var args = args
        // 정리 시간: 정해진 시간 밖이면 미루거나(모두) AI 만 미룬다. 직접 누른 '지금 정리하기'는 바로.
        if !manual && !s.inWindow() && !args.contains("--catch-up") && !args.contains("--setup-obsidian") {
            if s.runMode == 2 { deferredWork = true; updateStatus(); return }
            if s.runMode == 1 && !args.contains("--resummarize") { args.append("--no-summary"); deferredWork = true }
        }
        if !s.summary && !args.contains("--resummarize") && !args.contains("--no-summary") { args.append("--no-summary") }
        if !s.kakaoOn { args.removeAll { $0 == "--kakao-db" } }
        // 게임 등으로 컴퓨터가 바쁘면 (CPU·GPU·메모리) 미뤘다가 2분마다 다시 본다. 직접 누른 '지금 정리하기'·설정 작업은 바로.
        if !manual && !args.contains("--setup-obsidian") && !args.contains("--enroll"), let why = load.busyReason() {
            if busyArgs == nil || args.contains("--kakao-db") { busyArgs = args }
            busyNow = why
            updateStatus()
            if busyTimer == nil {
                busyTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
                    guard let self = self, let next = self.busyArgs else { return }
                    if let why = self.load.busyReason() { self.busyNow = why; self.updateStatus(); return }
                    self.busyTimer?.invalidate(); self.busyTimer = nil
                    self.busyArgs = nil; self.busyNow = nil
                    self.request(next)
                }
            }
            return
        }
        if running != nil {
            if pendingArgs == nil || args.contains("--kakao-db") { pendingArgs = args }
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [codeDir + "/run.sh"] + args
        p.environment = ProcessInfo.processInfo.environment.merging(s.env) { $1 }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.finished(proc) }
        }
        do {
            try p.run()
            running = p
            runStartedAt = Date().timeIntervalSince1970
            if args.contains("--kakao-db") { lastKakaoRun = Date() }
            setIcon(busy: true)
        } catch {
            lastLine.title = "실행 실패: \(error.localizedDescription)"
        }
    }

    func finished(_ p: Process) {
        running = nil
        setIcon(busy: false)
        defer {
            if running == nil, pendingArgs == nil, catchUpQueued { catchUpQueued = false; request(["--catch-up"], manual: true) }
        }
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        let ok = p.terminationStatus == 0 ? "" : " (오류 \(p.terminationStatus) — 로그 확인)"
        lastLine.title = "마지막 실행: \(f.string(from: Date()))\(ok)"
        lastRun = f.string(from: Date())
        lastError = p.terminationStatus != 0
        lastRunAt = Date().timeIntervalSince1970
        let a0 = p.arguments ?? []
        if !a0.contains("--setup-obsidian") && !a0.contains("--enroll") {
            if lastError {
                if failCount == 0 { failSince = lastRunAt }
                failCount += 1
                failReason = failReasonFromLog()
            } else { failCount = 0; failSince = 0; failReason = ""; lastOK = lastRunAt }
        }
        // 권한이 풀려 카톡을 못 읽으면 한 번 알림 (앱을 다시 빌드하면 macOS 가 권한을 풀 때가 있음)
        if s.kakaoOn && !hasFullDiskAccess && !fdaWarned {
            fdaWarned = true
            notify("카카오톡 대화를 읽지 못했어요", "시스템 설정 › 전체 디스크 접근 권한에서 Rappo 를 껐다 켜 주세요", header: "Rappo")
        }
        updateStatus()
        settingsWC?.refreshStatus()
        let a = p.arguments ?? []
        if a.contains("--setup-obsidian") {
            if p.terminationStatus == 0 {
                alert("옵시디언 설치 완료", "볼트에 '\(s.baseDir)/라포 홈'과 Rappo 플러그인을 넣었습니다.\n옵시디언을 다시 열고, 물어보면 '플러그인 사용(신뢰)'을 눌러 주세요.")
            } else { alert("옵시디언 설치 실패", "로그 보기에서 내용을 확인해 주세요.") }
        } else if a.contains("--enroll") {
            alert(p.terminationStatus == 0 ? "내 목소리를 등록했습니다" : "목소리 등록 실패", p.terminationStatus == 0 ? "다음 통화부터 '나'를 구분합니다." : "로그 보기에서 내용을 확인해 주세요.")
        }
        if let next = pendingArgs {
            pendingArgs = nil
            request(next)
        }
    }

    @objc func runNow() {
        if isClient {                                // 접속 맥: 메인 맥에 '지금 정리'
            client?.call("POST", "/api/mac", body: ["op": "run"]) { [weak self] j, err in
                self?.notify(err == nil ? "메인 맥에 정리를 부탁했어요" : "정리를 부탁하지 못했어요", err ?? (j?["msg"] as? String ?? ""), header: "Rappo 접속")
            }
            return
        }
        // 지금 정리하기: 미뤄 둔 AI 정리까지 한꺼번에
        request(["--kakao-db"], manual: true)
        if s.runMode != 0 || deferredWork { catchUpQueued = true; deferredWork = false }
    }
    // 정해진 시간이 되면 몰아서: 새 녹취·카톡 → 미뤄 둔 AI 정리 (하루 한 번 + 그 뒤 생긴 일)
    func checkWindow() {
        guard s.runMode != 0, s.inWindow() else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: Date())
        let ud = UserDefaults.standard
        guard deferredWork || ud.string(forKey: "lastCatchUp") != today else { return }
        ud.set(today, forKey: "lastCatchUp")
        deferredWork = false
        request(s.kakaoOn ? ["--kakao-db"] : [], manual: true)
        catchUpQueued = true
        updateStatus()
    }
    @objc func runRecordings() { request([]) }
    @objc func runResummarize() { request(["--resummarize"], manual: true) }

    // MARK: 열기

    @objc func openSettings() {
        if settingsWC == nil {
            settingsWC = SettingsWindow(settings: s, app: self)
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWC?.load()
        settingsWC?.showWindow(nil)
        settingsWC?.window?.makeKeyAndOrderFront(nil)
    }
    @objc func openLog() {
        let log = s.homeDir + "/logs/rappo.log"
        if FileManager.default.fileExists(atPath: log) {
            NSWorkspace.shared.open([URL(fileURLWithPath: log)],
                                    withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        } else {
            alert("아직 로그가 없습니다.", log)
        }
    }
    @objc func openRecord() { openDir(s.recordDir) }
    @objc func openNotes() { openDir(s.vaultDir + "/" + s.baseDir) }

    var dashboardPath: String {
        let home = s.vaultDir + "/" + s.baseDir + "/라포 홈.md"
        let old = s.vaultDir + "/" + s.baseDir + "/통화기록 대시보드.md"
        return FileManager.default.fileExists(atPath: home) || !FileManager.default.fileExists(atPath: old) ? home : old
    }
    // MARK: 챙길 날 (옵시디언 Rappo 플러그인이 쓰는 upcoming.json)
    struct DayEvent { let date: String; let title: String; let sub: String; let dday: Int
        var icon: String { title.contains("생일") ? "🎂" : title.contains("기념일") || title.contains("주년") ? "💐" : "🗓" } }

    func upcomingDays() -> [DayEvent] {
        let p = s.vaultDir + "/.obsidian/plugins/rappo/upcoming.json"
        guard let data = FileManager.default.contents(atPath: p),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let evs = obj["events"] as? [[String: Any]] else { return [] }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let cal = Calendar.current, today = cal.startOfDay(for: Date())
        return evs.compactMap { e -> DayEvent? in
            guard let ds = e["date"] as? String, let t = e["title"] as? String, let d = f.date(from: ds) else { return nil }
            let n = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: d)).day ?? -1
            return n >= 0 ? DayEvent(date: ds, title: t, sub: e["sub"] as? String ?? "", dday: n) : nil
        }.sorted { $0.dday < $1.dday }
    }

    func checkDays() {
        let ud = UserDefaults.standard
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let todayS = f.string(from: Date())
        // 지난 날짜의 기록은 지운다
        var sent = Set((ud.stringArray(forKey: "dayNotified") ?? []).filter { String($0.prefix(10)) >= todayS })
        for e in upcomingDays() where [7, 3, 1, 0].contains(e.dday) {
            let key = "\(e.date)|\(e.title)|\(e.dday)"
            if sent.contains(key) { continue }
            sent.insert(key)
            let head = e.dday == 0 ? "오늘은 \(e.title)" : "\(e.dday)일 뒤 \(e.title)"
            notify(head, e.sub.isEmpty ? e.date : "\(e.date) · \(e.sub)")
        }
        ud.set(Array(sent), forKey: "dayNotified")
    }

    // MARK: 캘린더 (calendar.json → EventKit)
    var pluginDir: String { s.vaultDir + "/.obsidian/plugins/rappo" }
    var calAccess: Bool {
        let st = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14, *) { return st == .fullAccess }
        return st == .authorized
    }
    func requestCalendar(_ done: @escaping (Bool) -> Void) {
        let back: (Bool, Error?) -> Void = { ok, _ in DispatchQueue.main.async { done(ok) } }
        if #available(macOS 14, *) { events.requestFullAccessToEvents(completion: back) }
        else { events.requestAccess(to: .event, completion: back) }
    }
    func writableCalendars() -> [EKCalendar] {
        guard calAccess else { return [] }
        return events.calendars(for: .event).filter { $0.allowsContentModifications }
            .sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
    }
    func calLabel(_ c: EKCalendar) -> String { "\(c.source.title) · \(c.title)" }

    func syncCalendar() {
        guard s.calOn, calAccess else { return }
        events.reset()
        guard let cal = events.calendar(withIdentifier: s.calId) ?? events.defaultCalendarForNewEvents,
              let data = FileManager.default.contents(atPath: pluginDir + "/calendar.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["events"] as? [[String: Any]] else { return }
        let ud = UserDefaults.standard
        var added = ud.dictionary(forKey: "calAdded") as? [String: String] ?? [:]
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        var n = 0
        var sigs = ud.dictionary(forKey: "calSig") as? [String: String] ?? [:]
        for e in list {
            guard let id = e["id"] as? String, let title = e["title"] as? String, let ds = e["date"] as? String else { continue }
            let time = e["time"] as? String ?? ""
            let note = (e["notes"] as? String ?? "") + "\n\n— Rappo"
            // 서명(바뀐 게 있는지 비교): 앱을 다시 켜도 같은 값이 나오게 직접 계산
            let sig = "\(title)|\(ds)|\(time)|\(note.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) })"
            f.dateFormat = time.isEmpty ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
            guard let start = f.date(from: time.isEmpty ? ds : "\(ds) \(time)") else { continue }
            // 이미 넣은 일정: 할 일(노트)이 바뀌었으면 캘린더 일정도 고친다 (지우지는 않음)
            if let eid = added[id] {
                if (e["update"] as? Bool) == true, sigs[id] != nil, sigs[id] != sig, let ev = events.event(withIdentifier: eid) {
                    ev.title = title
                    ev.notes = note
                    if time.isEmpty { ev.isAllDay = true; ev.startDate = start; ev.endDate = start }
                    else { ev.isAllDay = false; ev.startDate = start; ev.endDate = start.addingTimeInterval(3600) }
                    do { try events.save(ev, span: .thisEvent, commit: false); n += 1 } catch { NSLog("Rappo 일정 고치기 실패: \(error)") }
                }
                sigs[id] = sig
                continue
            }
            sigs[id] = sig
            let ev = EKEvent(eventStore: events)
            ev.calendar = cal
            ev.title = title
            ev.notes = (e["notes"] as? String ?? "") + "\n\n— Rappo"
            if time.isEmpty {
                ev.isAllDay = true; ev.startDate = start; ev.endDate = start
                ev.addAlarm(EKAlarm(relativeOffset: -15 * 3600))   // 전날 오전 9시
            } else {
                ev.startDate = start; ev.endDate = start.addingTimeInterval(3600)
                ev.addAlarm(EKAlarm(relativeOffset: -3600))         // 1시간 전
            }
            do { try events.save(ev, span: .thisEvent, commit: false); added[id] = ev.eventIdentifier ?? "?"; n += 1 }
            catch { NSLog("Rappo 캘린더 저장 실패: \(error)") }
        }
        // 지우기: 플러그인에서 사용자가 '캘린더에서도 지우기'를 확인한 것만
        var removed: [String] = []
        for id in (obj["remove"] as? [String]) ?? [] {
            guard let eid = added[id] else { continue }
            if let ev = events.event(withIdentifier: eid) {
                do { try events.remove(ev, span: .thisEvent, commit: false); n += 1 } catch { NSLog("Rappo 캘린더 지우기 실패: \(error)") }
            }
            added.removeValue(forKey: id); removed.append(id)
        }
        if n > 0 { try? events.commit() }
        ud.set(added, forKey: "calAdded")
        ud.set(sigs, forKey: "calSig")
        // 플러그인이 '캘린더에 들어감'을 보여 줄 수 있게
        let done: [String: Any] = ["calendar": calLabel(cal), "ids": Array(added.keys), "removed": removed]
        if let out = try? JSONSerialization.data(withJSONObject: done, options: [.prettyPrinted]) {
            let p = pluginDir + "/calendar-done.json"
            if FileManager.default.contents(atPath: p) != out { try? out.write(to: URL(fileURLWithPath: p)) }
        }
        if n - removed.count > 0 { notify("캘린더에 \(n - removed.count)개 넣었어요", calLabel(cal)) }
        exportEvents()
    }

    // 라포 홈의 캘린더 칸: 1년 전 ~ 1년 뒤 일정을 플러그인 폴더에 (맥 캘린더에 연결된 구글 캘린더 포함)
    func exportEvents() {
        guard calAccess, !s.vaultDir.isEmpty, FileManager.default.fileExists(atPath: pluginDir) else { return }
        // 이번 달 달력(6주) + 앞으로 2주: 이번 달 1일이 든 주의 일요일부터 6주, 그리고 오늘부터 14일 중 늦은 쪽까지
        var cal = Calendar(identifier: .gregorian); cal.firstWeekday = 1
        let today0 = cal.startOfDay(for: Date())
        let thisMonth = cal.date(from: cal.dateComponents([.year, .month], from: today0)) ?? today0
        // 라포 홈 달력에서 ‹ › 로 넘겨 볼 수 있게: 1년 전 ~ 1년 뒤 (각 달 달력의 6주 칸까지)
        let first = cal.date(byAdding: .month, value: -12, to: thisMonth) ?? thisMonth
        let start = cal.date(byAdding: .day, value: -(cal.component(.weekday, from: first) - 1), to: first) ?? first
        guard let lastMonth = cal.date(byAdding: .month, value: 13, to: thisMonth) else { return }
        let end = cal.date(byAdding: .day, value: 14, to: lastMonth) ?? lastMonth
        let pred = events.predicateForEvents(withStart: start, end: end, calendars: nil)
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = TimeZone.current
        func hex(_ c: CGColor?) -> String {
            guard let c = c, let rgb = NSColor(cgColor: c)?.usingColorSpace(.sRGB) else { return "#7c5cff" }
            return String(format: "#%02x%02x%02x", Int(rgb.redComponent * 255), Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255))
        }
        let list: [[String: Any]] = events.events(matching: pred).sorted { $0.startDate < $1.startDate }.prefix(6000).map { e in
            ["id": e.eventIdentifier ?? "", "title": e.title ?? "", "start": f.string(from: e.startDate), "end": f.string(from: e.endDate), "allDay": e.isAllDay,
             "color": hex(e.calendar.cgColor), "calendar": e.calendar.title, "calId": e.calendar.calendarIdentifier,
             "editable": e.calendar.allowsContentModifications, "location": e.location ?? "", "notes": e.notes ?? ""]
        }
        let cals = events.calendars(for: .event).filter { $0.allowsContentModifications }.map { ["id": $0.calendarIdentifier, "title": $0.title, "color": hex($0.cgColor)] }
        // 라포 홈에서 골라 보기용: 모든 캘린더 (계정별)
        let allCals = events.calendars(for: .event).sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
            .map { ["id": $0.calendarIdentifier, "title": $0.title, "color": hex($0.cgColor), "source": $0.source.title] }
        let obj: [String: Any] = ["made": f.string(from: Date()), "events": list, "calendars": cals, "allCalendars": allCals, "defaultCal": s.calId]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: pluginDir + "/calendar-events.json"))
        }
    }

    // 옵시디언 라포 홈에서 고친 일정 (calendar-edits.json: [{op: add|update|delete, id, title, start, end, allDay, location, notes, calId}])
    func applyEdits() {
        let p = pluginDir + "/calendar-edits.json"
        guard calAccess, let data = FileManager.default.contents(atPath: p),
              let ops = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], !ops.isEmpty else { return }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = TimeZone.current
        let fd = DateFormatter(); fd.locale = Locale(identifier: "en_US_POSIX"); fd.dateFormat = "yyyy-MM-dd'T'HH:mm"
        func date(_ v: Any?) -> Date? { guard let s = v as? String else { return nil }; return f.date(from: s) ?? fd.date(from: String(s.prefix(16))) }
        var n = 0
        for o in ops {
            let op = o["op"] as? String ?? ""
            do {
                if op == "delete", let id = o["id"] as? String, let ev = events.event(withIdentifier: id) {
                    try events.remove(ev, span: .thisEvent, commit: false); n += 1
                } else if op == "add" || op == "update" {
                    let ev: EKEvent
                    if op == "update", let id = o["id"] as? String, let old = events.event(withIdentifier: id) { ev = old }
                    else {
                        ev = EKEvent(eventStore: events)
                        ev.calendar = (o["calId"] as? String).flatMap { events.calendar(withIdentifier: $0) }
                            ?? events.calendar(withIdentifier: s.calId) ?? events.defaultCalendarForNewEvents
                    }
                    if let t = o["title"] as? String { ev.title = t }
                    if let l = o["location"] as? String { ev.location = l }
                    if let nt = o["notes"] as? String { ev.notes = nt }
                    if let a = o["allDay"] as? Bool { ev.isAllDay = a }
                    if let st = date(o["start"]) { ev.startDate = st }
                    if let en = date(o["end"]) { ev.endDate = en } else if ev.endDate == nil || ev.endDate < ev.startDate { ev.endDate = ev.startDate.addingTimeInterval(3600) }
                    try events.save(ev, span: .thisEvent, commit: false); n += 1
                }
            } catch { NSLog("Rappo 일정 편집 실패: \(error)") }
        }
        if n > 0 { try? events.commit() }
        try? FileManager.default.removeItem(atPath: p)
        exportEvents()
    }

    // 로컬 모델(Ollama) 상태
    func ollamaState(_ done: @escaping (Bool, [String]) -> Void) {
        guard let u = URL(string: "http://127.0.0.1:11434/api/tags") else { return done(false, []) }
        var req = URLRequest(url: u); req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var names: [String] = []
            if let data = data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ms = o["models"] as? [[String: Any]] { names = ms.compactMap { $0["name"] as? String } }
            DispatchQueue.main.async { done(data != nil, names) }
        }.resume()
    }

    func notify(_ title: String, _ body: String, header: String = "Rappo · 챙길 날") {
        func esc(_ x: String) -> String { x.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(header))\" subtitle \"\(esc(title))\" sound name \"Glass\""]
        try? p.run()
    }

    @objc func openDashboard() {
        if isClient {                                // 접속 맥: 메인 맥의 라포 웹
            openClientHome()            // 메인 맥이 꺼져 있으면 (켜 두었을 때) 이 맥의 동기화 폴더로
            return
        }
        guard FileManager.default.fileExists(atPath: dashboardPath) else {
            alert("대시보드가 아직 없어요", "설정… → 일반 → '옵시디언에 설치'를 눌러 주세요.")
            return
        }
        var c = URLComponents(string: "obsidian://open")!
        c.queryItems = [URLQueryItem(name: "path", value: obsidianPath(dashboardPath))]
        if let u = c.url { NSWorkspace.shared.open(u) }
    }
    // 라포가 쓰는 볼트(예: NAS 경로)가 옵시디언에 등록된 볼트(예: 동기화 복사본)와 다를 때:
    // 폴더 이름이 같은 등록 볼트에 같은 파일이 있으면 그 경로로 연다 (없으면 그대로)
    func obsidianPath(_ p: String) -> String {
        let nfc = { (x: String) in x.precomposedStringWithCanonicalMapping }
        let vaults = SetupWindow.obsidianVaults()
        let file = nfc(p)
        if vaults.contains(where: { file.hasPrefix(nfc($0) + "/") }) { return p }
        let mine = nfc((s.vaultDir as NSString).standardizingPath)
        guard file.hasPrefix(mine + "/") else { return p }
        let rel = String(file.dropFirst(mine.count + 1))
        let name = (mine as NSString).lastPathComponent
        for v in vaults where nfc((v as NSString).lastPathComponent) == name {
            let q = v + "/" + rel
            if FileManager.default.fileExists(atPath: q) { return q }
        }
        return p
    }
    // 설정 화면 '읽는 곳' — 맥 카톡 앱 대화를 자동으로 읽고 있는지
    func kakaoReadState() -> (text: String, tip: String?) {
        if !s.kakaoOn { return ("꺼짐", nil) }
        if isClient { return ("메인 맥이 읽어요", "카톡은 메인 맥의 카톡 앱에서 읽어 볼트에 정리해요") }
        let container = NSHomeDirectory() + "/Library/Containers/com.kakao.KakaoTalkMac"
        if !FileManager.default.fileExists(atPath: container) {
            return ("⚠️ 이 맥에 카톡 앱이 없어요", "맥용 카카오톡을 설치하고 로그인하면 자동으로 읽어요")
        }
        if !hasFullDiskAccess { return ("⚠️ 전체 디스크 접근 권한이 필요해요", "위 ‘전체 디스크 접근 권한’에서 허용해 주세요") }
        // 마지막 정리 기록에서 읽은 방 수
        var rooms: String?, when: String?, cur: String?
        if let h = FileHandle(forReadingAtPath: s.homeDir + "/logs/rappo.log") {
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
            let t = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
            try? h.close()
            for l in t.split(separator: "\n") {
                if l.hasPrefix("────────") { cur = String(l.dropFirst(9).prefix(16)) }
                if let r = l.range(of: #"카카오톡 DB: 사람·단체방 (\d+)개"#, options: .regularExpression) {
                    rooms = l[r].components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }.first
                    when = cur
                }
            }
        }
        let tip = "카톡 앱 대화 저장 위치: " + container + "/Data/Library/Application Support/com.kakao.KakaoTalkMac"
        if let n = rooms, n != "0" {
            return ("✓ 자동으로 읽는 중 · 대화방 \(n)개" + (when.map { " (\($0.suffix(11)))" } ?? ""), tip)
        }
        return ("✓ 자동으로 읽는 중 (다음 정리 때 읽어요)", tip)
    }
    // 카카오톡 데이터 폴더를 읽을 수 있으면 전체 디스크 접근 권한이 있는 것
    var hasFullDiskAccess: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/Library/Containers/com.kakao.KakaoTalkMac/Data/Library")) != nil
            || (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/Library/Safari")) != nil
    }
    var loginEnabled: Bool { SMAppService.mainApp.status == .enabled }

    @objc func setupObsidian() {
        guard !s.vaultDir.isEmpty, FileManager.default.fileExists(atPath: s.vaultDir + "/.obsidian") else {
            alert("옵시디언 볼트를 찾을 수 없습니다", "설정… 에서 옵시디언 볼트 폴더를 먼저 지정해 주세요.\n지금 값: \(s.vaultDir)")
            return
        }
        request(["--setup-obsidian"])
    }

    @objc func enrollVoice() {
        let p = NSOpenPanel()
        p.message = "내 목소리만 들어 있는 녹음 파일(10초 이상)을 고르세요. 통화 전사문에서 '나'를 구분하는 데 씁니다."
        p.allowedContentTypes = [.audio]
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let url = p.url { request(["--enroll", url.path]) }
    }
    func openDir(_ path: String) {
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } else {
            alert("폴더를 찾을 수 없습니다.", path)
        }
    }
    @objc func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    @objc func toggleLogin() {
        let sv = SMAppService.mainApp
        do {
            if sv.status == .enabled { try sv.unregister() } else { try sv.register() }
        } catch {
            alert("로그인 항목 설정 실패", error.localizedDescription)
        }
    }

    @objc func quit() {
        running?.terminate()
        stopServer()
        NSApp.terminate(nil)
    }


    // MARK: - 서버 모드

    func refreshServerMenu() {
        let on = server?.isRunning == true
        serverItem.state = on ? .on : .off
        serverMenuItem.state = on ? .on : .off
        serverAddrItem.isHidden = !on
        serverOpenItem.isHidden = !on
        serverRemoteItem.isHidden = !on
        if on {
            // 밖에서(와이파이 밖, LTE·5G·다른 곳 와이파이): Tailscale 주소. 없으면 설정 안내
            if let ts = AppDelegate.tailscaleAddress() {
                serverRemoteItem.title = "밖   \(ts):\(serverPort)"
                serverRemoteItem.toolTip = "눌러서 복사 · Tailscale 로 와이파이 밖에서도 접속"
                serverRemoteItem.representedObject = "http://\(ts):\(serverPort)"
            } else {
                serverRemoteItem.title = "밖에서도 쓰기…"
                serverRemoteItem.toolTip = "Tailscale 설정 안내"
                serverRemoteItem.representedObject = nil
            }
            let ip = AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }) ?? "127.0.0.1"
            serverAddrItem.title = "집   \(ip):\(serverPort)"
            serverAddrItem.toolTip = "눌러서 복사 · 같은 와이파이에서 접속"
            serverAddrItem.representedObject = "http://\(ip):\(serverPort)"
        }
    }

    @objc func toggleServer() {
        if server?.isRunning == true {
            UserDefaults.standard.set(false, forKey: "serverOn")
            stopServer()
        } else {
            UserDefaults.standard.set(true, forKey: "serverOn")
            startServer()
            // 처음이면(계정 없음) 계정 관리 창을 열어 첫 계정부터 만들게
            let users = stateDir + "/server-users.json"
            if !FileManager.default.fileExists(atPath: users) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.openAccounts()
                    self?.accountsWC?.addUser()
                }
            }
        }
        refreshServerMenu()
    }

    // macOS 15 부터 '로컬 네트워크' 권한이 없으면 같은 와이파이의 폰에 답을 못 보낸다
    // (서버는 Rappo 가 띄우므로 Rappo 의 권한을 따름. WireGuard·Tailscale 같은 터널로 오는 요청은 상관없음).
    // 이 맥의 Bonjour 를 잠깐 둘러보면 macOS 가 허용 창을 띄운다. 이미 정했으면 아무것도 안 뜬다.
    var lanBrowser: NWBrowser?
    func askLocalNetwork() {
        guard lanBrowser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_rappo._tcp", domain: nil), using: .tcp)
        b.stateUpdateHandler = { _ in }
        b.start(queue: .main)
        lanBrowser = b
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.lanBrowser?.cancel()
            self?.lanBrowser = nil
        }
    }

    func startServer() {
        if server?.isRunning == true { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [serverDir + "/server.sh"]
        p.currentDirectoryURL = URL(fileURLWithPath: serverDir)
        p.environment = ProcessInfo.processInfo.environment.merging(serverEnv) { $1 }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        serverTail = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let t = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.serverTail = String((self.serverTail + t).suffix(1500))
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self = self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                self.server = nil
                self.refreshServerMenu()
                if !self.serverStopping {
                    UserDefaults.standard.set(false, forKey: "serverOn")
                    let why = self.serverTail.contains("Address already in use") ? "포트 \(self.serverPort) 을 다른 프로그램이 쓰고 있어요." : String(self.serverTail.suffix(400))
                    self.alert("Rappo 서버가 멈췄어요", why.isEmpty ? "로그가 없어요 (종료 코드 \(proc.terminationStatus))" : why)
                }
                self.serverStopping = false
            }
        }
        do {
            serverStopping = false
            try p.run()
            server = p
            askLocalNetwork()
        } catch {
            alert("Rappo 서버를 켜지 못했어요", error.localizedDescription)
        }
        refreshServerMenu()
    }

    func stopServer() {
        guard let p = server, p.isRunning else { server = nil; return }
        serverStopping = true
        p.terminate()          // server.py 가 SIGTERM 을 받으면 띄워 둔 로컬 모델도 함께 내린다
        server = nil
    }

    @objc func copyServerAddress() {
        guard let a = serverAddrItem.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(a, forType: .string)
        notify("주소를 복사했어요", "\(a) — 다른 기기 브라우저에 붙여 넣으세요", header: "Rappo 서버")
    }

    // 설정 창·계정 창에 보여 줄 접속 주소 (꺼져 있으면 nil)
    func serverAddressLine() -> String? {
        guard server?.isRunning == true else { return nil }
        let lan = AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }).map { "http://\($0):\(serverPort)" } ?? "http://127.0.0.1:\(serverPort)"
        return "와이파이·WireGuard  \(lan)" + (AppDelegate.tailscaleAddress().map { "\nTailscale  http://\($0):\(serverPort)" } ?? "")
    }

    // Tailscale(100.64.0.0/10) 주소 — 있으면 Tailscale 이 켜져 있는 것
    static func tailscaleAddress() -> String? {
        lanAddresses().first { a in
            let o = a.split(separator: ".").compactMap { Int($0) }
            return o.count == 4 && o[0] == 100 && (64...127).contains(o[1])
        }
    }

    @objc func remoteAccess() {
        if let a = serverRemoteItem.representedObject as? String {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(a, forType: .string)
            notify("밖에서 쓸 주소를 복사했어요", "\(a) — 폰·다른 PC 에도 Tailscale 을 켜고 이 주소로 여세요", header: "Rappo 서버")
            return
        }
        let a = NSAlert()
        a.messageText = "와이파이 밖에서도 라포 쓰기"
        a.informativeText = """
        Tailscale 로 메인 맥과 폰·다른 PC 를 내 기기끼리만 잇는 사설망으로 묶어요. 공유기 포트를 열지 않아서 인터넷의 다른 사람은 라포 서버를 볼 수 없어요.

        1. 이 맥에 Tailscale 을 설치하고 로그인 (구글·애플·마이크로소프트 계정)
        2. 폰(구글 플레이·앱스토어)과 다른 PC 에도 Tailscale 을 설치하고 같은 계정으로 로그인
        3. 이 메뉴에 나오는 '밖에서 http://100.x.x.x:8790' 주소를 폰의 라포 앱이나 브라우저에 넣기

        Tailscale 주소는 집 와이파이에서도 그대로 되니, 폰에는 이 주소 하나만 넣어 두면 돼요.
        """
        a.addButton(withTitle: "Tailscale 받으러 가기")
        a.addButton(withTitle: "닫기")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!)
        }
    }

    @objc func openAccounts() {
        if accountsWC == nil {
            accountsWC = AccountsWindow(codeDir: serverDir, env: serverEnv) { [weak self] in
                guard let self = self, self.server?.isRunning == true else { return nil }
                let lan = AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }).map { "http://\($0):\(self.serverPort)" } ?? "http://127.0.0.1:\(self.serverPort)"
                return AppDelegate.tailscaleAddress().map { "\(lan)   ·   밖에서 http://\($0):\(self.serverPort)" } ?? lan
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        accountsWC?.reload()
        accountsWC?.showWindow(nil)
        accountsWC?.window?.center()
    }

    @objc func openServerPage() {
        NSWorkspace.shared.open(URL(string: "http://127.0.0.1:\(serverPort)/")!)
    }

    // 이 맥의 사설망 주소 (같은 Wi-Fi 192.168.x · 10.x · 172.16-31.x, Tailscale 100.64-127.x)
    static func lanAddresses() -> [String] {
        var out: [String] = []
        var ifa: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifa) == 0, let first = ifa else { return out }
        defer { freeifaddrs(ifa) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = ptr.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (Int32(i.ifa_flags) & IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let a = String(cString: host)
                let o = a.split(separator: ".").compactMap { Int($0) }
                guard o.count == 4 else { continue }
                let priv = o[0] == 10 || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 100 && (64...127).contains(o[1]))
                if priv && !out.contains(a) { out.append(a) }
            }
        }
        // 집·사무실 네트워크(192.168 · 10 · 172) 먼저, Tailscale(100.x) 은 뒤에
        return out.sorted { ($0.hasPrefix("100.") ? 1 : 0) < ($1.hasPrefix("100.") ? 1 : 0) }
    }

    func applicationWillTerminate(_ n: Notification) {
        stopServer()
        stopOfflineServer()
        setAwake(false, save: false)
    }

    // MARK: - 잠자기 막기 · 화면 끄기
    // 컴퓨터는 자지 않게(정리·서버가 계속), 화면은 꺼질 수 있게: PreventUserIdleSystemSleep (디스플레이 절전은 그대로)
    func setAwake(_ on: Bool, save: Bool = true) {
        if save { UserDefaults.standard.set(on, forKey: "keepAwake") }
        if on && awakeID == 0 {
            var id: IOPMAssertionID = 0
            let r = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Rappo: keep awake (display may sleep)" as CFString, &id)
            if r == kIOReturnSuccess { awakeID = id }
        } else if !on && awakeID != 0 {
            IOPMAssertionRelease(awakeID)
            awakeID = 0
        }
        awakeItem.state = awakeID != 0 ? .on : .off
    }
    @objc func toggleAwake() { setAwake(awakeID == 0); writeStatus() }
    @objc func displayOff() { _ = displaySleep() }

    // MARK: - 화면 끄기 단축키 (어디서든, 기본 ⌥L)
    // Carbon RegisterEventHotKey — 손쉬운 사용 권한이 필요 없다. 설정은 UserDefaults: hotkeyOn · hotkeyCode · hotkeyMods · hotkeyName
    static let defaultHotkey = (code: kVK_ANSI_L, mods: optionKey, name: "L")
    var hotKeyRef: EventHotKeyRef?
    var hotKeyHandler: EventHandlerRef?
    var hotkeyError: String?
    var hotkeyOn: Bool { UserDefaults.standard.object(forKey: "hotkeyOn") as? Bool ?? true }
    var hotkey: (code: Int, mods: Int, name: String) {
        let ud = UserDefaults.standard
        guard ud.object(forKey: "hotkeyCode") != nil, let name = ud.string(forKey: "hotkeyName") else { return AppDelegate.defaultHotkey }
        return (ud.integer(forKey: "hotkeyCode"), ud.integer(forKey: "hotkeyMods"), name)
    }
    static func modSymbols(_ mods: Int) -> String {
        (mods & controlKey != 0 ? "⌃" : "") + (mods & optionKey != 0 ? "⌥" : "") + (mods & shiftKey != 0 ? "⇧" : "") + (mods & cmdKey != 0 ? "⌘" : "")
    }
    var hotkeyText: String { let k = hotkey; return AppDelegate.modSymbols(k.mods) + k.name }
    // 잠자기 단축키 (기본 ⌃⌥S): sleepKeyOn · sleepKeyCode · sleepKeyMods · sleepKeyName. 누르면 3초 안내 뒤 잠든다.
    static let defaultSleepKey = (code: kVK_ANSI_S, mods: controlKey | optionKey, name: "S")
    var sleepKeyRef: EventHotKeyRef?
    var sleepKeyError: String?
    let sleepNotice = SleepNotice()
    var sleepKeyOn: Bool { UserDefaults.standard.object(forKey: "sleepKeyOn") as? Bool ?? true }
    var sleepKey: (code: Int, mods: Int, name: String) {
        let ud = UserDefaults.standard
        guard ud.object(forKey: "sleepKeyCode") != nil, let name = ud.string(forKey: "sleepKeyName") else { return AppDelegate.defaultSleepKey }
        return (ud.integer(forKey: "sleepKeyCode"), ud.integer(forKey: "sleepKeyMods"), name)
    }
    var sleepKeyText: String { let k = sleepKey; return AppDelegate.modSymbols(k.mods) + k.name }
    func unregisterHotkey() {
        if let r = hotKeyRef { UnregisterEventHotKey(r); hotKeyRef = nil }
        if let r = sleepKeyRef { UnregisterEventHotKey(r); sleepKeyRef = nil }
    }
    func registerHotkey() {
        unregisterHotkey()
        defer { updateHotkeyMenu() }
        if hotKeyHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
                guard let user = user else { return noErr }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else { return noErr }
                let me = Unmanaged<AppDelegate>.fromOpaque(user).takeUnretainedValue(), which = id.id
                DispatchQueue.main.async {
                    if which == 1 { me.hotkeyPressed() } else if which == 2 { me.sleepKeyPressed() }
                }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        }
        (hotKeyRef, hotkeyError) = registerKey(1, "화면 끄기", hotkeyOn, hotkey, hotkeyText)
        (sleepKeyRef, sleepKeyError) = registerKey(2, "잠자기", sleepKeyOn, sleepKey, sleepKeyText)
    }
    private func registerKey(_ n: UInt32, _ what: String, _ on: Bool, _ k: (code: Int, mods: Int, name: String), _ text: String) -> (EventHotKeyRef?, String?) {
        guard on else { NSLog("Rappo 단축키: \(what) 꺼짐"); return (nil, nil) }
        let id = EventHotKeyID(signature: OSType(0x5241_5050), id: n)   // 'RAPP'
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(k.code), UInt32(k.mods), id, GetApplicationEventTarget(), 0, &ref)
        if st == noErr, ref != nil { NSLog("Rappo 단축키: \(what) \(text) 등록됨"); return (ref, nil) }
        NSLog("Rappo 단축키: \(what) 등록 실패 \(text) (\(st))")
        return (nil, st == eventHotKeyExistsErr
            ? "\(what) \(text): 이미 쓰고 있는 키예요. 다른 단축키로 바꿔 주세요."
            : "\(what) \(text): 단축키를 등록하지 못했어요 (오류 \(st)). 다른 단축키로 바꿔 주세요.")
    }
    func updateHotkeyMenu() {
        showKey(displayOffItem, "화면 끄기", hotKeyRef != nil, hotkey, hotkeyText)
        showKey(sleepItem, "잠자기…", sleepKeyRef != nil, sleepKey, sleepKeyText)
    }
    private func showKey(_ item: NSMenuItem, _ title: String, _ on: Bool, _ k: (code: Int, mods: Int, name: String), _ text: String) {
        let letter = k.name.count == 1 ? k.name.lowercased() : ""
        if on && !letter.isEmpty {
            item.keyEquivalent = letter
            var m: NSEvent.ModifierFlags = []
            if k.mods & controlKey != 0 { m.insert(.control) }
            if k.mods & optionKey != 0 { m.insert(.option) }
            if k.mods & shiftKey != 0 { m.insert(.shift) }
            if k.mods & cmdKey != 0 { m.insert(.command) }
            item.keyEquivalentModifierMask = m
            item.title = title
        } else {
            item.keyEquivalent = ""
            item.title = on ? "\(title) (\(text))" : title
        }
    }
    func hotkeyPressed() {
        NSLog("Rappo 단축키: \(hotkeyText) → 화면 끄기")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 키에서 손을 뗄 틈을 조금 준다 (누르고 있는 동안 꺼지면 바로 다시 켜질 수 있음)
            Thread.sleep(forTimeInterval: 0.4)
            _ = self?.displaySleep()
        }
    }
    func sleepKeyPressed() {
        if sleepNotice.counting { NSLog("Rappo 단축키: 잠자기 취소"); sleepNotice.cancel(); return }
        NSLog("Rappo 단축키: \(sleepKeyText) → 3초 뒤 잠자기")
        sleepNotice.start(keyText: sleepKeyText) { [weak self] in self?.systemSleep() }
    }
    // 폰에서 깨울 NAS 주소 (state/wake.json — 서버의 wake_list 와 같은 파일)
    func wakeNAS() -> [String] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: stateDir + "/wake.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let l = j["nas"] as? [String] else { return [] }
        return l.filter { $0.range(of: "^http://[0-9.]{7,15}:[0-9]{2,5}$", options: .regularExpression) != nil }.prefix(4).map { $0 }
    }
    /// NAS 깨우기 서비스(/ping)에 닿는 곳 수 → (닿음, 전체)
    func checkWake(_ done: @escaping (Int, Int) -> Void) {
        let list = wakeNAS()
        if list.isEmpty { done(0, 0); return }
        let g = DispatchGroup(); var ok = 0; let lock = NSLock()
        for u in list {
            guard let url = URL(string: u + "/ping") else { continue }
            var r = URLRequest(url: url); r.timeoutInterval = 3
            g.enter()
            URLSession.shared.dataTask(with: r) { data, resp, _ in
                if (resp as? HTTPURLResponse)?.statusCode == 200, let d = data, String(decoding: d, as: UTF8.self).contains("rappo-wake") {
                    lock.lock(); ok += 1; lock.unlock()
                }
                g.leave()
            }.resume()
        }
        g.notify(queue: .main) { done(ok, list.count) }
    }
    @objc func confirmSleep() {
        let a = NSAlert()
        a.messageText = "맥을 잠재울까요?"
        a.informativeText = "3초 뒤 잠들어요. 자는 동안 정리·접속 서버가 멈춰요.\n" +
            (wakeNAS().isEmpty ? "폰에서 깨울 NAS 가 준비되지 않았어요 — 키보드나 마우스로 깨워야 해요."
                               : "폰 라포 앱·위젯의 '맥 깨우기'로 다시 깨울 수 있어요.")
        a.addButton(withTitle: "잠자기"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.systemSleep() }
    }
    @objc func confirmShutdown() {
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "맥을 완전히 끌까요?"
        a.informativeText = "끈 맥은 폰·NAS 로 다시 켤 수 없어요. 맥의 전원 단추로 켜야 해요.\n밖에서 다시 쓰려면 '잠자기'를 쓰세요. 저장하지 않은 작업이 있는 앱은 저장할지 물어봐요."
        a.addButton(withTitle: "맥 끄기"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        systemShutdown()
    }
    // 일반 '시스템 종료'와 같이 앱들에 끝내라고 알린 뒤 꺼요 (관리자 암호 없이)
    func systemShutdown() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"loginwindow\" to «event aevtrsdn»"]
        try? p.run()
    }
    func systemSleep() {
        releaseScreen()
        sleepPendingAt = nil
        sleptOnPurposeAt = Date()
        if !isClient { publishMac() }          // 다른 맥이 '꺼졌다'고 대신 맡지 않게 — 일부러 재웠다고 적어 둔다
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["sleepnow"]
        try? p.run()
    }
    // MARK: - 깨우기 신호(매직 패킷)로 깼을 때 완전히 깨우기
    // macOS 는 매직 패킷에는 화면을 끈 채 45초만 깨었다가 다시 잔다(DarkWake).
    // ① 깬 까닭(kern.wakereason)이 매직 패킷이거나 ② 이미 살짝 깨어 있을 때 신호(UDP 9)가 오면, 사용자가 온 것으로 알려 완전히 깨운다.
    static func sysctlText(_ name: String) -> String {
        var n = 0
        guard sysctlbyname(name, nil, &n, nil, 0) == 0, n > 0 else { return "" }
        var b = [CChar](repeating: 0, count: n + 1)
        guard sysctlbyname(name, &b, &n, nil, 0) == 0 else { return "" }
        return String(cString: b)
    }
    static func wakeTime() -> Int {
        var t = timeval(); var n = MemoryLayout<timeval>.size
        return sysctlbyname("kern.waketime", &t, &n, nil, 0) == 0 ? Int(t.tv_sec) : 0
    }
    func startWakeWatch() {
        guard wakeTimer == nil else { return }
        lastWakeTime = AppDelegate.wakeTime()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)      // 앱이 뒤에 있어도 늦춰지지 않게
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let w = AppDelegate.wakeTime()
            guard w != self.lastWakeTime else { return }
            self.lastWakeTime = w
            if AppDelegate.sysctlText("kern.wakereason").contains("MagicPacket") { self.fullWake("신호로 깸") }
        }
        t.resume(); wakeTimer = t
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(9).bigEndian
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { close(fd); return }                  // 다른 앱이 쓰는 중이면 ① 만으로
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let macs = AppDelegate.hardwareAddresses()
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        r.setEventHandler { [weak self] in
            var b = [UInt8](repeating: 0, count: 256)
            while true {
                let n = recv(fd, &b, b.count, 0)
                if n <= 0 { break }
                guard n >= 102, b[0..<6].allSatisfy({ $0 == 0xff }) else { continue }
                let m = Array(b[6..<12])
                if macs.contains(m), (0..<16).allSatisfy({ Array(b[(6 + $0 * 6)..<(12 + $0 * 6)]) == m }) { self?.fullWake("깨어 있을 때 신호") }
            }
        }
        r.resume(); wakeSocket = r
    }
    static func hardwareAddresses() -> [[UInt8]] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [[UInt8]] = []
        var p = head
        while let i = p {
            if let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK) {
                let raw = UnsafeRawPointer(sa)
                let nlen = Int(raw.load(fromByteOffset: 5, as: UInt8.self)), alen = Int(raw.load(fromByteOffset: 6, as: UInt8.self))
                if alen == 6 { out.append((0..<6).map { raw.load(fromByteOffset: 8 + nlen + $0, as: UInt8.self) }) }
            }
            p = i.pointee.ifa_next
        }
        return out
    }
    func fullWake(_ why: String) {
        // 깨우는 중에는 기다리던 잠자기를 취소한다 (단축키 안내 창 포함)
        sleepPendingAt = nil
        if sleepNotice.counting { sleepNotice.cancel() }
        guard Date().timeIntervalSince(lastFullWake) > 5 else { return }
        lastFullWake = Date()
        let r = IOPMAssertionDeclareUserActivity("Rappo: wake from phone" as CFString, kIOPMUserActiveLocal, &wakeActivity)
        NSLog("Rappo 깨우기: %@ (%d)", why, r)
        holdScreen()
    }
    /// 폰이 깨운 맥이 잠금 화면에서 30초 만에 화면을 끄고 다시 잠들지 않게 — 풀릴 때까지, 최대 3분.
    func holdScreen() {
        releaseScreen()
        let until = Date().addingTimeInterval(180), from = Date()
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Rappo: waiting for unlock" as CFString, &holdActivity)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + 10, repeating: 10, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            if Date() > until || (!Unlock.locked() && Date().timeIntervalSince(from) > 9) { self.releaseScreen(); return }
            IOPMAssertionDeclareUserActivity("Rappo: wake from phone" as CFString, kIOPMUserActiveLocal, &self.wakeActivity)
        }
        t.resume(); holdTimer = t
    }
    func releaseScreen() {
        holdTimer?.cancel(); holdTimer = nil
        if holdActivity != 0 { IOPMAssertionRelease(holdActivity); holdActivity = 0 }
    }
    /// 이 맥의 사설망 IPv4 주소들 (유선 · Wi-Fi · Tailscale). 폰이 한 길이 막혀도 다른 길로 찾게 알려 준다.
    static func privateAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [String] = []
        var p = head
        while let i = p {
            p = i.pointee.ifa_next
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), i.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let v = UInt32(bigEndian: UnsafeRawPointer(sa).loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr)
            let b = [v >> 24, v >> 16 & 255, v >> 8 & 255, v & 255]
            let tail = b[0] == 100 && (64...127).contains(b[1])                                   // Tailscale
            let home = b[0] == 10 || (b[0] == 192 && b[1] == 168) || (b[0] == 172 && (16...31).contains(b[1]))
            let tunnel = i.pointee.ifa_flags & UInt32(IFF_POINTOPOINT) != 0                        // 다른 VPN 의 주소는 빼고
            let a = b.map(String.init).joined(separator: ".")
            if tail || (home && !tunnel), !out.contains(a) { out.append(a) }
        }
        return out
    }
    func displaySleep() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    // MARK: - 폰의 '맥 관리' ↔ 앱 (server.py 와 파일로만 주고받음)
    // server.py(관리자 로그인 확인 뒤)가 state/app-cmd/*.json 에 명령을 하나씩 두면, 앱이 2초마다 읽어 허용된 것만 하고 지운다.
    // 결과와 지금 상태는 state/app-status.json 에 (10초마다 + 명령 뒤). 설정은 앱이 UserDefaults 에 쓰고 applySettings() 로 다시 적용.
    // 동기화 폴더(시놀로지) 밖 — 10초마다 바뀌는 상태 파일이 나스로 올라가지 않게. 서버에는 RAPPO_BRIDGE 로 알려 줌
    var bridgeDir: String { NSHomeDirectory() + "/Library/Application Support/Rappo/bridge" }
    func startBridge() {
        startWakeWatch()
        if Unlock.shared.app == nil { Unlock.shared.start(self) }
        let cmdDir = bridgeDir + "/app-cmd"
        try? FileManager.default.createDirectory(atPath: cmdDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(bridgeDir, 0o700)
        bridgeTimer?.invalidate(); statusTimer?.invalidate()
        bridgeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.readCommands() }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.writeStatus() }
        writeStatus()
    }
    static let intKeys: [String: ClosedRange<Int>] = ["recordMode": 0...3, "pollMin": 1...120, "intervalMin": 5...1440, "kakaoMode": 0...2,
                                                      "runMode": 0...2, "winStart": 0...23, "winEnd": 0...23, "busyCpu": 10...100, "busyGpu": 10...100]
    static let boolKeys: Set<String> = ["kakaoOn", "summary", "busyCheck", "hotkeyOn"]
    func readCommands() {
        let dir = bridgeDir + "/app-cmd", fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        var did = false, needApply = false
        for n in names.filter({ $0.hasSuffix(".json") && !$0.hasPrefix(".") }).sorted() {
            let path = dir + "/" + n
            let data = fm.contents(atPath: path)
            try? fm.removeItem(atPath: path)
            guard let d = data, d.count < 8192, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let id = j["id"] as? String, id.range(of: "^[a-f0-9]{6,32}$", options: .regularExpression) != nil,
                  let op = j["op"] as? String else { continue }
            var ok = true, msg = ""
            switch op {
            case "run": runNow(); msg = running != nil ? "정리를 시작했어요" : "정리를 예약했어요"
            case "runRecord": request([], manual: true); msg = running != nil ? "녹취 정리를 시작했어요" : "녹취 정리를 예약했어요"
            case "displayOff": releaseScreen(); ok = displaySleep(); msg = ok ? "화면을 껐어요" : "화면을 끄지 못했어요"
            case "sleep":                     // 폰에서 '잠자기' — 결과를 먼저 알린 뒤 3초 뒤에 (NAS 가 매직 패킷으로 다시 깨움)
                // 여러 번 눌러도 한 번만. 이미 잠들었거나 잠드는 중이면 더 받지 않는다 (늦게 읽힌 명령이 깬 맥을 다시 재우지 않게)
                if sleepPendingAt != nil || asleepOnPurpose { msg = "이미 잠자기로 들어가는 중이에요"; break }
                msg = "3초 뒤에 잠자기로 들어가요"
                let at = Date(); sleepPendingAt = at
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self = self, self.sleepPendingAt == at else { return }      // 깨우기·잠금 풀기가 와서 취소됨
                    self.sleepPendingAt = nil
                    guard Date().timeIntervalSince(at) < 10 else { NSLog("Rappo 잠자기: 늦은 명령이라 버림"); return }   // 그 사이 잠들었다 깸
                    self.systemSleep()
                }
            case "unlockEnroll": (ok, msg) = Unlock.shared.enroll(pub: j["pub"] as? String ?? "", name: j["name"] as? String ?? "")
            case "unlockBegin": (ok, msg) = Unlock.shared.begin(key: j["key"] as? String ?? "")
            case "unlock": (ok, msg) = Unlock.shared.finish(key: j["key"] as? String ?? "", sig: j["sig"] as? String ?? "")
            case "snapWidgets": msg = "위젯 \(desk?.snapshot(bridgeDir + "/widgets") ?? 0)개"
            case "editWidgets": desk?.setEditing(j["on"] as? Bool ?? true); msg = "위젯 편집 \(desk?.model.editing == true ? "켬" : "끔")"
            case "yield": msg = handleYield(j["to"] as? [String: Any] ?? [:]); ok = role == .main
            case "release": msg = handleRelease(j["token"] as? String ?? ""); ok = msg == "접속 모드로 바꿔요"
            case "cancelYield": msg = cancelYield("넘겨받으려던 맥이 그만뒀어요"); ok = true
            case "keepAwake":
                if let on = j["on"] as? Bool { setAwake(on); msg = on ? "잠자기 막기를 켰어요" : "잠자기 막기를 껐어요" } else { ok = false; msg = "값이 없어요" }
            case "set":
                guard let key = j["key"] as? String else { ok = false; msg = "설정 이름이 없어요"; break }
                if let r = AppDelegate.intKeys[key], let v = (j["value"] as? NSNumber)?.intValue, r.contains(v) {
                    UserDefaults.standard.set(v, forKey: key)
                } else if AppDelegate.boolKeys.contains(key), let v = j["value"] as? Bool {
                    UserDefaults.standard.set(v, forKey: key)
                } else { ok = false; msg = "바꿀 수 없는 설정이거나 값이 맞지 않아요"; break }
                needApply = true
                msg = "저장했어요"
            default: ok = false; msg = "모르는 명령이에요"
            }
            acks.append(["id": id, "ok": ok, "msg": msg, "at": Date().timeIntervalSince1970])
            if acks.count > 20 { acks.removeFirst(acks.count - 20) }
            did = true
        }
        if did { writeStatus() }
        // 다시 적용은 결과를 먼저 알린 뒤에 (나스의 녹취 폴더를 다시 훑느라 몇 초 걸릴 수 있음)
        if needApply { DispatchQueue.main.async { [weak self] in self?.applySettings(); self?.updateStatus(); self?.settingsWC?.load(); self?.writeStatus() } }
    }
    // 켜진 화면이 모두 잠들었는지 (화면이 하나도 없으면 false)
    func displaysAsleep() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success, n > 0 else { return false }
        return ids.prefix(Int(n)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }
    func writeStatus() {
        guard s != nil else { return }
        let ud = UserDefaults.standard
        var settings: [String: Any] = [:]
        for k in AppDelegate.intKeys.keys { settings[k] = ud.integer(forKey: k) }
        settings["pollMin"] = s.pollMin; settings["intervalMin"] = s.intervalMin; settings["winStart"] = s.winStart; settings["winEnd"] = s.winEnd
        settings["busyCpu"] = Int(LoadMonitor.cpuMax); settings["busyGpu"] = Int(LoadMonitor.gpuMax)
        settings["kakaoOn"] = s.kakaoOn; settings["summary"] = s.summary; settings["busyCheck"] = LoadMonitor.enabled
        settings["hotkeyOn"] = hotkeyOn; settings["hotkeyText"] = hotkeyText; settings["hotkeyError"] = hotkeyError ?? ""
        let busy = running == nil && busyArgs != nil ? busyNow : nil
        var tail: [String] = []
        if let t = logEnd(16_000) {
            tail = Array(t.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).map(String.init))
        }
        let st: [String: Any] = [
            "at": Date().timeIntervalSince1970, "pid": ProcessInfo.processInfo.processIdentifier,
            "state": running != nil ? "running" : (busy != nil ? "busy" : (deferredWork ? "deferred" : "idle")),
            "busyReason": busy ?? "", "statusLine": statusLine.title, "lastRun": lastRun, "lastError": lastError,
            "failCount": failCount, "failSince": failSince, "failReason": failReason, "lastOK": lastOK, "lastRunAt": lastRunAt, "runStartedAt": running != nil ? runStartedAt : 0,
            "nextAt": timer?.isValid == true ? (timer?.fireDate.timeIntervalSince1970 ?? 0) : 0,
            "load": ["cpu": load.cpuAvg as Any, "gpu": load.gpuAvg as Any, "pressure": load.pressure, "cpuMax": LoadMonitor.cpuMax, "gpuMax": LoadMonitor.gpuMax],
            "addrs": AppDelegate.privateAddresses(), "locked": Unlock.locked(), "unlockOn": Unlock.shared.on, "unlockReady": Unlock.shared.ready, "unlockBusy": Unlock.shared.busy, "unlockMsg": Unlock.shared.lastMsg,
            "keepAwake": awakeID != 0, "displayAsleep": displaysAsleep(), "fullDiskAccess": hasFullDiskAccess, "server": server?.isRunning == true,
            "settings": settings, "logTail": tail, "acks": acks,
            "handover": handover ?? [:], "yielding": yieldingTo != nil, "offer": offerTo ?? [:]]
        guard JSONSerialization.isValidJSONObject(st), let data = try? JSONSerialization.data(withJSONObject: st) else { return }
        let path = bridgeDir + "/app-status.json", tmp = path + ".tmp"
        if FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) {
            _ = rename(tmp, path)
        }
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

// MARK: - 설정 창

// MARK: - 계정 관리 창 (라포 웹에 로그인할 아이디 · 비밀번호) — server.sh 의 계정 명령을 부른다
// 비밀번호는 명령줄 인자가 아니라 표준 입력으로만 넘긴다 (ps 로 보이지 않게). 저장은 server.py 가 PBKDF2 해시로만.
final class AccountsWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    struct Row { let id: String; let admin: Bool; let created: String; let sessions: Int }
    let codeDir: String
    let env: [String: String]
    let address: () -> String?
    var rows: [Row] = []
    let table = NSTableView()
    let info = NSTextField(wrappingLabelWithString: "")
    let addr = NSTextField(labelWithString: "")
    var pwBtn = NSButton(), outBtn = NSButton(), delBtn = NSButton()

    init(codeDir: String, env: [String: String], address: @escaping () -> String?) {
        self.codeDir = codeDir
        self.env = env
        self.address = address
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "라포 웹 접속 계정"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func build() {
        guard let v = window?.contentView else { return }
        info.stringValue = "다른 기기에서 로그인할 계정이에요. 첫 계정은 관리자예요."
        info.font = .systemFont(ofSize: 12)
        info.textColor = .secondaryLabelColor
        addr.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        addr.isSelectable = true

        for (id, title, wd) in [("id", "아이디", 170.0), ("role", "권한", 80.0), ("created", "만든 날", 110.0), ("sessions", "로그인한 기기", 120.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = CGFloat(wd)
            table.addTableColumn(c)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.target = self
        table.doubleAction = #selector(changePassword)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let addBtn = NSButton(title: "＋ 계정", target: self, action: #selector(addUser))
        addBtn.bezelColor = .controlAccentColor
        addBtn.keyEquivalent = "\r"
        pwBtn = NSButton(title: "비밀번호", target: self, action: #selector(changePassword))
        outBtn = NSButton(title: "모두 로그아웃", target: self, action: #selector(logoutAll))
        delBtn = NSButton(title: "지우기", target: self, action: #selector(deleteUser))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [addBtn, pwBtn, outBtn, spacer, delBtn])
        bar.spacing = 8

        for x in [info, addr, scroll, bar] as [NSView] {
            x.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(x)
        }
        NSLayoutConstraint.activate([
            info.topAnchor.constraint(equalTo: v.topAnchor, constant: 18),
            info.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            info.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -20),
            addr.topAnchor.constraint(equalTo: info.bottomAnchor, constant: 10),
            addr.leadingAnchor.constraint(equalTo: info.leadingAnchor),
            addr.trailingAnchor.constraint(equalTo: info.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: addr.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: info.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: info.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -14),
            bar.leadingAnchor.constraint(equalTo: info.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: info.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -18),
        ])
    }

    func reload() {
        if let a = address() { addr.stringValue = "접속 주소  \(a)" ; addr.textColor = .labelColor }
        else { addr.stringValue = "서버 꺼짐 — 메뉴 › 다른 기기 접속 › 켜기"; addr.textColor = .systemOrange }
        let (code, out) = run(["users", "--json"])
        rows = []
        if code == 0, let d = out.data(using: .utf8),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let us = j["users"] as? [[String: Any]] {
            rows = us.map { Row(id: $0["id"] as? String ?? "", admin: $0["admin"] as? Bool ?? false,
                                created: $0["created"] as? String ?? "", sessions: $0["sessions"] as? Int ?? 0) }
        }
        table.reloadData()
        selectionChanged()
    }

    // server.sh <명령> … — 비밀번호는 stdin 으로만
    @discardableResult
    func run(_ args: [String], stdin: String? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [codeDir + "/server.sh"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: codeDir)
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = inp
        do { try p.run() } catch { return (1, error.localizedDescription) }
        if let s = stdin { inp.fileHandleForWriting.write((s + "\n").data(using: .utf8)!) }
        try? inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    var selected: Row? { table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow] : nil }
    func selectionChanged() { let on = selected != nil; pwBtn.isEnabled = on; outBtn.isEnabled = on; delBtn.isEnabled = on }
    func tableViewSelectionDidChange(_ n: Notification) { selectionChanged() }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let t: String
        switch col?.identifier.rawValue {
        case "id": t = r.id
        case "role": t = r.admin ? "관리자" : "사용자"
        case "created": t = r.created
        default: t = r.sessions == 0 ? "없음" : "\(r.sessions)곳"
        }
        let f = NSTextField(labelWithString: t)
        if col?.identifier.rawValue == "id" { f.font = .systemFont(ofSize: 13, weight: .medium) }
        if col?.identifier.rawValue != "id" { f.textColor = .secondaryLabelColor }
        return f
    }

    // 아이디(새로 만들 때만) + 비밀번호 두 번
    func askPassword(title: String, text: String, newId: Bool) -> (String, String)? {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "저장")
        a.addButton(withTitle: "취소")
        let idF = NSTextField(frame: NSRect(x: 0, y: 64, width: 280, height: 24))
        idF.placeholderString = "아이디 (영문·숫자·._- 2~32자)"
        let p1 = NSSecureTextField(frame: NSRect(x: 0, y: newId ? 32 : 32, width: 280, height: 24))
        p1.placeholderString = "비밀번호 (8자 이상)"
        let p2 = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        p2.placeholderString = "비밀번호 한 번 더"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: newId ? 88 : 56))
        if newId { box.addSubview(idF) }
        box.addSubview(p1)
        box.addSubview(p2)
        a.accessoryView = box
        a.window.initialFirstResponder = newId ? idF : p1
        while true {
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let id = idF.stringValue.trimmingCharacters(in: .whitespaces)
            if newId && id.range(of: "^[A-Za-z0-9._-]{2,32}$", options: .regularExpression) == nil { a.informativeText = "아이디는 영문·숫자·._- 로 2~32자예요."; continue }
            if p1.stringValue.count < 8 { a.informativeText = "비밀번호는 8자 이상으로 해 주세요."; continue }
            if p1.stringValue != p2.stringValue { a.informativeText = "두 비밀번호가 달라요."; p2.stringValue = ""; continue }
            if p1.stringValue.contains("\n") { a.informativeText = "비밀번호에 줄바꿈은 넣을 수 없어요."; continue }
            return (id, p1.stringValue)
        }
    }

    func report(_ r: (Int32, String), ok: String) {
        if r.0 != 0 { tell("저장하지 못했어요", r.1.isEmpty ? "알 수 없는 오류 (\(r.0))" : r.1) }
        else { tell(ok, "") }
        reload()
    }
    func tell(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        if let w = table.window ?? window { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    @objc func addUser() {
        guard let (id, pw) = askPassword(title: "계정 추가", text: "다른 PC·폰에서 이 아이디와 비밀번호로 로그인해요." + (rows.isEmpty ? " 첫 계정은 관리자가 돼요." : ""), newId: true) else { return }
        report(run(["adduser", id, "--stdin"], stdin: pw), ok: "\(id) 계정을 만들었어요")
    }

    @objc func changePassword() {
        guard let r = selected, let (_, pw) = askPassword(title: "\(r.id) 비밀번호 바꾸기", text: "바꾸면 이 계정으로 로그인한 다른 기기는 모두 로그아웃돼요.", newId: false) else { return }
        report(run(["passwd", r.id, "--stdin"], stdin: pw), ok: "\(r.id) 비밀번호를 바꿨어요")
    }

    @objc func logoutAll() {
        guard let r = selected else { return }
        report(run(["logout", r.id]), ok: "\(r.id) — 모든 기기에서 로그아웃했어요")
    }

    @objc func deleteUser() {
        guard let r = selected else { return }
        let a = NSAlert()
        a.messageText = "\(r.id) 계정을 지울까요?"
        a.informativeText = rows.count == 1 ? "마지막 계정이에요. 지우면 아무도 로그인할 수 없고, 이 맥 브라우저에서 첫 계정을 다시 만들어야 해요." : "이 계정으로 로그인한 기기는 모두 바로 끊겨요. 되돌릴 수 없어요."
        a.alertStyle = .warning
        a.addButton(withTitle: "지우기").hasDestructiveAction = true
        a.addButton(withTitle: "취소")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        report(run(["deluser", r.id]), ok: "\(r.id) 계정을 지웠어요")
    }
}
// END 계정 관리 창

// 이 맥에 받아 둔 로컬 AI 모델 — MLX 는 허깅페이스 캐시(~/.cache/huggingface/hub), Ollama 는 서버 목록
enum LocalModels {
    struct Item { let id: String; let bytes: Int64; let complete: Bool }
    static var hubDir: String {
        let env = ProcessInfo.processInfo.environment["HF_HOME"] ?? ""
        return (env.isEmpty ? NSHomeDirectory() + "/.cache/huggingface" : env) + "/hub"
    }
    static var mlxReady: Bool { FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.venvs/mlx-llm/bin/python") }
    static let defaultMLX = "mlx-community/Qwen3.5-4B-MLX-4bit"
    static let defaultOllama = "qwen3.5:4b"

    // 받아 둔 MLX 글 모델 (음성 인식 whisper 는 뺌). 받다 만 것은 complete=false
    static func mlx() -> [Item] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: hubDir) else { return [] }
        var out: [Item] = []
        for d in dirs where d.hasPrefix("models--") {
            let rest = String(d.dropFirst("models--".count))
            guard let r = rest.range(of: "--") else { continue }
            let id = rest.replacingCharacters(in: r, with: "/")
            if id.lowercased().contains("whisper") { continue }
            let snaps = hubDir + "/" + d + "/snapshots"
            guard let names = try? fm.contentsOfDirectory(atPath: snaps), !names.isEmpty else { continue }
            // 가장 최근 스냅샷
            let snap = names.map { snaps + "/" + $0 }.max {
                ((try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? .distantPast)
                    < ((try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? .distantPast)
            }!
            guard let files = try? fm.contentsOfDirectory(atPath: snap) else { continue }
            let weights = files.filter { $0.hasSuffix(".safetensors") }
            if weights.isEmpty && !files.contains("model.safetensors.index.json") { continue }
            // 글을 만드는 모델만 (BERT 같은 분류·임베딩 모델은 뺌). config.json 이 아직 없으면 mlx 저장소만 받는 중으로 봄
            if let data = fm.contents(atPath: snap + "/config.json"),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let arch = o["architectures"] as? [String] ?? []
                if !arch.contains(where: { $0.hasSuffix("ForCausalLM") || $0.hasSuffix("ForConditionalGeneration") }) { continue }
            } else if !id.lowercased().contains("mlx") { continue }
            var complete = !weights.isEmpty && files.contains("config.json")
            // 여러 조각이면 색인에 적힌 조각이 다 있어야 함 (fileExists 는 링크를 따라가서 실제 파일을 봄)
            if let data = fm.contents(atPath: snap + "/model.safetensors.index.json"),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let map = o["weight_map"] as? [String: String] {
                for f in Set(map.values) where !fm.fileExists(atPath: snap + "/" + f) { complete = false }
            }
            var bytes: Int64 = 0
            for f in files {
                let p = URL(fileURLWithPath: snap + "/" + f).resolvingSymlinksInPath().path
                bytes += (try? fm.attributesOfItem(atPath: p)[.size] as? Int64) ?? 0
            }
            out.append(Item(id: id, bytes: bytes, complete: complete))
        }
        return out.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    // 모델 칸이 비었을 때 실제로 쓰는 모델: config.sh 의 RAPPO_AI_MODEL > 기본
    static func automatic(codeDir: String) -> String {
        if let t = try? String(contentsOfFile: codeDir + "/config.sh", encoding: .utf8) {
            for l in t.split(separator: "\n") where l.hasPrefix("export RAPPO_AI_MODEL=") {
                let v = l.dropFirst("export RAPPO_AI_MODEL=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\" '"))
                if mlxReady ? v.contains("/") : !v.isEmpty && !v.contains("/") { return v }
            }
        }
        return mlxReady ? defaultMLX : defaultOllama
    }

    static func size(_ b: Int64) -> String {
        b >= 1_000_000_000 ? String(format: "%.1fGB", Double(b) / 1e9) : String(format: "%.0fMB", Double(b) / 1e6)
    }
    static func short(_ id: String) -> String { id.components(separatedBy: "/").last ?? id }
}

final class SettingsWindow: NSWindowController {
    let s: Settings
    weak var app: AppDelegate?

    // 일반
    let recordField = SettingsWindow.pathLabel()
    let skipOldCheck = NSSwitch()
    let sincePicker = NSDatePicker()
    let summaryCheck = NSSwitch()
    // AI·캘린더
    let aiPopup = NSPopUpButton()
    let modelPopup = NSPopUpButton()
    var ollamaNames: [String]? = nil          // Ollama 서버에 있는 모델 (MLX 가 없는 맥에서만)
    let aiState = SettingsWindow.state()
    let calCheck = NSSwitch()
    let calPopup = NSPopUpButton()
    let calState = SettingsWindow.state()
    let vaultField = SettingsWindow.pathLabel()
    let obsidianState = SettingsWindow.state()
    let loginCheck = NSSwitch()
    let fdaState = NSTextField(labelWithString: "")
    let runSeg = NSSegmentedControl(labels: ["바로", "AI만 몰아서", "모두 몰아서"], trackingMode: .selectOne, target: nil, action: nil)
    let dayBar = DayBar()
    var timeRow = NSView()
    let startPopup = NSPopUpButton()
    let endPopup = NSPopUpButton()
    let runNote = SettingsWindow.note("")
    // 카카오톡
    let kakaoCheck = NSSwitch()
    let modePopup = NSPopUpButton()
    let intervalField = SettingsWindow.numField()
    let meField = NSTextField()
    // 바쁘면 미루기 · 잠자기 막기 · 웹·폰 접속
    let busyCheck = NSSwitch()
    let busyCpuPopup = NSPopUpButton()
    let busyGpuPopup = NSPopUpButton()
    let awakeCheck = NSSwitch()
    let wakeState = NSTextField(labelWithString: "")
    var wakeCheckedAt = Date.distantPast
    let unlockCheck = NSSwitch(), unlockState = NSTextField(labelWithString: ""), phoneState = NSTextField(labelWithString: "")
    var unlockFix = NSButton(), phoneAllow = NSButton(), phoneDeny = NSButton()
    let serverCheck = NSSwitch()
    let hotkeyCheck = NSSwitch()
    let notchCheck = NSSwitch()
    let hotkeyBtn = NSButton(title: "⌥L", target: nil, action: nil)
    let hotkeyState = SettingsWindow.note("")
    var hotkeyMonitor: Any?
    let sleepKeyCheck = NSSwitch()
    let sleepKeyBtn = NSButton(title: "⌃⌥S", target: nil, action: nil)
    var recordingSleep = false       // 지금 새 키를 받는 줄: 잠자기(true) · 화면 끄기(false)
    let homeAddr = SettingsWindow.mono(), remoteAddr = SettingsWindow.mono()
    var homeRow = NSView(), remoteRow = NSView()
    var remoteCopy = NSButton(), remoteSetup = NSButton()
    var fdaBtn = NSButton(), obsBtn = NSButton(), calAllowBtn = NSButton(), smsBtn = NSButton()
    let pollUnit = NSTextField(labelWithString: "분"), intervalUnit = NSTextField(labelWithString: "분")
    var accounts: AccountsWindow?
    static let cpuSteps = [30, 40, 50, 60, 70, 80, 90], gpuSteps = [20, 30, 40, 50, 60, 70, 80]
    // 녹취 확인 · 카톡 내보내기
    let recordPopup = NSPopUpButton()
    let pollField = SettingsWindow.numField()
    let kakaoField = SettingsWindow.pathLabel()

    init(settings: Settings, app: AppDelegate) {
        s = settings
        self.app = app
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Rappo 설정"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        build()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: 부품
    static func pathLabel() -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.lineBreakMode = .byTruncatingMiddle
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.widthAnchor.constraint(equalToConstant: 250).isActive = true
        return f
    }
    static func numField() -> NSTextField {
        let f = NSTextField()
        f.alignment = .right
        f.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let nf = NumberFormatter(); nf.allowsFloats = false; nf.minimum = 1
        f.formatter = nf
        return f
    }
    static func note(_ t: String) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: t)
        f.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        f.textColor = .secondaryLabelColor
        f.preferredMaxLayoutWidth = 470
        return f
    }
    func header(_ t: String) -> NSTextField {
        let f = NSTextField(labelWithString: t)
        f.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return f
    }
    func button(_ t: String, _ sel: Selector) -> NSButton {
        let b = NSButton(title: t, target: self, action: sel)
        b.bezelStyle = .rounded
        return b
    }
    func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let r = NSStackView(views: views)
        r.spacing = spacing
        r.alignment = .firstBaseline
        return r
    }
    func page(_ views: [NSView]) -> NSView {
        let st = NSStackView(views: views)
        st.orientation = .vertical
        st.alignment = .leading
        st.spacing = 10
        st.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        st.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: v.topAnchor), st.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            st.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            st.bottomAnchor.constraint(lessThanOrEqualTo: v.bottomAnchor),
        ])
        return v
    }
    // 길어지는 탭: 세로로 스크롤
    final class FlipView: NSView { override var isFlipped: Bool { true } }
    func scrollPage(_ views: [NSView]) -> NSView {
        let st = NSStackView(views: views)
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 10
        st.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        st.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlipView(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(st)
        let sc = NSScrollView(); sc.hasVerticalScroller = true; sc.drawsBackground = false; sc.autohidesScrollers = true
        sc.documentView = doc
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: doc.topAnchor), st.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            st.trailingAnchor.constraint(equalTo: doc.trailingAnchor), st.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: sc.contentView.widthAnchor),
        ])
        return sc
    }
    let smsState = SettingsWindow.state()
    let kakaoState = SettingsWindow.state()
    func gap(_ h: CGFloat = 6) -> NSView { let v = NSView(); v.heightAnchor.constraint(equalToConstant: h).isActive = true; return v }

    // MARK: 화면 — 줄마다 [색 아이콘] 이름 ⓘ ······ [조작]. 긴 설명은 ⓘ 안에
    static let lineWidth: CGFloat = 540
    static func state() -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.font = .systemFont(ofSize: 12)
        f.textColor = .secondaryLabelColor
        f.lineBreakMode = .byTruncatingTail
        return f
    }
    static func mono() -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        f.isSelectable = true
        return f
    }
    // 시스템 설정처럼 색 칸 안의 흰 아이콘
    static func tile(_ symbol: String, _ color: NSColor) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = color.cgColor
        v.layer?.cornerRadius = 6
        let iv = NSImageView()
        iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iv.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        iv.contentTintColor = .white
        for x in [v, iv] { x.translatesAutoresizingMaskIntoConstraints = false }
        v.addSubview(iv)
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 24), v.heightAnchor.constraint(equalToConstant: 24),
            iv.centerXAnchor.constraint(equalTo: v.centerXAnchor), iv.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }
    // 하위 줄 앞의 작은 회색 아이콘 (색 칸과 같은 폭)
    static func glyph(_ symbol: String) -> NSView {
        let iv = NSImageView()
        iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iv.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        iv.contentTintColor = .secondaryLabelColor
        iv.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return iv
    }
    func iconButton(_ symbol: String, _ tip: String, _ sel: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: sel)
        b.isBordered = false
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = tip
        return b
    }
    // ⓘ: 올리면 설명, 누르면 작은 말풍선
    func infoButton(_ tip: String) -> NSButton {
        let b = iconButton("info.circle", tip, #selector(showInfo(_:)))
        b.contentTintColor = .tertiaryLabelColor
        return b
    }
    @objc func showInfo(_ b: NSButton) {
        let t = NSTextField(wrappingLabelWithString: b.toolTip ?? "")
        t.font = .systemFont(ofSize: 12)
        t.preferredMaxLayoutWidth = 280
        let st = NSStackView(views: [t])
        st.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        let vc = NSViewController()
        vc.view = st
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        pop.show(relativeTo: b.bounds, of: b, preferredEdge: .maxY)
    }
    func line(_ icon: NSView?, _ title: String, info: String? = nil, indent: Bool = false, _ right: [NSView]) -> NSStackView {
        let name = NSTextField(labelWithString: title)
        if indent { name.textColor = .secondaryLabelColor }
        var left: [NSView] = []
        if let i = icon { left.append(i) }
        else if indent { let sp = NSView(); sp.widthAnchor.constraint(equalToConstant: 24).isActive = true; left.append(sp) }
        left.append(name)
        if let t = info { left.append(infoButton(t)) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let r = NSStackView(views: left + [spacer] + right)
        r.spacing = 8
        r.alignment = .centerY
        r.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        r.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        return r
    }
    // 하위 줄의 아무 보기 (아이콘 폭만큼 들여서)
    func indented(_ v: NSView) -> NSStackView {
        let r = NSStackView(views: [v])
        r.edgeInsets = NSEdgeInsets(top: 2, left: 42, bottom: 4, right: 10)
        return r
    }
    // 줄 묶음: 둥근 칸 + 줄 사이 얇은 선
    func card(_ rows: [NSView]) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 10
        box.borderWidth = 0.5
        box.borderColor = .separatorColor
        box.fillColor = NSColor.labelColor.withAlphaComponent(0.035)
        box.contentViewMargins = .zero
        var items: [NSView] = []
        for (i, r) in rows.enumerated() {
            if i > 0 { let sep = NSBox(); sep.boxType = .separator; items.append(sep) }
            items.append(r)
        }
        let st = NSStackView(views: items)
        st.orientation = .vertical
        st.alignment = .leading
        st.spacing = 0
        st.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        st.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(st)
        let cv = box.contentView!
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: cv.topAnchor), st.bottomAnchor.constraint(equalTo: cv.bottomAnchor),
            st.leadingAnchor.constraint(equalTo: cv.leadingAnchor), st.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
            box.widthAnchor.constraint(equalToConstant: SettingsWindow.lineWidth),
        ])
        for x in items { x.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true }
        return box
    }

    func build() {
        for c in [skipOldCheck, summaryCheck, loginCheck, kakaoCheck, calCheck, busyCheck] { c.target = self; c.action = #selector(changed) }
        for c in [skipOldCheck, summaryCheck, loginCheck, kakaoCheck, calCheck, busyCheck, awakeCheck, serverCheck, hotkeyCheck, sleepKeyCheck, notchCheck] { c.controlSize = .small }
        runSeg.target = self; runSeg.action = #selector(changed)
        for p in [startPopup, endPopup] { p.addItems(withTitles: (0..<24).map { "\($0)시" }) }
        for p in [startPopup, endPopup] { p.target = self; p.action = #selector(changed) }
        aiPopup.addItems(withTitles: ["자동", "로컬 (Ollama)", "Claude Code"])
        aiPopup.target = self; aiPopup.action = #selector(changed)
        modelPopup.widthAnchor.constraint(equalToConstant: 230).isActive = true
        modelPopup.target = self; modelPopup.action = #selector(changed)
        calPopup.target = self; calPopup.action = #selector(changed)
        calPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        sincePicker.datePickerStyle = .textFieldAndStepper
        sincePicker.datePickerElements = [.yearMonthDay, .hourMinute]
        sincePicker.target = self; sincePicker.action = #selector(changed)
        modePopup.addItems(withTitles: ["새 대화 오면 바로", "간격마다", "둘 다"])
        modePopup.target = self; modePopup.action = #selector(changed)
        recordPopup.addItems(withTitles: ["자동", "새 파일 생기면 바로", "간격마다 확인", "둘 다"])
        recordPopup.target = self; recordPopup.action = #selector(changed)
        for f in [intervalField, pollField] { f.target = self; f.action = #selector(changed) }
        meField.placeholderString = "비우면 자동 (예: 홍길동)"
        meField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        meField.target = self; meField.action = #selector(changed)

        busyCpuPopup.addItems(withTitles: SettingsWindow.cpuSteps.map { "CPU \($0)%" })
        busyGpuPopup.addItems(withTitles: SettingsWindow.gpuSteps.map { "GPU \($0)%" })
        for p in [busyCpuPopup, busyGpuPopup] { p.target = self; p.action = #selector(changed) }
        awakeCheck.target = self; awakeCheck.action = #selector(toggleAwake)
        hotkeyCheck.target = self; hotkeyCheck.action = #selector(toggleHotkey)
        notchCheck.target = self; notchCheck.action = #selector(toggleNotch)
        hotkeyBtn.target = self; hotkeyBtn.action = #selector(recordHotkey); hotkeyBtn.bezelStyle = .rounded
        hotkeyBtn.toolTip = "누르고 새 키 조합을 누르세요"
        hotkeyBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        sleepKeyCheck.target = self; sleepKeyCheck.action = #selector(toggleSleepKey)
        sleepKeyBtn.target = self; sleepKeyBtn.action = #selector(recordSleepKey); sleepKeyBtn.bezelStyle = .rounded
        sleepKeyBtn.toolTip = "누르고 새 키 조합을 누르세요"
        sleepKeyBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        serverCheck.target = self; serverCheck.action = #selector(toggleServer)
        let label = { (t: String) in NSTextField(labelWithString: t) }
        fdaBtn = button("열기", #selector(openPrivacy))
        unlockFix = button("비밀번호…", #selector(fixUnlock))
        phoneAllow = button("허용", #selector(allowPhone))
        phoneDeny = button("거절", #selector(denyPhone))
        unlockCheck.controlSize = .small
        unlockCheck.target = self; unlockCheck.action = #selector(toggleUnlock)
        unlockState.font = .systemFont(ofSize: 12); phoneState.font = .systemFont(ofSize: 12)
        obsBtn = button("설치", #selector(installObsidian))
        calAllowBtn = button("접근 허용", #selector(allowCalendar))
        smsBtn = button("열기", #selector(openSms))
        remoteCopy = iconButton("doc.on.doc", "복사", #selector(copyRemote))
        remoteSetup = button("설정…", #selector(setupRemote))
        dayBar.translatesAutoresizingMaskIntoConstraints = false
        dayBar.widthAnchor.constraint(equalToConstant: SettingsWindow.lineWidth - 52).isActive = true
        dayBar.heightAnchor.constraint(equalToConstant: 30).isActive = true
        runNote.preferredMaxLayoutWidth = SettingsWindow.lineWidth - 52
        hotkeyState.isHidden = true

        // 1. 기본
        let basic = scrollPage([
            card([
                line(SettingsWindow.tile("power", .systemGreen), "로그인 시 실행", [loginCheck]),
                line(SettingsWindow.tile("lock.fill", .systemOrange), "디스크 접근",
                     info: "카톡·메일·NAS 녹취를 읽으려면 필요해요. 시스템 설정 › 전체 디스크 접근 권한에 Rappo 를 추가해 켜 주세요.",
                     [fdaState, fdaBtn]),
                line(SettingsWindow.tile("cup.and.saucer.fill", .systemBrown), "잠자기 막기",
                     info: "정리·접속 서버가 밤새 돌도록 맥은 깨어 두고, 화면만 꺼져요.", [awakeCheck]),
                line(SettingsWindow.tile("zzz", .systemIndigo), "잠자기 · 끄기",
                     info: "잠자기: 3초 뒤 맥이 잠들어요. 자는 동안 정리·접속 서버가 멈추고, 잠자기 막기가 켜져 있어도 잠들어요.\n맥 끄기: 완전히 꺼요. 끈 맥은 폰·NAS 로 다시 켤 수 없어요.",
                     [button("지금 잠자기", #selector(sleepNow)), button("맥 끄기…", #selector(shutdownNow))]),
                line(nil, "폰에서 깨우기", info: "폰 라포 앱·위젯의 '맥 깨우기'를 누르면 NAS 가 이 맥을 깨워요. 잠든 맥만 깨울 수 있고, 완전히 끈 맥은 못 깨워요.",
                     indent: true, [wakeState, button("확인", #selector(recheckWake))]),
                line(SettingsWindow.tile("lock.open.fill", .systemTeal), "폰에서 잠금 풀기",
                     info: "폰 지문을 확인한 뒤 이 맥의 잠금 화면을 풀어요. 로그인 비밀번호는 이 맥의 키체인에만 저장하고, 끄면 등록한 폰과 함께 지워요.\n맥을 껐다 켠 직후에는 직접 입력해야 해요. 정리·접속 서버는 잠겨 있어도 돌아가요.",
                     [unlockState, unlockFix, unlockCheck]),
                line(nil, "등록한 폰", info: "폰 라포 앱 › 맥 관리 › 잠금 풀기를 누르면 여기에 코드가 떠요. 폰과 코드가 같은지 보고 허용해 주세요.",
                     indent: true, [phoneState, phoneAllow, phoneDeny]),
                line(SettingsWindow.tile("moon.fill", .systemIndigo), "화면 끄기 단축키",
                     info: "어느 앱에서든 누르면 화면이 꺼져요. 키 단추를 누르고 새 조합(⌘·⌥·⌃ + 키)을 누르면 바뀌어요. ⌥ 조합이면 그 키로 치던 특수문자는 입력되지 않아요.",
                     [hotkeyBtn, iconButton("arrow.counterclockwise", "기본값 (⌥L)", #selector(resetHotkey)), hotkeyCheck]),
                line(SettingsWindow.tile("zzz", .systemIndigo), "잠자기 단축키",
                     info: "어느 앱에서든 누르면 3초 뒤 맥이 잠들어요. 그 사이 같은 키를 다시 누르거나 '취소'를 누르면 멈춰요. 자는 동안 정리·접속 서버가 멈추고, 잠자기 막기가 켜져 있어도 잠들어요.",
                     [sleepKeyBtn, iconButton("arrow.counterclockwise", "기본값 (⌃⌥S)", #selector(resetSleepKey)), sleepKeyCheck]),
                line(SettingsWindow.tile("rectangle.topthird.inset.filled", .black), "노치 패널",
                     info: "화면 위쪽 가운데에 마우스를 잠깐 올리면 내 폴더와 새 노트·회의·할 일·일정 추가가 펼쳐져요. 노치가 없는 모니터는 같은 자리예요.",
                     [notchCheck]),
            ]),
            hotkeyState,
            card([
                line(SettingsWindow.tile("books.vertical.fill", .systemPurple), "옵시디언", [obsidianState, obsBtn, button("열기", #selector(openDashboard))]),
                line(nil, "볼트", indent: true, [vaultField, button("변경", #selector(pickVault))]),
            ]),
            card([
                line(SettingsWindow.tile("calendar", .systemRed), "캘린더에 일정 넣기",
                     info: "챙길 날과 대화에서 정한 일정을 넣어요. 구글 캘린더는 시스템 설정 › 인터넷 계정에 Google 계정을 추가하면 목록에 보여요.",
                     [calState, calCheck]),
                line(nil, "캘린더", indent: true, [calAllowBtn, calPopup]),
            ]),
        ])
        // 2. 가져오기
        let sources = scrollPage([
            card([
                line(SettingsWindow.tile("phone.fill", .systemTeal), "통화 녹취", [recordPopup, pollField, pollUnit]),
                line(nil, "폴더", indent: true, [recordField, button("변경", #selector(pickRecord)), button("열기", #selector(openRecord))]),
                line(nil, "이 때 이전은 건너뛰기", indent: true, [sincePicker, skipOldCheck]),
                line(nil, "내 목소리", info: "내 목소리만 녹음된 파일(10초 이상)을 등록하면 전사문에서 ‘나’와 상대를 구분해요.",
                     indent: true, [button("등록…", #selector(enroll))]),
            ]),
            card([
                line(SettingsWindow.tile("message.fill", .systemYellow), "카카오톡", info: "이 맥의 카톡 앱 대화를 자동으로 읽어요. 따로 지정할 폴더는 없어요.", [kakaoCheck]),
                line(nil, "읽는 곳", info: "맥 카톡 앱이 대화를 저장하는 곳(~/Library/Containers/com.kakao.KakaoTalkMac)을 라포가 직접 읽어요. 전체 디스크 접근 권한이 필요해요.",
                     indent: true, [kakaoState]),
                line(nil, "가져오기", indent: true, [modePopup, intervalField, intervalUnit]),
                line(nil, "내 이름", indent: true, [meField]),
                line(nil, "내보내기 파일 (선택)", info: "필요할 때만 쓰세요. 휴대폰 카톡의 ‘대화 내보내기’ 파일처럼 맥 카톡 앱에 없는 대화를 더 넣고 싶을 때, 폴더를 지정하거나 ‘찾기’를 누르면 그 파일들도 함께 정리해요. 지정하지 않아도 맥 카톡 앱 대화는 자동으로 읽어요.",
                     indent: true, [kakaoField, button("찾기", #selector(findKakao)), button("변경", #selector(pickKakao))]),
            ]),
            card([
                line(SettingsWindow.tile("envelope.fill", .systemBlue), "문자 · 메일",
                     info: "문자: 녹취 폴더 옆 ‘문자’ 폴더의 갤럭시 백업(SMS Backup & Restore) 최신 파일을 읽어요.\n메일: 맥 메일 앱 계정의 최근 7일 메일을 읽어요. 따로 켤 것은 없어요.",
                     [smsState, smsBtn]),
            ]),
        ])
        // 3. 정리·AI
        timeRow = line(nil, "시간", indent: true, [startPopup, label("~"), endPopup])
        let barStack = NSStackView(views: [dayBar, runNote])
        barStack.orientation = .vertical; barStack.alignment = .leading; barStack.spacing = 2
        let ai = scrollPage([
            card([
                line(SettingsWindow.tile("clock.fill", .systemBlue), "정리 시간",
                     info: "몰아서 하면 낮에 맥이 가벼워요. 그 시간에 맥이 깨어 있어야 해요. ‘지금 정리’는 언제든 바로 해요.", [runSeg]),
                timeRow,
                indented(barStack),
            ]),
            card([
                line(SettingsWindow.tile("sparkles", .systemPurple), "통화 요약", info: "통화마다 요약 · 할 일 · 정한 일정을 만들어요.", [summaryCheck]),
                line(SettingsWindow.tile("cpu", .systemGray), "AI", [aiState, aiPopup]),
                line(nil, "로컬 모델", info: "이 맥에 받아 둔 모델이 크기와 함께 보여요. ‘자동’은 설치할 때 고른 모델(없으면 Qwen3.5-4B)을 써요.",
                     indent: true, [modelPopup, button("빈 요약 채우기", #selector(resummarize))]),
            ]),
            card([
                line(SettingsWindow.tile("gamecontroller.fill", .systemOrange), "바쁠 땐 미루기",
                     info: "게임 등으로 CPU·GPU 가 1분 평균 이 값을 넘거나 메모리가 부족하면 자동 정리를 미루고 2분마다 다시 봐요. ‘지금 정리’는 바로 해요.",
                     [busyCpuPopup, busyGpuPopup, busyCheck]),
            ]),
        ])
        // 4. 접속
        let acc = AccountsWindow(codeDir: app?.serverDir ?? "", env: app?.serverEnv ?? [:]) { [weak self] in self?.app?.serverAddressLine() }
        accounts = acc
        acc.addr.isHidden = true          // 주소는 위에서 이미 보여 줌
        let accView = acc.window!.contentView!
        acc.window!.contentView = NSView()
        acc.window!.orderOut(nil)
        accView.translatesAutoresizingMaskIntoConstraints = false
        accView.heightAnchor.constraint(equalToConstant: 330).isActive = true
        accView.widthAnchor.constraint(equalToConstant: SettingsWindow.lineWidth + 40).isActive = true
        homeRow = line(SettingsWindow.glyph("house"), "집", [homeAddr, iconButton("doc.on.doc", "복사", #selector(copyHome))])
        remoteRow = line(SettingsWindow.glyph("globe"), "밖", info: "Tailscale 로 와이파이 밖(LTE·5G)에서도 이 주소로 접속해요. 공유기 포트는 열지 마세요.",
                         [remoteAddr, remoteCopy, remoteSetup])
        let web = page([
            card([
                line(SettingsWindow.tile("antenna.radiowaves.left.and.right", .systemBlue), "다른 기기 접속",
                     info: "라포 웹·안드로이드 앱에서 이 맥에 접속해요. 아래 계정으로 로그인해요.", [serverCheck]),
                homeRow,
                remoteRow,
            ]),
            gap(2),
            header("계정"),
            accView,
        ])

        let tabs = NSTabView()
        for (t, v) in [("기본", basic), ("가져오기", sources), ("정리·AI", ai), ("접속", web)] {
            let it = NSTabViewItem(identifier: t); it.label = t; it.view = v; tabs.addTabViewItem(it)
        }
        // 아래 줄: 어느 탭에서나 쓰는 것
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let iconed = { (t: String, sym: String, sel: Selector) -> NSButton in
            let b = self.button(t, sel); b.image = AppDelegate.symbol(sym, size: 12); b.imagePosition = .imageLeading; return b
        }
        let foot = NSStackView(views: [iconed("지금 정리", "arrow.clockwise", #selector(runNow)), iconed("로그", "doc.text", #selector(openLog)),
                                       spacer, iconed("초기화", "arrow.uturn.backward", #selector(resetDefaults))])
        foot.spacing = 8
        let cv = window!.contentView!
        for x in [tabs, foot] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; cv.addSubview(x) }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: cv.topAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -12),
            tabs.widthAnchor.constraint(equalToConstant: 620),
            tabs.heightAnchor.constraint(equalToConstant: 560),
            foot.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 10),
            foot.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 20),
            foot.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -20),
            foot.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -14),
        ])
    }

    func copyText(_ t: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t, forType: .string)
    }
    @objc func copyHome() { copyText("http://" + homeAddr.stringValue) }
    @objc func copyRemote() { copyText("http://" + remoteAddr.stringValue) }
    @objc func setupRemote() { app?.remoteAccess() }

    static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()

    // 설정 값 → 화면
    func load() {
        recordField.stringValue = s.recordDir
        vaultField.stringValue = s.vaultDir
        kakaoField.stringValue = s.kakaoDir.isEmpty ? "안 씀 (필요할 때만)" : s.kakaoDir
        let since = SettingsWindow.fmt.date(from: s.since)
        skipOldCheck.state = since == nil ? .off : .on
        sincePicker.dateValue = since ?? Date()
        summaryCheck.state = s.summary ? .on : .off
        kakaoCheck.state = s.kakaoOn ? .on : .off
        modePopup.selectItem(at: s.kakaoMode.rawValue)
        intervalField.integerValue = s.intervalMin
        meField.stringValue = s.kakaoMe
        recordPopup.selectItem(at: s.recordMode.rawValue)
        pollField.integerValue = s.pollMin
        runSeg.selectedSegment = max(0, min(2, s.runMode))
        startPopup.selectItem(at: s.winStart)
        endPopup.selectItem(at: s.winEnd)
        aiPopup.selectItem(at: s.aiEngine)
        fillModels()
        calCheck.state = s.calOn ? .on : .off
        busyCheck.state = LoadMonitor.enabled ? .on : .off
        busyCpuPopup.selectItem(at: SettingsWindow.cpuSteps.firstIndex(of: Int(LoadMonitor.cpuMax)) ?? 2)
        busyGpuPopup.selectItem(at: SettingsWindow.gpuSteps.firstIndex(of: Int(LoadMonitor.gpuMax)) ?? 2)
        fillCalendars()
        refreshStatus()
        accounts?.reload()
    }

    func fillCalendars() {
        calPopup.removeAllItems()
        let cals = app?.writableCalendars() ?? []
        if cals.isEmpty { calPopup.addItem(withTitle: "(접근 허용을 눌러 주세요)"); calPopup.isEnabled = false; return }
        calPopup.isEnabled = true
        for c in cals { calPopup.addItem(withTitle: app!.calLabel(c)); calPopup.lastItem?.representedObject = c.calendarIdentifier }
        if let i = cals.firstIndex(where: { $0.calendarIdentifier == s.calId }) { calPopup.selectItem(at: i) }
        else if let g = cals.firstIndex(where: { $0.source.title.localizedCaseInsensitiveContains("google") || $0.source.title.contains("@gmail") }) {
            calPopup.selectItem(at: g); s.calId = cals[g].calendarIdentifier
        } else { s.calId = cals[0].calendarIdentifier }
    }
    @objc func allowCalendar() {
        app?.requestCalendar { [weak self] ok in
            guard let self = self else { return }
            if ok { self.s.calOn = true; self.load(); self.app?.syncCalendar() }
            else { self.app?.alert("캘린더 접근이 막혀 있어요", "시스템 설정 › 개인정보 보호 및 보안 › 캘린더에서 Rappo 를 켜 주세요."); self.refreshStatus() }
        }
    }

    // 상태 표시 (권한·로그인·옵시디언·감시 방식)
    // ✓ 는 초록, ⚠️ 는 주황, 나머지는 회색
    func setState(_ f: NSTextField, _ t: String, tip: String? = nil) {
        f.stringValue = t
        f.toolTip = tip
        f.textColor = t.hasPrefix("✓") ? .systemGreen : t.hasPrefix("⚠️") ? .systemOrange : .secondaryLabelColor
    }

    func refreshStatus() {
        guard let app = app else { return }
        loginCheck.state = app.loginEnabled ? .on : .off
        let ok = app.hasFullDiskAccess
        fdaState.font = .systemFont(ofSize: 12)
        setState(fdaState, ok ? "✓ 허용됨" : "⚠️ 필요")
        fdaBtn.isHidden = ok
        let hasVault = FileManager.default.fileExists(atPath: s.vaultDir + "/.obsidian")
        let hasDash = FileManager.default.fileExists(atPath: app.dashboardPath)
        setState(obsidianState, !hasVault ? "⚠️ 볼트 아님" : hasDash ? "✓ 설치됨" : "설치 전",
                 tip: !hasVault ? "‘변경’으로 옵시디언 볼트 폴더를 골라 주세요" : hasDash ? "\(s.baseDir)/라포 홈" : nil)
        obsBtn.title = hasDash ? "업데이트" : "설치"
        recordPopup.toolTip = "지금: " + app.recordLine.title.replacingOccurrences(of: "녹취: ", with: "")
        awakeCheck.state = app.awakeID != 0 ? .on : .off
        if Date().timeIntervalSince(wakeCheckedAt) > 60 { recheckWake() }
        let u = Unlock.shared, trusted = AXIsProcessTrusted()
        unlockCheck.state = u.on ? .on : .off
        unlockFix.isHidden = !u.on
        unlockFix.title = trusted ? "비밀번호…" : "권한 열기"
        setState(unlockState, u.loading && !u.on ? "⚠️ 키체인 허용 필요" : !u.on ? "꺼짐" : !trusted ? "⚠️ 손쉬운 사용 필요" : u.paused ? "⚠️ 멈춤 · 다시 저장" : "✓ 켜짐")
        if let p = u.pendingPhone {
            setState(phoneState, "⚠️ \(p.name) · \(Unlock.code(p.pub))")
            phoneAllow.isHidden = false; phoneDeny.isHidden = false; phoneDeny.title = "거절"
        } else {
            setState(phoneState, u.phones.isEmpty ? "없음" : "✓ " + u.phones.map(\.name).joined(separator: ", "))
            phoneAllow.isHidden = true; phoneDeny.isHidden = u.phones.isEmpty; phoneDeny.title = "지우기"
        }
        loadHotkey()
        notchCheck.state = NotchController.enabled ? .on : .off
        if let d = smsDir {
            let n = ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.lowercased().hasSuffix(".xml") }.count
            setState(smsState, "✓ 문자 \(n)개 · 메일 자동", tip: "문자 폴더: \((d as NSString).lastPathComponent)")
        } else {
            setState(smsState, "문자 폴더 없음 · 메일 자동", tip: "녹취 폴더 옆에 ‘문자’ 폴더를 만들어 백업 파일을 넣어 주세요")
        }
        smsBtn.isHidden = smsDir == nil
        let kr = app.kakaoReadState()
        setState(kakaoState, kr.text, tip: kr.tip)
        let on = app.server?.isRunning == true
        serverCheck.state = on ? .on : .off
        homeRow.isHidden = !on
        remoteRow.isHidden = !on
        if on {
            homeAddr.stringValue = (AppDelegate.lanAddresses().first(where: { !$0.hasPrefix("100.") }) ?? "127.0.0.1") + ":\(app.serverPort)"
            let ts = AppDelegate.tailscaleAddress()
            remoteAddr.stringValue = ts.map { "\($0):\(app.serverPort)" } ?? "Tailscale 없음"
            remoteAddr.textColor = ts == nil ? .secondaryLabelColor : .labelColor
            remoteCopy.isHidden = ts == nil
            remoteSetup.isHidden = ts != nil
        }
        busyCpuPopup.isEnabled = busyCheck.state == .on
        busyGpuPopup.isEnabled = busyCheck.state == .on
        let k = s.kakaoOn
        modePopup.isEnabled = k
        meField.isEnabled = k
        intervalField.isHidden = s.kakaoMode == .change
        intervalUnit.isHidden = intervalField.isHidden
        intervalField.isEnabled = k
        pollField.isHidden = s.recordMode == .change
        pollUnit.isHidden = pollField.isHidden
        sincePicker.isEnabled = skipOldCheck.state == .on
        let mode = max(0, min(2, s.runMode))
        timeRow.isHidden = mode == 0
        dayBar.update(start: s.winStart, end: s.winEnd, mode: mode)
        runNote.stringValue = [
            "들어오면 바로 받아 적고 정리해요",
            "받아 적기는 바로 · AI 정리는 \(s.winStart)시~\(s.winEnd)시",
            "모두 \(s.winStart)시~\(s.winEnd)시에 몰아서",
        ][mode]
        let access = app.calAccess
        calAllowBtn.isHidden = access
        setState(calState, !access ? "⚠️ 허용 필요" : !s.calOn ? "" :
            "✓ \((UserDefaults.standard.dictionary(forKey: "calAdded") ?? [:]).count)개 넣음")
        let model = s.aiModel.isEmpty ? LocalModels.automatic(codeDir: app.codeDir) : s.aiModel
        if LocalModels.mlxReady {
            let all = LocalModels.mlx()
            let list = all.map { "\($0.complete ? "•" : "…") \(LocalModels.short($0.id))  \(LocalModels.size($0.bytes))" }.joined(separator: "\n")
            let tip = "MLX · 쓰는 모델: \(model)\n\n이 맥에 받은 모델 \(all.count)개\n" + list
            if all.contains(where: { $0.id == model && $0.complete }) { setState(aiState, "✓ 로컬 준비됨", tip: tip) }
            else { setState(aiState, "⚠️ 모델 없음", tip: tip + "\n\n\(model) 을(를) 아직 받지 않았어요. 옵시디언 Rappo AI 의 🧠 모델 → 받기로 받을 수 있어요.") }
        } else {
            setState(aiState, "확인 중…")
            app.ollamaState { [weak self] up, names in
                guard let self = self else { return }
                self.ollamaNames = up ? names : nil
                self.fillModels()
                let tip = "Ollama · 쓰는 모델: \(model)\n\n이 맥에 받은 모델 \(names.count)개\n" + names.map { "• " + $0 }.joined(separator: "\n")
                if !up { self.setState(self.aiState, "⚠️ 로컬 모델 없음", tip: "터미널: bash ~/Documents/Rappo/install.sh 에서 로컬 AI 설치를 골라 주세요") }
                else if names.contains(where: { $0 == model || $0 == model + ":latest" }) { self.setState(self.aiState, "✓ 로컬 준비됨", tip: tip) }
                else { self.setState(self.aiState, "⚠️ 모델 없음", tip: tip + "\n\n터미널: ollama pull \(model)") }
            }
        }
    }

    // 로컬 모델 고르기: 자동 / 이 맥에 받은 모델(크기) / 고른 모델이 없으면 '이 맥에 없음' / 직접 입력 · 모델 폴더 열기
    func fillModels() {
        let auto = LocalModels.automatic(codeDir: app?.codeDir ?? "")
        let m = modelPopup.menu ?? NSMenu()
        m.removeAllItems()
        func add(_ title: String, _ id: String?, enabled: Bool = true) {
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.representedObject = id
            it.isEnabled = enabled
            m.addItem(it)
        }
        modelPopup.autoenablesItems = false
        add("자동 — \(LocalModels.short(auto))", "")
        m.addItem(.separator())
        var ids: [String] = []
        if LocalModels.mlxReady {
            let all = LocalModels.mlx()
            add(all.isEmpty ? "받은 모델이 없어요" : "이 맥에 받은 모델 \(all.count)개", nil, enabled: false)
            for x in all {
                add("\(LocalModels.short(x.id))  ·  \(LocalModels.size(x.bytes))\(x.complete ? "" : "  (덜 받음)")", x.id, enabled: x.complete)
                if x.complete { ids.append(x.id) }
            }
        } else if let names = ollamaNames {
            add(names.isEmpty ? "받은 모델이 없어요" : "Ollama 모델 \(names.count)개", nil, enabled: false)
            for n in names { add(n, n); ids.append(n) }
        } else {
            add("모델 목록 확인 중…", nil, enabled: false)
        }
        if !s.aiModel.isEmpty && !ids.contains(s.aiModel) && !ids.contains(s.aiModel + ":latest") {
            add("\(LocalModels.short(s.aiModel))  (이 맥에 없음)", s.aiModel)
        }
        m.addItem(.separator())
        let custom = NSMenuItem(title: "직접 입력…", action: #selector(customModel), keyEquivalent: ""); custom.target = self
        m.addItem(custom)
        if LocalModels.mlxReady {
            let open = NSMenuItem(title: "모델 폴더 열기", action: #selector(openModelFolder), keyEquivalent: ""); open.target = self
            m.addItem(open)
        }
        modelPopup.menu = m
        let cur = s.aiModel
        if let i = m.items.firstIndex(where: { ($0.representedObject as? String) == cur || (!cur.isEmpty && ($0.representedObject as? String) == cur + ":latest") }) {
            modelPopup.selectItem(at: i)
        } else { modelPopup.selectItem(at: 0) }
    }

    @objc func customModel() {
        let a = NSAlert()
        a.messageText = "로컬 모델 직접 입력"
        a.informativeText = LocalModels.mlxReady
            ? "허깅페이스 저장소 이름을 적어 주세요 (예: mlx-community/Qwen3.5-9B-MLX-4bit). 비우면 자동이에요."
            : "Ollama 모델 이름을 적어 주세요 (예: qwen3.5:4b). 비우면 자동이에요."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        f.stringValue = s.aiModel
        a.accessoryView = f
        a.addButton(withTitle: "확인"); a.addButton(withTitle: "취소")
        a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn {
            s.aiModel = f.stringValue.trimmingCharacters(in: .whitespaces)
            app?.applySettings()
        }
        fillModels(); refreshStatus()
    }

    @objc func openModelFolder() {
        fillModels()
        NSWorkspace.shared.open(URL(fileURLWithPath: LocalModels.hubDir))
    }

    // 화면 → 설정 값 (바꾸면 바로 적용)
    @objc func changed() {
        s.since = skipOldCheck.state == .on ? SettingsWindow.fmt.string(from: sincePicker.dateValue) : ""
        s.summary = summaryCheck.state == .on
        s.kakaoOn = kakaoCheck.state == .on
        s.kakaoMode = KakaoMode(rawValue: modePopup.indexOfSelectedItem) ?? .change
        s.intervalMin = max(5, intervalField.integerValue)
        s.kakaoMe = meField.stringValue.trimmingCharacters(in: .whitespaces)
        s.recordMode = RecordMode(rawValue: recordPopup.indexOfSelectedItem) ?? .auto
        s.pollMin = max(1, pollField.integerValue)
        s.runMode = max(0, runSeg.selectedSegment)
        s.winStart = startPopup.indexOfSelectedItem
        s.winEnd = endPopup.indexOfSelectedItem
        s.aiEngine = aiPopup.indexOfSelectedItem
        if let m = modelPopup.selectedItem?.representedObject as? String { s.aiModel = m }
        s.calOn = calCheck.state == .on
        let ud = UserDefaults.standard
        ud.set(busyCheck.state == .on, forKey: "busyCheck")
        ud.set(SettingsWindow.cpuSteps[max(0, busyCpuPopup.indexOfSelectedItem)], forKey: "busyCpu")
        ud.set(SettingsWindow.gpuSteps[max(0, busyGpuPopup.indexOfSelectedItem)], forKey: "busyGpu")
        if let id = calPopup.selectedItem?.representedObject as? String { s.calId = id }
        if s.calOn { app?.syncCalendar() }
        if let app = app, (loginCheck.state == .on) != app.loginEnabled { app.toggleLogin() }
        app?.applySettings()
        refreshStatus()
    }

    func pick(_ title: String, _ current: String, _ done: @escaping (String) -> Void) {
        let p = NSOpenPanel()
        p.message = title
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        if !current.isEmpty { p.directoryURL = URL(fileURLWithPath: current) }
        p.beginSheetModal(for: window!) { r in
            if r == .OK, let u = p.url { done(u.path) }
        }
    }
    // config.sh 와 같은 값이면 저장하지 않는다 (config.sh 를 따라가도록)
    func store(_ v: String, _ envKey: String) -> String { v == (s.base[envKey] ?? "") ? "" : v }

    @objc func pickRecord() {
        pick("통화 녹음 파일이 모이는 폴더를 고르세요", s.recordDir) { [self] path in
            guard path != s.recordDir else { return }
            s.recordDir = store(path, "RAPPO_RECORD")
            // 새 폴더의 기존 녹취는 건너뛰도록 지금 시각부터
            if s.since.isEmpty { s.since = Settings.nowStamp() }
            load(); app?.applySettings(); refreshStatus()
        }
    }
    @objc func pickVault() {
        pick("옵시디언 볼트 폴더를 고르세요", s.vaultDir) { [self] path in
            s.vaultDir = store(path, "RAPPO_VAULT"); load()
        }
    }
    @objc func findKakao(_ sender: NSButton) {
        guard let app = app else { return }
        sender.isEnabled = false; sender.title = "찾는 중…"
        app.findKakaoExports(manual: true) { [weak self] total, new in
            sender.isEnabled = true; sender.title = "찾기"
            guard let self = self else { return }
            self.load()
            if total == 0 {
                app.alert("카톡 내보내기 파일을 못 찾았어요",
                          "카톡에서 대화방 ≡ › 대화 내보내기로 저장한 뒤 다시 눌러 주세요. 다운로드·데스크탑·문서·iCloud·클라우드 폴더 어디에 두어도 돼요.\n(맥 카톡 앱의 대화는 내보내지 않아도 자동으로 읽어요.)")
            } else {
                app.alert("카톡 내보내기 \(total)개를 찾았어요",
                          new > 0 ? "새 파일 \(new)개를 \(app.kakaoImportDir) 로 가져와 정리할게요." : "모두 이미 가져온 파일이에요.")
            }
        }
    }
    @objc func pickKakao() {
        pick("카카오톡 ‘대화 내보내기’ 파일을 넣을 폴더를 고르세요", s.kakaoDir) { [self] path in
            s.kakaoDir = store(path, "RAPPO_KAKAO"); load(); app?.applySettings()
        }
    }
    @objc func openRecord() { app?.openRecord() }
    @objc func installObsidian() { app?.setupObsidian() }
    @objc func openDashboard() { app?.openDashboard() }
    @objc func openPrivacy() { app?.openPrivacy() }
    @objc func runNow() { app?.runNow() }
    @objc func resummarize() { app?.runResummarize() }
    @objc func openLog() { app?.openLog() }
    @objc func enroll() { app?.enrollVoice() }
    @objc func toggleAwake() { app?.toggleAwake(); refreshStatus() }
    @objc func sleepNow() { app?.confirmSleep() }
    // 폰에서 잠금 풀기: 켤 때 비밀번호를 직접 넣는다. 끄면 모두 지운다
    @objc func toggleUnlock() {
        if unlockCheck.state == .on { askUnlockPassword() } else { Unlock.shared.turnOff() }
        app?.writeStatus(); refreshStatus()
    }
    @objc func fixUnlock() {
        if !AXIsProcessTrusted() { askAccessibility() } else { askUnlockPassword() }
        app?.writeStatus(); refreshStatus()
    }
    func askAccessibility() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
    func askUnlockPassword() {
        let a = NSAlert()
        a.messageText = "이 맥의 로그인 비밀번호"
        a.informativeText = "폰 지문을 확인한 뒤 잠금 화면에 대신 넣어요. 이 맥의 키체인에만 저장하고 폰·NAS 로 보내지 않아요.\n등록한 폰과 지문을 쓸 수 있는 사람은 이 맥을 열 수 있게 돼요."
        let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        a.accessoryView = f
        a.addButton(withTitle: "저장"); a.addButton(withTitle: "취소")
        a.window.initialFirstResponder = f
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal(), pw = f.stringValue
        f.stringValue = ""
        guard r == .alertFirstButtonReturn else { return }
        if let e = Unlock.shared.setPassword(pw) { app?.alert("저장하지 않았어요", e); return }
        if !AXIsProcessTrusted() { askAccessibility() }
    }
    @objc func allowPhone() {
        if !Unlock.shared.allowPending() { app?.alert("등록하지 못했어요", "폰에서 다시 눌러 주세요") }
        app?.writeStatus(); refreshStatus()
    }
    @objc func denyPhone() {
        if Unlock.shared.pendingPhone != nil { Unlock.shared.denyPending() } else { Unlock.shared.forgetPhones() }
        app?.writeStatus(); refreshStatus()
    }
    @objc func shutdownNow() { app?.confirmShutdown() }
    @objc func recheckWake() {
        guard let app = app else { return }
        wakeCheckedAt = Date()
        wakeState.font = .systemFont(ofSize: 12)
        setState(wakeState, "확인 중…")
        app.checkWake { [weak self] ok, all in
            guard let self = self else { return }
            if all == 0 { self.setState(self.wakeState, "⚠️ NAS 설정 안 됨", tip: "state/wake.json 에 NAS 깨우기 주소가 없어요") }
            else if ok == 0 { self.setState(self.wakeState, "⚠️ NAS 에 닿지 않아요", tip: "NAS 의 'Rappo wake' 작업이 돌고 있는지 봐 주세요") }
            else { self.setState(self.wakeState, "✓ NAS \(ok)곳 준비됨", tip: ok < all ? "\(all)곳 중 \(ok)곳이 답했어요" : nil) }
        }
    }
    // 화면 끄기 단축키
    // 키 코드 → 이름 (미국 자판 기준 자리). 입력 소스(한글·영어)와 무관하게 같은 키는 같은 이름
    static let keyNames: [Int: String] = {
        var m: [Int: String] = [:]
        let letters: [(Int, String)] = [(kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"), (kVK_ANSI_D, "D"), (kVK_ANSI_E, "E"), (kVK_ANSI_F, "F"),
            (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"), (kVK_ANSI_I, "I"), (kVK_ANSI_J, "J"), (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"), (kVK_ANSI_M, "M"),
            (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"), (kVK_ANSI_P, "P"), (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"), (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"),
            (kVK_ANSI_U, "U"), (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"), (kVK_ANSI_Y, "Y"), (kVK_ANSI_Z, "Z"),
            (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"),
            (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
            (kVK_ANSI_Minus, "-"), (kVK_ANSI_Equal, "="), (kVK_ANSI_LeftBracket, "["), (kVK_ANSI_RightBracket, "]"), (kVK_ANSI_Backslash, "\\"),
            (kVK_ANSI_Semicolon, ";"), (kVK_ANSI_Quote, "'"), (kVK_ANSI_Comma, ","), (kVK_ANSI_Period, "."), (kVK_ANSI_Slash, "/"), (kVK_ANSI_Grave, "`")]
        for (c, n) in letters { m[c] = n }
        return m
    }()
    func loadHotkey() {
        guard let app = app else { return }
        hotkeyCheck.state = app.hotkeyOn ? .on : .off
        sleepKeyCheck.state = app.sleepKeyOn ? .on : .off
        hotkeyBtn.isEnabled = app.hotkeyOn
        sleepKeyBtn.isEnabled = app.sleepKeyOn
        if hotkeyMonitor == nil || recordingSleep { hotkeyBtn.title = app.hotkeyText }
        if hotkeyMonitor == nil || !recordingSleep { sleepKeyBtn.title = app.sleepKeyText }
        hotkeyState.textColor = .systemOrange
        hotkeyState.stringValue = [app.hotkeyError, app.sleepKeyError].compactMap { $0 }.map { "⚠️ " + $0 }.joined(separator: "\n")
        hotkeyState.isHidden = hotkeyState.stringValue.isEmpty
    }
    @objc func toggleNotch() {
        UserDefaults.standard.set(notchCheck.state == .on, forKey: "notchOn")
        app?.notch?.apply()
    }
    @objc func toggleHotkey() { setKeyOn("hotkey", hotkeyCheck.state == .on) }
    @objc func toggleSleepKey() { setKeyOn("sleepKey", sleepKeyCheck.state == .on) }
    @objc func resetHotkey() { resetKey("hotkey") }
    @objc func resetSleepKey() { resetKey("sleepKey") }
    func setKeyOn(_ prefix: String, _ on: Bool) {
        stopRecording()
        UserDefaults.standard.set(on, forKey: prefix + "On")
        app?.registerHotkey(); app?.writeStatus(); loadHotkey()
    }
    func resetKey(_ prefix: String) {
        for k in ["Code", "Mods", "Name"] { UserDefaults.standard.removeObject(forKey: prefix + k) }
        setKeyOn(prefix, true)
    }
    func stopRecording() {
        if let m = hotkeyMonitor { NSEvent.removeMonitor(m); hotkeyMonitor = nil }
    }
    @objc func recordHotkey() { record(sleep: false) }
    @objc func recordSleepKey() { record(sleep: true) }
    func record(sleep: Bool) {
        guard let app = app else { return }
        if hotkeyMonitor != nil {
            stopRecording(); app.registerHotkey(); loadHotkey()
            if recordingSleep == sleep { return }       // 같은 단추를 다시 누르면 그만두기
        }
        recordingSleep = sleep
        let prefix = sleep ? "sleepKey" : "hotkey"
        app.unregisterHotkey()      // 지금 단축키도 새로 고를 수 있게 잠깐 풀어 둔다
        (sleep ? sleepKeyBtn : hotkeyBtn).title = "키 누르기…"
        hotkeyState.textColor = .secondaryLabelColor
        hotkeyState.stringValue = "⌘·⌥·⌃ + 키 (F1~F12 는 혼자도) · esc 취소"
        hotkeyState.isHidden = false
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            if ev.keyCode == UInt16(kVK_Escape) { self.stopRecording(); app.registerHotkey(); self.loadHotkey(); return nil }
            let f = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var mods = 0
            if f.contains(.command) { mods |= cmdKey }
            if f.contains(.option) { mods |= optionKey }
            if f.contains(.control) { mods |= controlKey }
            if f.contains(.shift) { mods |= shiftKey }
            let fkeys: [Int: String] = [kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                                        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
            let code = Int(ev.keyCode)
            var name = fkeys[code] ?? ""
            if name.isEmpty {
                // 키 이름은 '자판 위치(키 코드)'로 정한다 — 한글 입력 상태(ㅣ)나 ⌥ 로 바뀐 글자(¬)와 상관없이 L
                guard mods & (cmdKey | optionKey | controlKey) != 0, let n = SettingsWindow.keyNames[code] else {
                    NSSound.beep(); return nil
                }
                name = n
            }
            let other = sleep ? app.hotkey : app.sleepKey
            if other.code == code && other.mods == mods {
                NSSound.beep()
                self.hotkeyState.textColor = .systemOrange
                self.hotkeyState.stringValue = "⚠️ \(sleep ? "화면 끄기" : "잠자기") 단축키와 같아요. 다른 조합을 눌러 주세요 · esc 취소"
                return nil
            }
            let ud = UserDefaults.standard
            ud.set(code, forKey: prefix + "Code"); ud.set(mods, forKey: prefix + "Mods"); ud.set(name, forKey: prefix + "Name"); ud.set(true, forKey: prefix + "On")
            self.stopRecording()
            app.registerHotkey(); app.writeStatus(); self.loadHotkey()
            return nil
        }
    }
    // 녹취 폴더 옆 문자 백업 폴더 (sms.py 와 같은 이름들, 나스의 자모 풀린 이름도)
    var smsDir: String? {
        let parent = (s.recordDir as NSString).deletingLastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return nil }
        let want = Set(["문자", "메시지", "메세지"])
        return names.first { want.contains($0.precomposedStringWithCanonicalMapping) }.map { parent + "/" + $0 }
    }
    @objc func openSms() { if let d = smsDir { NSWorkspace.shared.open(URL(fileURLWithPath: d)) } }
    @objc func toggleServer() {
        app?.toggleServer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshStatus(); self?.accounts?.reload() }
    }

    @objc func resetDefaults() {
        let a = NSAlert()
        a.messageText = "모든 설정을 처음 값으로 되돌릴까요?"
        a.informativeText = "녹취·볼트 폴더는 설치할 때 정한 값으로 돌아갑니다. 노트는 그대로예요."
        a.addButton(withTitle: "되돌리기"); a.addButton(withTitle: "취소")
        a.beginSheetModal(for: window!) { [self] r in
            guard r == .alertFirstButtonReturn else { return }
            s.reset(); load(); app?.applySettings()
        }
    }
}


// 정리 시간 막대: 하루 24시간 중 몰아서 정리하는 시간을 칠한다 (바로 모드면 하루 전체를 옅게)
final class DayBar: NSView {
    var start = 0, end = 6, mode = 0
    func update(start: Int, end: Int, mode: Int) {
        self.start = start; self.end = end; self.mode = mode
        toolTip = mode == 0 ? "언제든 바로" : "\(start)시~\(end)시"
        needsDisplay = true
    }
    override func draw(_ dirty: NSRect) {
        let w = bounds.width, barH: CGFloat = 12
        let top = bounds.height - barH
        let track = NSBezierPath(roundedRect: NSRect(x: 0, y: top, width: w, height: barH), xRadius: 4, yRadius: 4)
        NSColor.quaternaryLabelColor.setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        NSColor.controlAccentColor.withAlphaComponent(mode == 0 ? 0.35 : 0.9).setFill()
        let x = { (h: Int) in CGFloat(h) / 24 * w }
        if mode == 0 { NSRect(x: 0, y: top, width: w, height: barH).fill() }
        else if start < end { NSRect(x: x(start), y: top, width: x(end) - x(start), height: barH).fill() }
        else if start > end {
            NSRect(x: x(start), y: top, width: w - x(start), height: barH).fill()
            NSRect(x: 0, y: top, width: x(end), height: barH).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.tertiaryLabelColor]
        for h in [0, 6, 12, 18, 24] {
            let t = "\(h)시" as NSString
            let sz = t.size(withAttributes: attrs)
            t.draw(at: NSPoint(x: min(max(0, x(h) - sz.width / 2), w - sz.width), y: 0), withAttributes: attrs)
        }
    }
}


// MARK: - 처음 설치 창 (dmg 로 받은 앱): 몇 가지를 고르면 install.sh 를 대신 돌린다

final class SetupWindow: NSWindowController {
    let codeDir: String
    weak var app: AppDelegate?
    let brewState = NSTextField(wrappingLabelWithString: "")
    let brewBtn = NSButton(title: "Homebrew 설치하기…", target: nil, action: nil)
    let recField = SettingsWindow.pathLabel()
    let vaultPopup = NSPopUpButton()
    let baseField = NSTextField()
    let paraCheck = NSButton(checkboxWithTitle: "PARA 노트 정리 방식도 함께 (프로젝트·영역 폴더, 템플릿, PARA 대시보드)", target: nil, action: nil)
    let roleFull = NSButton(radioButtonWithTitle: "이 맥에서 정리하기 — 통화 녹음·카카오톡을 받아 적고 할 일·캘린더까지", target: nil, action: nil)
    let roleView = NSButton(radioButtonWithTitle: "AI·보기만 — 다른 맥에서 이미 정리하고 있어요 (같은 볼트를 동기화해서 봐요)", target: nil, action: nil)
    let aiPopup = NSPopUpButton()
    var fullOnly: [NSView] = []
    static let models: [(id: String, title: String, ram: Int)] = [
        ("", "설치 안 함", 0),
        ("mlx-community/Qwen3.5-4B-MLX-4bit", "Qwen3.5 4B — 빠르고 가벼워요 (약 3GB, 메모리 8GB 이상)", 8),
        ("mlx-community/Qwen3.5-9B-MLX-4bit", "Qwen3.5 9B — 더 정확해요 (약 6GB, 메모리 16GB 이상)", 16),
    ]
    static var ramGB: Int { Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded()) }
    let convertCheck = NSButton(checkboxWithTitle: "이미 있는 녹취도 모두 받아 적기 (오래 걸릴 수 있어요)", target: nil, action: nil)
    let installBtn = NSButton(title: "설치", target: nil, action: nil)
    let stepLabel = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let logView = NSTextView()
    var form: NSView!
    var progress: NSView!
    var done: NSView!
    var vaults: [String] = []
    var proc: Process?

    init(codeDir: String, app: AppDelegate) {
        self.codeDir = codeDir
        self.app = app
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Rappo 설치"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        build()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func label(_ t: String, bold: Bool = false, size: CGFloat = NSFont.systemFontSize) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: t)
        f.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        f.preferredMaxLayoutWidth = 540
        return f
    }
    func note(_ t: String) -> NSTextField { let f = SettingsWindow.note(t); f.preferredMaxLayoutWidth = 540; return f }
    func btn(_ t: String, _ sel: Selector) -> NSButton { let b = NSButton(title: t, target: self, action: sel); b.bezelStyle = .rounded; return b }
    func row(_ v: [NSView]) -> NSStackView { let r = NSStackView(views: v); r.spacing = 8; r.alignment = .centerY; return r }
    func stack(_ v: [NSView]) -> NSView {
        let st = NSStackView(views: v)
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 10
        st.edgeInsets = NSEdgeInsets(top: 22, left: 26, bottom: 22, right: 26)
        return st
    }

    // 화면 바꾸기: 창 크기를 내용에 맞춘다 (위쪽 위치는 그대로)
    func show(_ v: NSView) {
        guard let w = window else { return }
        w.contentView = v
        v.layoutSubtreeIfNeeded()
        let size = NSSize(width: 600, height: max(200, v.fittingSize.height))
        var f = w.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        f.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - f.height)
        w.setFrame(f, display: true, animate: false)
    }
    var brew: String? { ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) } }

    func build() {
        // 1) 고르기
        let home = NSHomeDirectory()
        var rec = home + "/Documents/Rappo/녹취"
        if let cs = try? FileManager.default.contentsOfDirectory(atPath: home + "/Library/CloudStorage") {
            for c in cs where c.hasPrefix("SynologyDrive-") {
                let d = home + "/Library/CloudStorage/" + c + "/1.Short/녹취"
                if FileManager.default.fileExists(atPath: d) { rec = d; break }
            }
        }
        recField.stringValue = rec
        recField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        vaults = SetupWindow.obsidianVaults()
        vaultPopup.addItems(withTitles: vaults.isEmpty ? ["(옵시디언 볼트가 없어요)"] : vaults.map { ($0 as NSString).lastPathComponent + "  —  " + $0 })
        vaultPopup.addItem(withTitle: "다른 폴더 고르기…")
        vaultPopup.target = self; vaultPopup.action = #selector(vaultChanged)
        vaultPopup.widthAnchor.constraint(equalToConstant: 420).isActive = true
        baseField.widthAnchor.constraint(equalToConstant: 220).isActive = true
        brewBtn.target = self; brewBtn.action = #selector(installBrew); brewBtn.bezelStyle = .rounded
        installBtn.target = self; installBtn.action = #selector(install); installBtn.bezelStyle = .rounded; installBtn.keyEquivalent = "\r"
        for r in [roleFull, roleView] { r.target = self; r.action = #selector(roleChanged) }
        roleFull.state = .on
        let ram = SetupWindow.ramGB
        aiPopup.addItems(withTitles: SetupWindow.models.map { $0.title })
        aiPopup.selectItem(at: ram >= 16 ? 2 : 1)   // 이 맥 메모리에 맞는 것을 미리 골라 둠
        let recTitle = label("통화 녹음 폴더", bold: true)
        let recRow = row([recField, btn("고르기…", #selector(pickRec))])
        let recNote = note("휴대폰 통화 녹음이 동기화되는 폴더 (파일 이름 예: 홍길동_01012345678_20261126143000.m4a)")
        fullOnly = [recTitle, recRow, recNote, convertCheck, paraCheck]
        form = stack([
            label("Rappo(라포) 설치", bold: true, size: 17),
            note("통화 녹음과 카카오톡 대화를 맥 안에서 받아 적고, 옵시디언에 사람별로 정리해요. 몇 가지만 고르면 나머지는 알아서 설치해요."),
            label("준비물", bold: true), row([brewState, brewBtn]),
            label("이 맥에서 할 일", bold: true), roleFull, roleView,
            recTitle, recRow, recNote, convertCheck,
            label("옵시디언 볼트", bold: true), vaultPopup,
            row([NSTextField(labelWithString: "볼트 안 저장 폴더"), baseField]), paraCheck,
            label("로컬 AI 모델", bold: true), aiPopup,
            note("이 맥 메모리 \(ram)GB — 맞는 모델을 미리 골라 뒀어요. 나중에 옵시디언 Rappo AI 의 🧠 모델에서 바꿀 수 있어요."),
            note("이미 있는 노트는 지우거나 덮어쓰지 않아요. 처음 설치는 인터넷 속도에 따라 10~30분쯤 걸려요."),
            row([NSView(), installBtn]),
        ])
        // 2) 설치 중
        spinner.style = .spinning; spinner.controlSize = .small
        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        logView.textContainerInset = NSSize(width: 6, height: 6)
        let sc = NSScrollView(); sc.documentView = logView; sc.hasVerticalScroller = true; sc.borderType = .bezelBorder
        logView.autoresizingMask = [.width]
        logView.minSize = NSSize(width: 0, height: 0); logView.maxSize = NSSize(width: 1e7, height: 1e7)
        logView.isVerticallyResizable = true
        sc.translatesAutoresizingMaskIntoConstraints = false
        sc.widthAnchor.constraint(equalToConstant: 548).isActive = true
        sc.heightAnchor.constraint(equalToConstant: 360).isActive = true
        stepLabel.font = .boldSystemFont(ofSize: 13)
        progress = stack([label("설치하는 중…", bold: true, size: 17), row([spinner, stepLabel]), sc,
                          note("창을 닫아도 설치는 계속돼요. 끝나면 알려 드릴게요.")])
        refreshBrew()
        vaultChanged()
        show(form)
        // 시험용: RAPPO_SNAPSHOT_DIR 가 있으면 화면을 그림으로 남기고, RAPPO_TEST_AUTOINSTALL 이면 설치 버튼을 누른다
        if snapDir != nil {
            window?.appearance = NSAppearance(named: .aqua)   // 그림으로 남길 때는 밝은 화면으로
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                if ProcessInfo.processInfo.environment["RAPPO_TEST_VIEWER"] != nil, let r = self?.roleView { self?.roleChanged(r) }
                self?.snap("1-form")
                if ProcessInfo.processInfo.environment["RAPPO_TEST_AUTOINSTALL"] != nil { self?.install() }
            }
        }
    }
    var snapDir: String? { ProcessInfo.processInfo.environment["RAPPO_SNAPSHOT_DIR"] }
    func snap(_ name: String) {
        guard let dir = snapDir, let v = window?.contentView else { return }
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        let img = NSImage(size: v.bounds.size)
        img.lockFocus()
        let dark = v.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSColor(white: dark ? 0.17 : 0.93, alpha: 1).setFill()
        v.bounds.fill()
        rep.draw(in: v.bounds)
        img.unlockFocus()
        if let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
        }
    }

    static func obsidianVaults() -> [String] {
        let p = NSHomeDirectory() + "/Library/Application Support/obsidian/obsidian.json"
        guard let d = FileManager.default.contents(atPath: p),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let vs = j["vaults"] as? [String: [String: Any]] else { return [] }
        return vs.values.compactMap { $0["path"] as? String }.filter { FileManager.default.fileExists(atPath: $0) }.sorted()
    }
    var vaultPath: String {
        let i = vaultPopup.indexOfSelectedItem
        if i >= 0 && i < vaults.count { return vaults[i] }
        return ""
    }
    @objc func vaultChanged() {
        if vaultPopup.indexOfSelectedItem == vaultPopup.numberOfItems - 1 {
            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
            p.message = "옵시디언 볼트 폴더를 고르세요"
            if p.runModal() == .OK, let u = p.url {
                vaults.append(u.path)
                vaultPopup.insertItem(withTitle: u.lastPathComponent + "  —  " + u.path, at: vaults.count - 1)
                if vaults.count == 1, vaultPopup.itemTitles.first?.hasPrefix("(옵시디언") == true { vaultPopup.removeItem(at: 0); vaults = [u.path] }
                vaultPopup.selectItem(at: vaults.count - 1)
            } else { vaultPopup.selectItem(at: 0) }
        }
        let v = vaultPath, fm = FileManager.default
        let para = fm.fileExists(atPath: v + "/1. Projects") || fm.fileExists(atPath: v + "/.obsidian/plugins/para-dashboard")
        baseField.stringValue = fm.fileExists(atPath: v + "/2. Areas") ? "2. Areas/통화기록" : "통화기록"
        paraCheck.isHidden = para || v.isEmpty || roleView.state == .on
        paraCheck.state = .off
    }
    @objc func roleChanged(_ sender: NSButton) {
        let viewer = sender === roleView
        roleFull.state = viewer ? .off : .on
        roleView.state = viewer ? .on : .off
        for v in fullOnly { v.isHidden = viewer }
        if !viewer { vaultChanged() }
        if window?.contentView === form { show(form) }
    }
    @objc func pickRec() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "휴대폰 통화 녹음 파일이 모이는 폴더를 고르세요"
        if p.runModal() == .OK, let u = p.url { recField.stringValue = u.path }
    }
    func refreshBrew() {
        let ok = brew != nil
        brewState.stringValue = ok ? "✅ Homebrew 가 있어요 (음성 도구를 설치하는 데 써요)" : "⚠️ Homebrew 가 필요해요. 오른쪽 버튼을 누르면 터미널에서 설치가 시작돼요 (맥 암호를 물어요). 끝나면 이 창으로 돌아와 주세요."
        brewState.preferredMaxLayoutWidth = 380
        brewBtn.isHidden = ok
        installBtn.isEnabled = ok
    }
    @objc func installBrew() {
        // 터미널에서 공식 설치 명령을 실행하는 .command 파일을 연다 (암호 입력은 사용자가 직접)
        let f = NSTemporaryDirectory() + "rappo-homebrew.command"
        let sh = "#!/bin/bash\necho 'Homebrew 를 설치해요. 맥 암호를 물으면 입력해 주세요.'\n/bin/bash -c \"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"\necho; echo '끝났어요. Rappo 설치 창으로 돌아가 주세요.'\n"
        try? sh.write(toFile: f, atomically: true, encoding: .utf8)
        chmod(f, 0o755)
        NSWorkspace.shared.open(URL(fileURLWithPath: f))
        // 설치가 끝났는지 몇 초마다 확인
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if self.brew != nil { t.invalidate(); self.refreshBrew() }
        }
    }

    @objc func install() {
        guard brew != nil else { return }
        let vault = vaultPath
        show(progress)
        spinner.startAnimation(nil)
        stepLabel.stringValue = "준비 중"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [codeDir + "/install.sh"]
        p.currentDirectoryURL = URL(fileURLWithPath: codeDir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["RAPPO_YES"] = "1"; env["RAPPO_FROM_APP"] = "1"
        env["RAPPO_ANS_REC"] = recField.stringValue
        env["RAPPO_ANS_CONVERT"] = convertCheck.state == .on ? "y" : "n"
        let m = SetupWindow.models[max(0, aiPopup.indexOfSelectedItem)]
        env["RAPPO_ANS_AI"] = m.id.isEmpty ? "n" : "y"
        if !m.id.isEmpty { env["RAPPO_ANS_AI_MODEL"] = m.id }
        if roleView.state == .on { env["RAPPO_ROLE"] = "viewer" }
        env["RAPPO_ANS_PARA"] = paraCheck.state == .on && !paraCheck.isHidden ? "y" : "n"
        if !vault.isEmpty { env["RAPPO_ANS_VAULT"] = vault }
        env["RAPPO_ANS_BASE"] = baseField.stringValue.trimmingCharacters(in: .whitespaces)
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let t = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.append(t) }
        }
        p.terminationHandler = { [weak self] pr in
            DispatchQueue.main.async { pipe.fileHandleForReading.readabilityHandler = nil; self?.finished(pr.terminationStatus) }
        }
        do { try p.run(); proc = p } catch { append("실행 실패: \(error.localizedDescription)\n"); finished(1) }
    }
    func append(_ t: String) {
        let clean = t.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        for l in clean.split(separator: "\n") where l.hasPrefix("== ") { stepLabel.stringValue = l.replacingOccurrences(of: "=", with: "").trimmingCharacters(in: .whitespaces) }
        logView.textStorage?.append(NSAttributedString(string: clean, attributes: [.font: logView.font!, .foregroundColor: NSColor.textColor]))
        logView.scrollToEndOfDocument(nil)
        if snapDir != nil, clean.contains("== 3/5") { DispatchQueue.main.async { [weak self] in self?.snap("2-progress") } }
    }
    func finished(_ status: Int32) {
        spinner.stopAnimation(nil)
        proc = nil
        let ok = status == 0 && FileManager.default.fileExists(atPath: codeDir + "/config.sh")
        if !ok {
            stepLabel.stringValue = "설치를 마치지 못했어요 — 아래 기록을 확인하고 다시 시도해 주세요"
            let again = btn("다시 시도", #selector(retry))
            (progress as? NSStackView)?.addArrangedSubview(again)
            NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
            return
        }
        app?.setupDone()
        if app?.isViewer == true {
            done = stack([
                label("✅ 설치를 마쳤어요 (AI·보기만)", bold: true, size: 17),
                note("이 맥에서는 옵시디언의 Rappo AI 가 이 맥의 로컬 모델로 돌아가요. 녹음·카톡 정리와 캘린더 반영은 다른 맥이 계속 해요."),
                note("옵시디언을 ⌘Q 로 껐다가 다시 열고, 라포 홈의 ✨ AI 를 눌러 보세요. 모델은 🧠 에서 바꿀 수 있어요."),
                note("닫은 뒤 Rappo 를 다시 열면 메인 맥에 접속해요 (노치 추가 · 지금 정리 · 라포 홈). 메뉴바 라포 › 역할 에서 이 맥을 메인으로 바꿀 수도 있어요."),
                row([btn("라포 홈 열기", #selector(openHome)), btn("닫기", #selector(quitApp))]),
            ])
            show(done)
            NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
            if snapDir != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.snap("3-done") } }
            return
        }
        done = stack([
            label("✅ 설치를 마쳤어요", bold: true, size: 17),
            note("메뉴막대의 겹친 원 아이콘이 Rappo 예요. 아래 세 가지만 해 주세요."),
            label("1. 전체 디스크 접근 권한", bold: true),
            note("카카오톡 대화와 네트워크 드라이브의 녹음을 읽는 데 필요해요. 열리는 설정 창에서 '+' 를 눌러 응용 프로그램의 Rappo 를 추가하고 켜 주세요."),
            btn("전체 디스크 접근 권한 열기", #selector(openFDA)),
            label("2. 로그인할 때 자동 실행", bold: true),
            btn("로그인 시 자동 실행 켜기", #selector(login)),
            label("3. 옵시디언에서 라포 홈 열기", bold: true),
            note("옵시디언이 '플러그인을 신뢰할지' 물으면 허용해 주세요."),
            row([btn("라포 홈 열기", #selector(openHome)), btn("닫기", #selector(closeWin))]),
        ])
        show(done)
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
        if snapDir != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.snap("3-done") } }
    }
    @objc func retry() { logView.string = ""; show(form) }
    @objc func openFDA() { app?.openPrivacy() }
    @objc func login() { if app?.loginEnabled == false { app?.toggleLogin() } }
    @objc func openHome() { app?.openDashboard() }
    @objc func closeWin() { close() }
    @objc func quitApp() { NSApp.terminate(nil) }
}
