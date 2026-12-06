import Foundation

// 자동 넘겨받기 판단 — 공유 폴더의 맥 목록과 시각만 보고 정한다 (화면·네트워크와 떼어 두어 따로 시험할 수 있게).
enum Failover {
    static let wait: TimeInterval = 600            // 메인이 이만큼 안 보이면 넘겨받음
    static let stagger: TimeInterval = 120         // 접속 맥이 여러 대면 순서마다 이만큼 늦게
    static let alive: TimeInterval = 300           // '대신 맡은 메인'이 살아 있다고 보는 신호 나이

    static func net24(_ ip: String) -> String { ip.split(separator: ".").prefix(3).joined(separator: ".") }

    /** 메인 맥: 다른 맥이 '나 대신' 메인으로 돌고 있으면 그 맥 (신호가 5분 안). */
    static func replacedBy(macs: [[String: Any]], me: String, now: TimeInterval) -> [String: Any]? {
        macs.first { ($0["id"] as? String) != me && ($0["role"] as? String) == "main"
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
        let mainLan = last["lan"] as? String ?? ""
        if mainLan.isEmpty || !myLans.contains(where: { !$0.hasPrefix("100.") && net24($0) == net24(mainLan) }) { return (nil, "집 네트워크가 아님") }
        let peers = macs.filter { ($0["role"] as? String) == "client" && now - (($0["at"] as? Double) ?? 0) < 1800 }.compactMap { $0["id"] as? String }
        let rank = Set(peers).union([me]).sorted().firstIndex(of: me) ?? 0
        if now - quietSince < wait + Double(rank) * stagger { return (nil, "다른 접속 맥 차례 (\(rank)번째)") }
        return (last, "넘겨받음")
    }
}
