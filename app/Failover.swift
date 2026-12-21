import Foundation

// 자동 넘겨받기 판단 — 공유 폴더의 맥 목록과 시각만 보고 정한다 (화면·네트워크와 떼어 두어 따로 시험할 수 있게).
enum Failover {
    static let wait: TimeInterval = 600            // 메인이 이만큼 안 보이면 넘겨받음
    static let stagger: TimeInterval = 120         // 접속 맥이 여러 대면 순서마다 이만큼 늦게
    static let alive: TimeInterval = 300           // '대신 맡은 메인'이 살아 있다고 보는 신호 나이
    static let asleepHold: TimeInterval = 86_400   // 일부러 재운 메인을 기다려 주는 시간

    /** 메인 맥: 이 맥 대신 메인을 맡았다고 적혀 있는 다른 맥 (가장 최근 것) — 그 맥이 켜지면 내려가게 할 때 쓴다. */
    static func standIn(macs: [[String: Any]], me: String) -> String? {
        macs.filter { ($0["id"] as? String) != me && ($0["role"] as? String) == "main" && ($0["autoFrom"] as? String) == me }
            .max { (($0["at"] as? Double) ?? 0) < (($1["at"] as? Double) ?? 0) }?["id"] as? String
    }

    /** 메인으로 마지막으로 살아 있던 때부터 10분 넘게 비었나 (꺼짐·잠자기). 기록이 없으면 아님. */
    static func wasAway(lastAlive: TimeInterval, now: TimeInterval) -> Bool { lastAlive > 0 && now - lastAlive >= wait }

    static func net24(_ ip: String) -> String { ip.split(separator: ".").prefix(3).joined(separator: ".") }

    /** 메인 맥: 다른 맥이 '나 대신' 메인으로 돌고 있으면 그 맥 (신호가 5분 안). */
    /** chosenAt: 이 맥이 메인으로 '직접' 바뀐 때 (돌려받기·손으로 바꾸기). 그 뒤 10분은 대신 맡았던 맥의 옛 기록을 믿지 않는다
     *  — 넘겨준 맥이 접속으로 다시 열리며 기록을 고치기 전에 이 맥이 먼저 열리기 때문. */
    /** awayEnd: 이 맥이 10분 넘게 꺼져(잠들어) 있다가 돌아온 때. 그런 적이 없으면 다른 맥이 정당하게 대신 맡았을 리 없다
     *  — 예전에 대신 맡았던 맥이 잠깐 깨어 옛 '메인' 기록을 새로 써도, 계속 켜져 있던 이 맥은 물러나지 않는다. */
    static func replacedBy(macs: [[String: Any]], me: String, now: TimeInterval, chosenAt: TimeInterval = 0, awayEnd: TimeInterval, myAutoFrom: String? = nil) -> [String: Any]? {
        if now - chosenAt < wait { return nil }
        let away = awayEnd > chosenAt && now - awayEnd <= wait
        // 내가 '대신 맡은 메인'이고 원래 메인(myAutoFrom)이 돌아왔다고 적어 두었으면: 자리를 비운 적이 없어도 내려간다
        return macs.first { (away || (myAutoFrom != nil && ($0["id"] as? String) == myAutoFrom)) && ($0["id"] as? String) != me && ($0["role"] as? String) == "main"
            && ($0["autoFrom"] as? String) == me && now - (($0["at"] as? Double) ?? 0) < alive }
    }

    /** 접속 맥: 지금 메인을 넘겨받아야 하면 원래 메인 정보, 아니면 nil 과 이유.
     *  - reachable: 지금 메인 맥에 닿음 / quietSince: 메인을 마지막으로 찾은 때(또는 잠에서 깬 때) */
    static func shouldTakeOver(macs: [[String: Any]], me: String, myLans: [String], reachable: Bool,
                               quietSince: TimeInterval, now: TimeInterval) -> (main: [String: Any]?, why: String) {
        if reachable { return (nil, "메인에 닿음") }
        if now - quietSince < wait { return (nil, "아직 10분 안 됨") }
        let mains = macs.filter { ($0["id"] as? String) != me && ($0["role"] as? String) == "main" }
        guard let last = mains.max(by: { (($0["at"] as? Double) ?? 0) < (($1["at"] as? Double) ?? 0) }) else { return (nil, "메인 기록 없음") }
        if now - ((last["at"] as? Double) ?? 0) < wait { return (nil, "메인 신호가 살아 있음") }
        // 일부러 재운 메인(메뉴·단축키·폰의 잠자기)은 꺼진 것이 아니다 — 하루까지는 대신 맡지 않는다
        if (last["asleep"] as? Bool) == true, now - ((last["sleptAt"] as? Double) ?? 0) < asleepHold { return (nil, "메인을 일부러 재움") }
        let mainLan = last["lan"] as? String ?? ""
        if mainLan.isEmpty || !myLans.contains(where: { !$0.hasPrefix("100.") && net24($0) == net24(mainLan) }) { return (nil, "집 네트워크가 아님") }
        let peers = macs.filter { ($0["role"] as? String) == "client" && now - (($0["at"] as? Double) ?? 0) < 1800 }.compactMap { $0["id"] as? String }
        let rank = Set(peers).union([me]).sorted().firstIndex(of: me) ?? 0
        if now - quietSince < wait + Double(rank) * stagger { return (nil, "다른 접속 맥 차례 (\(rank)번째)") }
        return (last, "넘겨받음")
    }
}
