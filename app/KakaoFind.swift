// 카톡 '대화 내보내기' 파일 찾기 — 사용자가 폴더를 고르지 않아도 되게.
// 다운로드·데스크탑·문서·iCloud Drive·클라우드 폴더(Synology 등)에서 내보내기 파일(.txt/.csv/.zip)을 찾아
// 라포 카톡 폴더(설정의 '내보내기 폴더', 없으면 ~/Documents/Rappo/카카오톡)로 복사한다 → 폴더 감시가 바로 정리.
// 다운로드 폴더 자체를 카톡 폴더로 잡지 않는 까닭: kakao.py 는 그 폴더의 txt·csv·zip 을 모두 읽기 때문.
// - 이름에 kakao·카카오톡·Talk_ 가 들어간 파일만 열어 보고, 내용(첫 4KB)이 카톡 내보내기 형식일 때만 (zip 은 이름으로)
// - 한 번 가져온 파일(경로·크기·수정 시각)은 다시 가져오지 않는다 → 카톡 폴더에서 지워도 되살아나지 않음
import Cocoa

enum KakaoFind {
    struct Found { let url: URL; let size: Int64; let date: Date }
    static let exts: Set<String> = ["txt", "csv", "zip"]
    static let nameRE = try! NSRegularExpression(pattern: "(?i)(kakao|카카오톡|^talk_)")
    // kakao.py 와 같은 형식: PC 날짜 줄 · 모바일 한 줄 · 머리말 · CSV
    static let bodyREs: [NSRegularExpression] = [
        "(?m)^-+ \\d{4}년 \\d{1,2}월 \\d{1,2}일 \\S+ -+\\s*$",
        "(?m)^\\[.+?\\] \\[(오전|오후) \\d{1,2}:\\d{2}\\] ",
        "(?m)^\\d{4}(년 |\\. )\\d{1,2}(월 |\\. )\\d{1,2}(일|\\.) (?:(오전|오후) )?\\d{1,2}:\\d{2}, .+? : ",
        "님과 카카오톡 대화",
        "(?m)^\\ufeff?Date,User,Message",
    ].map { try! NSRegularExpression(pattern: $0) }
    static let skipDirs: Set<String> = ["node_modules", ".git", ".Trash", "Library", "Applications", "__MACOSX", ".obsidian", "Photos Library.photoslibrary"]

    static var defaultDest: String { NSHomeDirectory() + "/Documents/Rappo/카카오톡" }

    // 찾아볼 곳 (깊이 제한)
    static func roots() -> [(String, Int)] {
        let h = NSHomeDirectory(), fm = FileManager.default
        var r: [(String, Int)] = [(h + "/Downloads", 3), (h + "/Desktop", 3), (h + "/Documents", 4),
                                  (h + "/Library/Mobile Documents/com~apple~CloudDocs", 4),
                                  (h + "/Library/Containers/com.kakao.KakaoTalkMac/Data/Downloads", 3),
                                  (h + "/Library/Containers/com.kakao.KakaoTalkMac/Data/Documents", 3)]
        let cloud = h + "/Library/CloudStorage"
        for d in ((try? fm.contentsOfDirectory(atPath: cloud)) ?? []) where !d.hasPrefix(".") { r.append((cloud + "/" + d, 4)) }
        return r.filter { fm.fileExists(atPath: $0.0) }
    }

