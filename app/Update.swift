// Rappo 자동 업데이트 — dmg 로 설치한 앱이 GitHub 릴리스에서 새 버전을 받아 스스로 바꾸고 다시 연다.
// - 6시간마다(그리고 켠 뒤 1분 뒤) https://api.github.com/repos/EloyYang/rappo/releases 를 본다 (공개 저장소, 로그인 없음)
// - 지금 버전: Info.plist RappoTag (make_dmg.sh 가 'v3.8.0-beta.3' 처럼 적음). 베타를 쓰는 맥은 베타도 받는다
// - 정리 중이면 끝날 때까지 미룬다. 받은 dmg 안 앱의 묶음 아이디·서명이 맞아야만 바꾼다
// - 동기화 폴더의 코드로 build.sh 가 만든 앱(Info.plist CNCodeDir 있음)은 그 폴더를 따라가므로 여기서 바꾸지 않는다
import Cocoa

private var updateTimer: Timer?
private var updateBusy = false

struct RappoVersion: Comparable {
    let nums: [Int]; let pre: String; let preN: Int
    // "v3.8.0-beta.2" → [3,8,0] · beta · 2  ("3.8.0" 은 정식 = 베타보다 나중)
    init?(_ tag: String) {
        var t = tag.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("v") { t.removeFirst() }
        let parts = t.split(separator: "-", maxSplits: 1).map(String.init)
        let n = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !n.isEmpty, n.count == parts[0].split(separator: ".").count else { return nil }
        nums = n + Array(repeating: 0, count: max(0, 3 - n.count))
        if parts.count > 1 {
            let p = parts[1].split(separator: ".").map(String.init)
            pre = p[0]; preN = p.count > 1 ? Int(p[1]) ?? 0 : 0
        } else { pre = ""; preN = 0 }
    }
    var isBeta: Bool { !pre.isEmpty }
    static func < (a: RappoVersion, b: RappoVersion) -> Bool {
        if a.nums != b.nums { return a.nums.lexicographicallyPrecedes(b.nums) }
        if a.pre.isEmpty != b.pre.isEmpty { return !a.pre.isEmpty }       // 베타 < 정식
        if a.pre != b.pre { return a.pre < b.pre }                        // alpha < beta < rc
        return a.preN < b.preN
    }
}

extension AppDelegate {
    static let releasesAPI = "https://api.github.com/repos/EloyYang/rappo/releases?per_page=20"

    var installedTag: String {
        let i = Bundle.main.infoDictionary
        return i?["RappoTag"] as? String ?? "v" + (i?["CFBundleShortVersionString"] as? String ?? "0")
    }
    // dmg 로 설치해 응용 프로그램 폴더 등에 둔 앱만 (dmg 안에서 연 것·build.sh 로 만든 것은 빼고)
    var canSelfUpdate: Bool {
        let b = Bundle.main.bundlePath
        return Bundle.main.infoDictionary?["CNCodeDir"] == nil && b.hasSuffix(".app") && !b.hasPrefix("/Volumes/")
            && FileManager.default.isWritableFile(atPath: (b as NSString).deletingLastPathComponent)
    }
    var autoUpdate: Bool { UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true }
    // 베타를 쓰고 있으면 기본으로 베타도 받는다
    var updateBeta: Bool { UserDefaults.standard.object(forKey: "updateBeta") as? Bool ?? (RappoVersion(installedTag)?.isBeta ?? false) }

