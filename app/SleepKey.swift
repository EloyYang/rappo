// 잠자기 단축키를 눌렀을 때 화면 가운데에 뜨는 3초 안내. 그 사이 같은 키를 다시 누르거나 '취소'를 누르면 멈춘다.
import AppKit

final class SleepNotice: NSObject {
    private var panel: NSPanel?
    private var timer: Timer?
    private var left = 0
    private let title = NSTextField(labelWithString: "")
    var counting: Bool { timer != nil }

    func start(keyText: String, seconds: Int = 3, done: @escaping () -> Void) {
        cancel()
        left = seconds
        let p = makePanel(keyText)
        panel = p
        showLeft()
        let mouse = NSEvent.mouseLocation
        if let f = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.midY - p.frame.height / 2))
        }
        p.orderFrontRegardless()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.left -= 1
            if self.left > 0 { self.showLeft(); return }
            self.cancel()
            done()
        }
        RunLoop.main.add(t, forMode: .common)       // 메뉴가 열려 있어도 흐르게
        timer = t
    }
    @objc func cancel() {
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil); panel = nil
    }
    private func showLeft() { title.stringValue = "\(left)초 뒤 맥이 잠들어요" }

    private func makePanel(_ keyText: String) -> NSPanel {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "zzz", accessibilityDescription: "잠자기")?.withSymbolConfiguration(.init(pointSize: 26, weight: .medium))
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let sub = NSTextField(labelWithString: "\(keyText) 한 번 더 누르면 취소")
        sub.font = .systemFont(ofSize: 12); sub.textColor = .secondaryLabelColor
        let btn = NSButton(title: "취소", target: self, action: #selector(cancel))
        btn.bezelStyle = .rounded
        let st = NSStackView(views: [icon, title, sub, btn])
        st.orientation = .vertical; st.alignment = .centerX; st.spacing = 6
        st.setCustomSpacing(14, after: sub)
        st.translatesAutoresizingMaskIntoConstraints = false
        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 290, height: 160))
        bg.material = .popover; bg.state = .active
        bg.wantsLayer = true; bg.layer?.cornerRadius = 14; bg.layer?.masksToBounds = true
        bg.addSubview(st)
        NSLayoutConstraint.activate([st.centerXAnchor.constraint(equalTo: bg.centerXAnchor), st.centerYAnchor.constraint(equalTo: bg.centerYAnchor)])
        let p = NSPanel(contentRect: bg.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.level = .statusBar; p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = bg
        return p
    }
}