    static func isExport(_ u: URL) -> Bool {
        let ext = u.pathExtension.lowercased()
        guard exts.contains(ext) else { return false }
        let n = u.lastPathComponent.precomposedStringWithCanonicalMapping
        guard nameRE.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil else { return false }
        if ext == "zip" { return true }
        guard let h = try? FileHandle(forReadingFrom: u) else { return false }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 4096)) ?? Data()
        guard let t = String(data: data, encoding: .utf8) ?? String(data: data.prefix(4000), encoding: .utf8)
                ?? String(data: data, encoding: .utf16) else { return false }
        let s = t.precomposedStringWithCanonicalMapping
        return bodyREs.contains { $0.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
    }

    // 내보내기 파일 찾기 (dest 안의 것은 빼고). 오래 걸릴 수 있으니 백그라운드에서 부른다
    static func scan(excluding dest: String, limit: Int = 60_000) -> [Found] {
        let fm = FileManager.default
        let skipRoots = [URL(fileURLWithPath: dest).standardizedFileURL.path]
        var out: [Found] = [], seen = Set<String>(), visited = 0
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        for (root, depth) in roots() {
            let base = URL(fileURLWithPath: root)
            guard let en = fm.enumerator(at: base, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let u as URL in en {
                visited += 1
                if visited > limit { break }
                let v = try? u.resourceValues(forKeys: Set(keys))
                if v?.isDirectory == true {
                    let p = u.standardizedFileURL.path
                    if en.level >= depth || skipDirs.contains(u.lastPathComponent) || v?.isPackage == true
                        || skipRoots.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { en.skipDescendants() }
                    continue
                }
                let real = u.resolvingSymlinksInPath().standardizedFileURL.path
                guard !seen.contains(real), isExport(u) else { continue }
                seen.insert(real)
                out.append(Found(url: u, size: Int64(v?.fileSize ?? 0), date: v?.contentModificationDate ?? .distantPast))
            }
        }
        return out.sorted { $0.date > $1.date }
    }

    static func key(_ f: Found) -> String { "\(f.url.path)|\(f.size)|\(Int(f.date.timeIntervalSince1970))" }

    // 아직 안 가져온 것만 dest 로 복사. 가져온 개수
    static func importNew(_ found: [Found], to dest: String) -> Int {
        let fm = FileManager.default, ud = UserDefaults.standard
        var done = Set(ud.stringArray(forKey: "kakaoImported") ?? [])
        try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        var n = 0
        for f in found where !done.contains(key(f)) {
            var target = URL(fileURLWithPath: dest).appendingPathComponent(f.url.lastPathComponent)
            let stem = target.deletingPathExtension().lastPathComponent, ext = target.pathExtension
            var i = 2
            while fm.fileExists(atPath: target.path) {
                if ((try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? -1) == f.size { break }   // 같은 파일이 이미 있음
                target = target.deletingLastPathComponent().appendingPathComponent("\(stem)-\(i).\(ext)"); i += 1
            }
            if !fm.fileExists(atPath: target.path) {
                guard (try? fm.copyItem(at: f.url, to: target)) != nil else { continue }
                n += 1
            }
            done.insert(key(f))
        }
        ud.set(Array(Array(done).suffix(5000)), forKey: "kakaoImported")
        return n
    }
}

extension AppDelegate {
    var kakaoImportDir: String { s.kakaoDir.isEmpty ? KakaoFind.defaultDest : s.kakaoDir }

    // 자동: 켠 뒤 40초, 그다음 6시간마다 (카톡 가져오기를 켜고 내보내기 폴더를 지정했을 때만, 조용히)
    func startKakaoFinder() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in self?.findKakaoExports(manual: false) }
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.findKakaoExports(manual: false) }
    }

    func findKakaoExports(manual: Bool, done: ((Int, Int) -> Void)? = nil) {
        // 자동 찾기는 사용자가 '내보내기 파일' 폴더를 직접 지정했을 때만 (맥 카톡 앱 대화는 이것 없이도 자동으로 읽음)
        if !manual && (!s.kakaoOn || isClient || s.kakaoDir.isEmpty) { return }
        let dest = kakaoImportDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = KakaoFind.scan(excluding: dest)
            let n = KakaoFind.importNew(found, to: dest)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if n > 0 {
                    // 설정에 폴더가 비어 있었으면 가져온 곳을 적어 둔다 (감시·정리가 그 폴더를 보게)
                    if self.s.kakaoDir.isEmpty { self.s.kakaoDir = dest; self.applySettings() }
                    if !manual { self.notify("카톡 내보내기 \(n)개를 찾았어요", "라포 카톡 폴더로 가져와 정리할게요.", header: "Rappo · 카카오톡") }
                    self.request(["--kakao-db"])
                }
                done?(found.count, n)
            }
        }
    }
}
