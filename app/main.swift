// Rappo 앱 시작점 (앱 본체는 Rappo.swift, 노치 패널은 Notch.swift)
import Cocoa

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