    // 메뉴: 업데이트 ▸ (지금 버전 · 지금 확인 · 자동 업데이트 · 베타 버전도 받기)
    func buildUpdateMenu() -> NSMenuItem {
        let it = NSMenuItem(title: "업데이트", action: nil, keyEquivalent: "")
        it.image = AppDelegate.symbol("arrow.down.circle")
        let m = NSMenu()
        let ver = NSMenuItem(title: "지금 \(installedTag)", action: nil, keyEquivalent: ""); ver.isEnabled = false; ver.tag = 901
        m.addItem(ver)
        m.addItem(.separator())
        let now = NSMenuItem(title: "지금 확인", action: #selector(checkUpdatesNow), keyEquivalent: ""); now.target = self
        let auto = NSMenuItem(title: "자동 업데이트", action: #selector(toggleAutoUpdate), keyEquivalent: ""); auto.target = self; auto.tag = 902
        let beta = NSMenuItem(title: "베타 버전도 받기", action: #selector(toggleUpdateBeta), keyEquivalent: ""); beta.target = self; beta.tag = 903
        for x in [now, auto, beta] { m.addItem(x) }
        it.submenu = m
        refreshUpdateMenu(m)
        return it
    }
    func refreshUpdateMenu(_ m: NSMenu?) {
        m?.item(withTag: 902)?.state = autoUpdate ? .on : .off
        m?.item(withTag: 903)?.state = updateBeta ? .on : .off
        let last = UserDefaults.standard.string(forKey: "updateLast") ?? ""
        m?.item(withTag: 901)?.title = "지금 \(installedTag)" + (last.isEmpty ? "" : " · \(last)")
    }
    @objc func toggleAutoUpdate(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!autoUpdate, forKey: "autoUpdate"); refreshUpdateMenu(sender.menu)
    }
    @objc func toggleUpdateBeta(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!updateBeta, forKey: "updateBeta"); refreshUpdateMenu(sender.menu)
    }
    @objc func checkUpdatesNow(_ sender: NSMenuItem) { checkUpdates(manual: true) }

    func startUpdater() {
        guard canSelfUpdate else { return }
        // 방금 업데이트로 다시 열렸으면 알림
        if let from = UserDefaults.standard.string(forKey: "updatedFrom") {
            UserDefaults.standard.removeObject(forKey: "updatedFrom")
            notify("\(from) → \(installedTag)", "새 버전으로 바꿨어요.", header: "Rappo · 업데이트")
        }
        updateTimer?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.checkUpdates(manual: false) }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.checkUpdates(manual: false) }
    }

    func checkUpdates(manual: Bool) {
        guard canSelfUpdate else {
            if manual { alert("이 앱은 여기서 업데이트하지 않아요", "동기화 폴더의 코드로 만든 앱이에요. 그 폴더에서 app/build.sh 로 다시 만들어 주세요.") }
            return
        }
        if updateBusy { return }
        if !manual && !autoUpdate { return }
        // 시험용: defaults write app.rappo.mac updateFeed <주소> 로 다른 릴리스 목록을 볼 수 있음
        let feed = UserDefaults.standard.string(forKey: "updateFeed") ?? AppDelegate.releasesAPI
        guard let url = URL(string: feed), let cur = RappoVersion(installedTag) else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 20
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Rappo-updater", forHTTPHeaderField: "User-Agent")
        updateBusy = true
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                updateBusy = false
                let fmt = DateFormatter(); fmt.dateFormat = "M/d HH:mm"
                UserDefaults.standard.set("확인 \(fmt.string(from: Date()))", forKey: "updateLast")
                guard let data = data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    if manual { self.alert("업데이트를 확인하지 못했어요", err?.localizedDescription ?? "GitHub 응답을 읽지 못했어요.") }
                    return
                }
                // 받을 수 있는 가장 새 버전 (초안 빼고, 베타는 '베타도 받기'일 때만, Rappo.dmg 가 있는 것)
                var best: (RappoVersion, String, String)? = nil
                for r in list {
                    guard (r["draft"] as? Bool) != true, let tag = r["tag_name"] as? String, let v = RappoVersion(tag) else { continue }
                    if v.isBeta && !self.updateBeta { continue }
                    let assets = r["assets"] as? [[String: Any]] ?? []
                    guard let dmg = assets.first(where: { ($0["name"] as? String) == "Rappo.dmg" })?["browser_download_url"] as? String else { continue }
                    if best == nil || best!.0 < v { best = (v, tag, dmg) }
                }
                guard let (v, tag, dmg) = best, cur < v else {
                    if manual { self.alert("최신 버전이에요", "지금 \(self.installedTag) 을(를) 쓰고 있어요.") }
                    return
                }
                if manual {
                    let a = NSAlert()
                    a.messageText = "\(tag) 이(가) 나왔어요"
                    a.informativeText = "지금 \(self.installedTag). 받아서 바꾼 뒤 Rappo 를 다시 열어요 (1~2분)."
                    a.addButton(withTitle: "업데이트"); a.addButton(withTitle: "나중에")
                    NSApp.activate(ignoringOtherApps: true)
                    guard a.runModal() == .alertFirstButtonReturn else { return }
                }
                self.installUpdate(tag: tag, dmgURL: dmg, manual: manual)
            }
        }.resume()
    }

    func installUpdate(tag: String, dmgURL: String, manual: Bool) {
        // 정리 중이면 끝나고 다시 (10분 뒤)
        if running != nil {
            if manual { alert("정리가 끝나면 바꿀게요", "지금 정리 중이에요. 끝나고 자동으로 \(tag) 로 바꿔요.") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in self?.installUpdate(tag: tag, dmgURL: dmgURL, manual: false) }
            return
        }
        guard let u = URL(string: dmgURL), !updateBusy else { return }
        updateBusy = true
        updateStatus("업데이트 받는 중… \(tag)")
        URLSession.shared.downloadTask(with: u) { [weak self] file, resp, err in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("rappo-update-\(UUID().uuidString)")
            var staged: String? = nil, why = err?.localizedDescription ?? ""
            if let file = file, (resp as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true {
                staged = AppDelegate.stageUpdate(dmg: file, work: work, why: &why)
            } else if why.isEmpty { why = "내려받지 못했어요 (\((resp as? HTTPURLResponse)?.statusCode ?? 0))" }
            DispatchQueue.main.async {
                guard let self = self else { return }
                updateBusy = false
                guard let app = staged else {
                    self.updateStatus()
                    if manual { self.alert("업데이트하지 못했어요", why) } else { NSLog("Rappo 업데이트 실패: \(why)") }
                    try? fm.removeItem(at: work)
                    return
                }
                self.swapAndRelaunch(staged: app, work: work.path, tag: tag)
            }
        }.resume()
    }

    // dmg 를 열어 앱을 꺼내 work/Rappo.app 에 두고 확인. 실패하면 nil + 까닭
    static func stageUpdate(dmg: URL, work: URL, why: inout String) -> String? {
        let fm = FileManager.default
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let mnt = work.appendingPathComponent("mnt").path, out = work.appendingPathComponent("Rappo.app").path
        try? fm.createDirectory(atPath: mnt, withIntermediateDirectories: true)
        func sh(_ exe: String, _ args: [String]) -> Int32 {
            let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return -1 }
            p.waitUntilExit(); return p.terminationStatus
        }
        guard sh("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mnt, dmg.path]) == 0 else {
            why = "dmg 를 열지 못했어요"; return nil
        }
        defer { _ = sh("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mnt]) }
        let src = mnt + "/Rappo.app"
        let id = (NSDictionary(contentsOfFile: src + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String) ?? ""
        guard id == Bundle.main.bundleIdentifier else { why = "dmg 안에 Rappo 앱이 없어요"; return nil }
        guard sh("/usr/bin/codesign", ["--verify", "--deep", "--strict", src]) == 0 else {
            why = "받은 앱의 서명이 깨져 있어요 (릴리스 dmg 를 다시 만들어야 해요)"; return nil
        }
        guard sh("/usr/bin/ditto", [src, out]) == 0 else { why = "앱을 꺼내지 못했어요"; return nil }
        return out
    }

    // 이 앱이 끝나면 (서버도 멈춘 뒤) 새 앱으로 바꾸고 다시 연다. 바꾸다 실패하면 원래 앱을 되돌린다
    func swapAndRelaunch(staged: String, work: String, tag: String) {
        let dest = Bundle.main.bundlePath
        let script = work + "/swap.sh"
        let body = """
        #!/bin/bash
        APP_PID="$1"; SRV_PID="$2"; NEW="$3"; DEST="$4"; WORK="$5"
        for i in $(seq 1 60); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.5; done
        if [ -n "$SRV_PID" ]; then
          for i in $(seq 1 20); do kill -0 "$SRV_PID" 2>/dev/null || break; sleep 0.5; done
          kill "$SRV_PID" 2>/dev/null
        fi
        OLD="$DEST.old-$$"
        if mv "$DEST" "$OLD" && /usr/bin/ditto "$NEW" "$DEST"; then
          /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
          rm -rf "$OLD"
        else
          rm -rf "$DEST"; mv "$OLD" "$DEST"
        fi
        /usr/bin/open "$DEST"
        rm -rf "$WORK"
        """
        FileManager.default.createFile(atPath: script, contents: body.data(using: .utf8), attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        let srv = server?.isRunning == true ? String(server!.processIdentifier) : ""
        p.arguments = [script, String(ProcessInfo.processInfo.processIdentifier), srv, staged, dest, work]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { alert("업데이트하지 못했어요", error.localizedDescription); return }
        UserDefaults.standard.set(installedTag, forKey: "updatedFrom")
        updateStatus("업데이트 — 다시 여는 중…")
        NSApp.terminate(nil)
    }
}
