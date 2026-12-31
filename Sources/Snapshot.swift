import SwiftUI

/// Chụp giao diện ra PNG để kiểm tra, không ghi gì vào ổ đĩa.
@MainActor func snapshot(iso: String, out: String) -> Never {
    let app = NSApplication.shared; app.setActivationPolicy(.accessory)
    let m = Model()
    let v = NSHostingView(rootView: ContentView().environmentObject(m).background(Color(nsColor: .windowBackgroundColor)))
    let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
    w.contentView = v
    m.load(URL(fileURLWithPath: iso))
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
        MainActor.assumeIsolated {
            m.selected = m.disks.first { $0.removable }?.id
            if CommandLine.arguments.contains("--two") { m.opt.twoParts = true; m.opt.dataFS = .ntfs }
            if let k = CommandLine.arguments.firstIndex(of: "--base") { m.loadBase(URL(fileURLWithPath: CommandLine.arguments[k + 1])) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                MainActor.assumeIsolated {
                    v.setFrameSize(v.fittingSize); v.layoutSubtreeIfNeeded()
                    let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                    v.cacheDisplay(in: v.bounds, to: r)
                    try? r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
                    exit(0)
                }
            }
        }
    }
    app.run(); exit(0)
}
