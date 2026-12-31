import Foundation

// Chế độ dòng lệnh chỉ để thử nghiệm và CHỈ ghi vào ổ đĩa ảo:
//   TaoUSBBoot --inspect file.iso
//   TaoUSBBoot --list
//   TaoUSBBoot --test-virtual file.iso diskN [--no-verify] [--cancel-after <giây>] [--gpt] [--exfat] [--bypass] [--local] [--full] [--passes N] [--label X]
//     [--part diskNsM] [--two] [--ntfs] [--data TÊN] [--fs-ntfs] [--base file.iso]
//     (file.iso = "-" nghĩa là chỉ format)
//   TaoUSBBoot --hash file.iso
//   TaoUSBBoot --snapshot file.iso out.png   (chụp giao diện, không ghi gì)
let a = CommandLine.arguments
setvbuf(stdout, nil, _IOLBF, 0)
do {
    if a.count >= 3, a[1] == "--inspect" {
        print(try Inspector.inspect(URL(fileURLWithPath: a[2]))); exit(0)
    } else if a.count >= 2, a[1] == "--list" {
        Disks.usable().forEach { print($0.title) }; exit(0)
    } else if a.count >= 3, a[1] == "--hash" {
        try checksums(URL(fileURLWithPath: a[2]), token: CancelToken()) { _ in }.forEach { print($0.0, $0.1) }; exit(0)
    } else if a.count >= 4, a[1] == "--test-virtual" {
        let d = try Disks.info(a[3])
        guard d.isVirtual else { throw AppError("Chế độ này chỉ ghi vào ổ đĩa ảo.") }
        if let k = a.firstIndex(of: "--fatmax"), k + 1 < a.count { fatMax = Int64(a[k + 1])! }
        let i = a[2] == "-" ? nil : try Inspector.inspect(URL(fileURLWithPath: a[2]))
        func val(_ k: String) -> String? { a.firstIndex(of: k).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
        var o = Options()
        o.label = val("--label") ?? i?.label ?? "USB"
        o.scheme = a.contains("--gpt") ? .gpt : .mbr; o.fs = a.contains("--exfat") ? .exfat : .fat32
        o.verify = !a.contains("--no-verify"); o.quick = !a.contains("--full"); o.badBlockPasses = Int(val("--passes") ?? "0") ?? 0
        o.win11Bypass = a.contains("--bypass"); o.localAccount = a.contains("--local")
        if let p = val("--part") { o.target = d.parts.first { $0.id == p }; guard o.target != nil else { throw AppError("Không có phân vùng \(p)") } }
        o.twoParts = a.contains("--two"); o.dataFS = a.contains("--ntfs") ? .ntfs : .exfat; o.dataLabel = val("--data") ?? "DATA"
        if a.contains("--fs-ntfs") { o.fs = .ntfs }
        let base = try val("--base").map { try Inspector.inspect(URL(fileURLWithPath: $0)) }
        var last = ""
        let token = CancelToken()
        if let k = a.firstIndex(of: "--cancel-after"), k + 1 < a.count, let sec = Double(a[k + 1]) {
            DispatchQueue.global().asyncAfter(deadline: .now() + sec) { token.cancel() }
        }
        try Writer(iso: i, base: base, disk: d, opt: o, allowVirtual: true, token: token,
                   progress: { f, s in let t = "\(Int(f * 20) * 5)%"; if t != last { last = t; print(t, s) } },
                   log: { print("LOG", $0) }).run()
        print("OK"); exit(0)
    }
} catch is Cancelled { print("ĐÃ DỪNG"); exit(2)
} catch { print("LỖI:", error.localizedDescription); exit(1) }
if a.count >= 4, a[1] == "--snapshot" { MainActor.assumeIsolated { snapshot(iso: a[2], out: a[3]) } }
USBBootApp.main()
