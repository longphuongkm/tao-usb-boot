import Foundation
import CryptoKit

// Phần lõi: nhận diện ISO, liệt kê USB, ghi USB. Không phụ thuộc giao diện.

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
struct Cancelled: Error {}

// MARK: - Chạy lệnh hệ thống

final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var child: Process?
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; let c = child; lock.unlock(); c?.terminate() }
    func check() throws { if isCancelled { throw Cancelled() } }
    func track(_ p: Process?) { lock.lock(); child = p; let f = flag; lock.unlock(); if f { p?.terminate() } }
}

enum Shell {
    /// Chạy lệnh, trả về stdout. stderr được đọc song song để không bị nghẽn ống.
    @discardableResult
    static func run(_ path: String, _ args: [String], token: CancelToken? = nil,
                    onOutput: ((String) -> Void)? = nil) throws -> Data {
        let p = Process()
        if args.allSatisfy({ $0.utf8.allSatisfy { $0 < 128 } }) {
            p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        } else {
            // Process đổi chữ có dấu sang dạng tách rời (NFD), khiến tên ổ hiện sai trong Windows.
            // Truyền qua base64 để giữ đúng dạng liền (NFC); exec giữ nguyên tiến trình nên vẫn dừng được.
            let q = ([path] + args).map { "\"$(printf %s \(Data($0.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()) | /usr/bin/base64 -D)\"" }
            p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", "exec " + q.joined(separator: " ")]
        }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            if path == Writer.wimlib { throw AppError(Writer.wimlibHint) }
            throw error
        }
        token?.track(p)
        defer { token?.track(nil) }
        let group = DispatchGroup()
        nonisolated(unsafe) var errData = Data()
        DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        var data = Data()
        while true {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            data.append(d)
            if let f = onOutput { f(String(decoding: d, as: UTF8.self)) }
        }
        p.waitUntilExit(); group.wait()
        try token?.check()
        guard p.terminationStatus == 0 else {
            let name = (path as NSString).lastPathComponent
            var msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.isEmpty { msg = String(decoding: data.suffix(600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            throw AppError("Lệnh \(name) \(args.first ?? "") bị lỗi (mã \(p.terminationStatus)): \(msg)")
        }
        return data
    }
    static func plist(_ path: String, _ args: [String]) throws -> [String: Any] {
        let d = try run(path, args)
        guard let r = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any]
        else { throw AppError("Không đọc được kết quả của \(path)") }
        return r
    }
}

func gb(_ b: Int64) -> String {
    let f = ByteCountFormatter(); f.countStyle = .file; f.allowedUnits = b < 1_000_000_000 ? [.useMB] : [.useGB]
    return f.string(fromByteCount: b)
}

// MARK: - Ổ đĩa

struct Part: Identifiable, Hashable {
    let id: String, name: String, size: Int64, content: String, mount: String
    /// Phân vùng hệ thống / APFS thì không cho ghi riêng lẻ.
    var usable: Bool {
        size >= 600_000_000 && !["EFI", "Apple_APFS", "Apple_Boot", "Apple_CoreStorage", "Microsoft Reserved", "Windows Recovery"].contains(content)
            && !content.hasPrefix("Apple_APFS")
    }
    var title: String { "\(name.isEmpty ? "Không tên" : name) · \(gb(size)) · \(id)" }
}

struct Disk: Identifiable, Hashable {
    let id: String          // "disk6"
    let name: String
    let size: Int64
    let removable: Bool
    let isVirtual: Bool
    let isInternal: Bool
    let isWhole: Bool
    let volumes: [String]
    let mountPoints: [String]
    let treePath: String
    var parts: [Part] = []

    /// Hai lần đọc có phải cùng một ổ vật lý không (tránh trường hợp rút ra cắm ổ khác vào cùng số disk).
    func sameDevice(as o: Disk) -> Bool {
        id == o.id && size == o.size && name == o.name && treePath == o.treePath
    }
    var title: String {
        var s = "\(name) · \(gb(size)) · \(id)"
        if !volumes.isEmpty { s += " · " + volumes.joined(separator: ", ") }
        if !removable { s = "[SSD/HDD] " + s }
        return s
    }
}

enum Disks {
    static let diskutil = "/usr/sbin/diskutil"

    static func info(_ id: String) throws -> Disk {
        let i = try Shell.plist(diskutil, ["info", "-plist", id])
        let l = try Shell.plist(diskutil, ["list", "-plist", id])
        var vols: [String] = [], mounts: [String] = []
        for d in l["AllDisksAndPartitions"] as? [[String: Any]] ?? [] {
            let parts = (d["Partitions"] as? [[String: Any]] ?? []) + (d["APFSVolumes"] as? [[String: Any]] ?? []) + [d]
            for p in parts {
                if let v = p["VolumeName"] as? String, !v.isEmpty { vols.append(v) }
                if let m = p["MountPoint"] as? String, !m.isEmpty { mounts.append(m) }
            }
        }
        return Disk(id: i["DeviceIdentifier"] as? String ?? id,
                    name: (i["MediaName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "USB",
                    size: (i["TotalSize"] as? NSNumber ?? i["Size"] as? NSNumber)?.int64Value ?? 0,
                    removable: i["RemovableMedia"] as? Bool ?? false,
                    isVirtual: (i["BusProtocol"] as? String) == "Disk Image" || (i["VirtualOrPhysical"] as? String) == "Virtual",
                    isInternal: i["Internal"] as? Bool ?? true,
                    isWhole: i["WholeDisk"] as? Bool ?? false,
                    volumes: vols, mountPoints: mounts,
                    treePath: i["DeviceTreePath"] as? String ?? "",
                    parts: ((l["AllDisksAndPartitions"] as? [[String: Any]])?.first?["Partitions"] as? [[String: Any]] ?? []).map {
                        Part(id: $0["DeviceIdentifier"] as? String ?? "", name: $0["VolumeName"] as? String ?? "",
                             size: ($0["Size"] as? NSNumber)?.int64Value ?? 0, content: $0["Content"] as? String ?? "",
                             mount: $0["MountPoint"] as? String ?? "")
                    })
    }

    /// Ổ vật lý chứa hệ thống đang chạy (phòng khi máy khởi động từ ổ ngoài).
    static func systemDisks() -> Set<String> {
        var r: Set<String> = ["disk0"]
        guard let i = try? Shell.plist(diskutil, ["info", "-plist", "/"]) else { return r }
        if let p = i["ParentWholeDisk"] as? String { r.insert(p) }
        for s in i["APFSPhysicalStores"] as? [[String: Any]] ?? [] {
            if let d = s["APFSPhysicalStore"] as? String { r.insert(whole(d)) }
        }
        return r
    }
    static func whole(_ d: String) -> String {
        guard let m = d.range(of: #"^disk\d+"#, options: .regularExpression) else { return d }
        return String(d[m])
    }

    /// Chỉ trả về ổ cắm ngoài, là ổ thật và không phải ổ hệ thống.
    static func usable() -> [Disk] {
        guard let l = try? Shell.plist(diskutil, ["list", "-plist", "external", "physical"]) else { return [] }
        let sys = systemDisks()
        return (l["WholeDisks"] as? [String] ?? []).compactMap { try? info($0) }
            .filter { !$0.isInternal && $0.isWhole && !$0.isVirtual && $0.size > 0 && !sys.contains($0.id) }
    }
}

// MARK: - ISO

enum Mode: Equatable {
    case copyFiles      // Windows / WinPE: FAT32 rồi chép file, khởi động UEFI
    case raw            // Linux hybrid ISO / .img: ghi nguyên khối
}

struct Entry {
    let rel: String; let size: Int64; let isDir: Bool; let src: String
    var needsSplit: Bool { size > fatMax && rel.lowercased().hasSuffix(".wim") }
}

struct ISOInfo {
    let url: URL
    let size: Int64
    let mode: Mode
    var kind: String
    var label: String
    let contentSize: Int64
    var bigImage = false      // bản Windows > 4 GB, phải chia nhỏ
    var arch: String? = nil
    var needsBase = false     // file .wim/.esd chỉ có Windows: cần ISO để lấy phần khởi động
    var esdMedia = false      // .esd tải từ Microsoft: có đủ phần khởi động bên trong
    var isSetup = false       // bộ cài Windows
    var winName: String? = nil
    var winBuild: Int? = nil
    var hasAnswerFile = false // ISO đã có sẵn autounattend.xml
    var isWin11: Bool { (winBuild ?? 0) >= 22000 }
}

enum Scheme: String, CaseIterable { case mbr = "MBR", gpt = "GPT" }
enum FileSystem: String, CaseIterable { case fat32 = "FAT32", exfat = "ExFAT", ntfs = "NTFS" }

struct Options {
    var scheme = Scheme.mbr
    var fs = FileSystem.fat32        // chỉ đổi được khi "Chỉ format"
    var label = "USBBOOT"
    var target: Part? = nil          // nil: cả ổ; khác nil: chỉ xóa và ghi vào phân vùng này
    var twoParts = false             // boot vừa đủ + phần còn lại để dữ liệu
    var bootSize: Int64? = nil       // nil: tự tính vừa đủ
    var dataFS = FileSystem.exfat
    var dataLabel = "DATA"
    var quick = true
    var badBlockPasses = 0
    var autorun = true
    var verify = true
    var win11Bypass = false          // bỏ kiểm tra TPM / Secure Boot / RAM / CPU
    var localAccount = false         // cho tạo tài khoản không cần mạng
}

final class MountedISO {
    let device: String, path: String
    private let ours: Bool   // chỉ tháo ISO do app tự gắn
    init(_ url: URL) throws {
        // Người dùng có thể đã mở sẵn ISO trong Finder: dùng luôn, gắn lần nữa sẽ báo "Resource busy".
        let file = url.resolvingSymlinksInPath().path
        let open = (try? Shell.plist("/usr/bin/hdiutil", ["info", "-plist"]))?["images"] as? [[String: Any]] ?? []
        for i in open where (i["image-path"] as? String).map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) == file {
            for e in i["system-entities"] as? [[String: Any]] ?? [] {
                if let m = e["mount-point"] as? String, let d = e["dev-entry"] as? String { device = d; path = m; ours = false; return }
            }
        }
        let r = try Shell.plist("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noverify", "-noautofsck",
                                                     "-mountrandom", NSTemporaryDirectory(), "-plist", url.path])
        let e = r["system-entities"] as? [[String: Any]] ?? []
        let devs = e.compactMap { $0["dev-entry"] as? String }.sorted { $0.count < $1.count }
        guard let d = devs.first else { throw AppError("Không mở được file ISO.") }
        guard let m = e.compactMap({ $0["mount-point"] as? String }).first else {
            _ = try? Shell.run("/usr/bin/hdiutil", ["detach", d, "-force"])
            throw AppError("macOS không đọc được nội dung file ISO này.")
        }
        device = d; path = m; ours = true
    }
    func close() {
        guard ours else { return }
        if (try? Shell.run("/usr/bin/hdiutil", ["detach", device])) == nil {
            _ = try? Shell.run("/usr/bin/hdiutil", ["detach", device, "-force"])
        }
    }
    func entries() throws -> [Entry] { try Self.walk(path) }
    static func walk(_ path: String) throws -> [Entry] {
        var out: [Entry] = []
        func walk(_ rel: String) throws {
            let dir = rel.isEmpty ? path : path + "/" + rel
            for n in try FileManager.default.contentsOfDirectory(atPath: dir).sorted() {
                if [".Trashes", ".fseventsd", ".Spotlight-V100", ".DS_Store"].contains(n) { continue }
                let r = rel.isEmpty ? n : rel + "/" + n
                var st = stat()
                guard lstat(path + "/" + r, &st) == 0 else { throw AppError("Không đọc được \(r) trong ISO.") }
                switch st.st_mode & S_IFMT {
                case S_IFDIR: out.append(Entry(rel: r, size: 0, isDir: true, src: path + "/" + r)); try walk(r)
                case S_IFREG: out.append(Entry(rel: r, size: st.st_size, isDir: false, src: path + "/" + r))
                default: break   // FAT32 không chứa được liên kết
                }
            }
        }
        try walk("")
        return out
    }
}

nonisolated(unsafe) var fatMax: Int64 = 4_294_967_295   // chỉ chế độ thử mới đổi

enum Inspector {
    /// ISO "hybrid" có bảng phân vùng thật ở sector đầu nên ghi nguyên khối là khởi động được.
    static func hasPartitionTable(_ url: URL) throws -> Bool {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        guard let s = try h.read(upToCount: 512), s.count == 512, s[510] == 0x55, s[511] == 0xAA else { return false }
        return (0..<4).contains { i in
            let o = 446 + i * 16
            return s[o + 4] != 0 && s[(o + 12)..<(o + 16)].contains { $0 != 0 }
        }
    }

    static func inspect(_ url: URL) throws -> ISOInfo {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw AppError("File này rỗng.") }
        let bootTable = try hasPartitionTable(url)
        let base = url.deletingPathExtension().lastPathComponent
        if ["wim", "esd"].contains(url.pathExtension.lowercased()) { return try inspectWim(url, size) }
        func raw(_ k: String) -> ISOInfo {
            ISOInfo(url: url, size: size, mode: .raw, kind: k, label: base, contentSize: size)
        }
        if url.pathExtension.lowercased() == "img" {
            guard bootTable else { throw AppError("File .img này không có bảng phân vùng nên không khởi động được.") }
            return raw("Ảnh đĩa (.img)")
        }
        let iso: MountedISO
        do { iso = try MountedISO(url) }
        catch { if bootTable { return raw("ISO Linux / hybrid") }; throw error }
        defer { iso.close() }
        let list = try iso.entries()
        let names = Dictionary(list.map { ($0.rel.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let isWindows = names["sources/boot.wim"] != nil || names["bootmgr"] != nil || names["bootmgr.efi"] != nil
        if !isWindows && bootTable { return raw("ISO Linux / hybrid") }

        guard ["bootx64.efi", "bootia32.efi", "bootaa64.efi"].contains(where: { names["efi/boot/" + $0] != nil }) else {
            throw AppError("ISO này không có file khởi động UEFI (EFI/Boot/bootx64.efi). App chưa hỗ trợ loại chỉ khởi động kiểu BIOS cũ, ví dụ Windows 7.")
        }
        for e in list where e.size > fatMax && !["sources/install.wim", "sources/install.esd"].contains(e.rel.lowercased()) {
            throw AppError("File \(e.rel) nặng \(gb(e.size)), vượt giới hạn 4 GB của FAT32 và app không chia nhỏ được file này.")
        }
        let setup = names["sources/install.wim"] != nil || names["sources/install.esd"] != nil || names["sources/install.swm"] != nil
        var info = ISOInfo(url: url, size: size, mode: .copyFiles,
                           kind: setup ? "Bộ cài Windows" : "WinPE / cứu hộ (UEFI)",
                           label: setup ? "WINSETUP" : "WINPE",
                           contentSize: list.reduce(0) { $0 + $1.size })
        info.bigImage = list.contains { $0.size > fatMax }
        info.isSetup = setup
        info.hasAnswerFile = names["autounattend.xml"] != nil
        if let img = names["sources/install.wim"] ?? names["sources/install.esd"] ?? names["sources/install.swm"],
           let w = try? WimInfo(iso.path + "/" + img.rel) { w.describe(&info) }
        return info
    }

    static func inspectWim(_ url: URL, _ size: Int64) throws -> ISOInfo {
        let w: WimInfo
        do { w = try WimInfo(url.path) } catch { if let p = Writer.wimlibProblem() { throw AppError(p) }; throw AppError("Không đọc được file này. File có thể bị hỏng hoặc đang bị mã hóa.") }
        var i = ISOInfo(url: url, size: size, mode: .copyFiles, kind: "Bản Windows", label: "WINSETUP", contentSize: size)
        i.isSetup = true; i.bigImage = size > fatMax
        if w.isMedia { i.esdMedia = true; w.describe(&i); i.kind += " · có sẵn phần khởi động"; return i }
        guard w.images.contains(where: { $0["Build"] != nil && $0["Installation Type"] != "WindowsPE" }) else {
            throw AppError("File này không chứa bản cài Windows (có thể là boot.wim hoặc WinPE). Hãy chọn install.wim, install.esd hoặc file ISO.")
        }
        i.needsBase = true; w.describe(&i)
        return i
    }

    static func fatLabel(_ s: String) -> String {
        let ok = s.uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
        let r = String(String.UnicodeScalarView(ok).prefix(11))
        return r.isEmpty ? "USBBOOT" : r
    }
}

/// Tính mã kiểm tra của file ISO để so với mã trên trang tải.
func checksums(_ url: URL, token: CancelToken, progress: (Double) -> Void) throws -> [(String, String)] {
    let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
    let size = Double(max(try h.seekToEnd(), 1)); try h.seek(toOffset: 0)
    var a = Insecure.MD5(), b = Insecure.SHA1(), c = SHA256(), n = 0.0
    while true {
        try token.check()
        let more = try autoreleasepool { () -> Bool in
            guard let d = try h.read(upToCount: 8 << 20), !d.isEmpty else { return false }
            let g = DispatchGroup(), q = DispatchQueue.global()
            q.async(group: g) { a.update(data: d) }; q.async(group: g) { b.update(data: d) }
            c.update(data: d); g.wait(); n += Double(d.count); return true
        }
        if !more { break }
        progress(n / size)
    }
    func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
    return [("MD5", hex(a.finalize())), ("SHA-1", hex(b.finalize())), ("SHA-256", hex(c.finalize()))]
}

/// Thông tin file .wim / .esd do wimlib đọc.
struct WimInfo {
    var head: [String: String] = [:]
    var images: [[String: String]] = []
    init(_ path: String) throws {
        let t = String(decoding: try Shell.run(Writer.wimlib, ["info", path]), as: UTF8.self)
        for line in t.split(separator: "\n") {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = String(line[..<c]), v = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
            if k == "Index" { images.append([:]) }
            if images.isEmpty { head[k] = v } else { images[images.count - 1][k] = v }
        }
        guard !images.isEmpty else { throw AppError("File không có bản Windows nào.") }
    }
    /// .esd của Microsoft: 1 = file bộ cài, 2 = WinPE, 3 = Windows Setup, 4 trở đi = các bản Windows.
    var isMedia: Bool { images.count >= 4 && images[0]["Name"] == "Windows Setup Media" }
    var isLZMS: Bool { head["Compression"]?.contains("LZMS") == true }
    var editions: [[String: String]] { images.filter { $0["Build"] != nil && $0["Installation Type"] != "WindowsPE" } }

    func describe(_ i: inout ISOInfo) {
        let e = isMedia ? Array(images.dropFirst(3)) : editions
        guard let f = e.first else { return }
        i.winBuild = f["Build"].flatMap { Int($0) }; i.arch = f["Architecture"]
        i.winName = f["Display Name"] ?? f["Name"]
        if e.count > 1, let n = i.winName { i.winName = "\(n) và \(e.count - 1) bản khác" }
        if let b = i.winBuild, b >= 10240, f["Installation Type"] == "Client" {
            let v = b >= 22000 ? "11" : "10"
            i.kind = "Bộ cài Windows \(v), build \(b)"; i.label = "Windows \(v)"
        }
    }
}

// MARK: - Ghi USB

final class Writer {
    let iso: ISOInfo?, base: ISOInfo?, disk: Disk, opt: Options, allowVirtual: Bool   // iso = nil: chỉ format
    private var bootPart = ""
    private(set) var note: String?      // điều người dùng cần biết khi xong
    private var verify: Bool { opt.verify }
    let token: CancelToken
    let progress: (Double, String) -> Void
    let log: (String) -> Void
    private var lastTick = Date.distantPast

    /// allowVirtual = chế độ thử nghiệm: khi bật thì CHỈ ghi được ổ đĩa ảo, không bao giờ ghi ổ thật.
    init(iso: ISOInfo?, base: ISOInfo? = nil, disk: Disk, opt: Options, allowVirtual: Bool = false, token: CancelToken,
         progress: @escaping (Double, String) -> Void, log: @escaping (String) -> Void) {
        self.iso = iso; self.base = base; self.disk = disk; self.opt = opt
        self.allowVirtual = allowVirtual; self.token = token; self.progress = progress; self.log = log
    }

    static var wimlib: String {
        Bundle.main.resourceURL?.appendingPathComponent("wimlib-imagex").path ?? ""
    }

    static let wimlibHint = "Công cụ xử lý bộ cài Windows (wimlib) trong app không chạy được trên máy này. Hãy cài lại app."
    /// nil nếu công cụ wimlib chạy được trên máy này.
    static func wimlibProblem() -> String? {
        do { try Shell.run(wimlib, ["--version"]); return nil } catch { return error.localizedDescription }
    }

    private func tick(_ f: Double, _ s: String, force: Bool = false) {
        guard force || Date().timeIntervalSince(lastTick) > 0.15 else { return }
        lastTick = Date(); progress(min(max(f, 0), 1), s)
    }

    /// Mọi điều kiện an toàn, kiểm tra lại ngay trước khi xóa.
    private func guardTarget(need: Int64 = 0) throws {
        let now = try Disks.info(disk.id)
        guard now.sameDevice(as: disk) else { throw AppError("USB đã bị rút hoặc thay bằng ổ khác. Hãy chọn lại.") }
        guard now.isWhole, !Disks.systemDisks().contains(now.id) else { throw AppError("Từ chối ghi: đây là ổ hệ thống.") }
        guard now.isVirtual == allowVirtual else {
            throw AppError(allowVirtual ? "Chế độ thử chỉ ghi vào ổ đĩa ảo." : "Từ chối ghi: đây là ổ đĩa ảo.")
        }
        guard allowVirtual || !now.isInternal else { throw AppError("Từ chối ghi: đây là ổ gắn trong máy.") }
        if let p = opt.target {
            guard let q = now.parts.first(where: { $0.id == p.id }), q.size == p.size, q.name == p.name, q.content == p.content, q.usable else {
                throw AppError("Phân vùng đã chọn vừa thay đổi. Hãy chọn lại.")
            }
            guard iso?.mode != .raw else { throw AppError("File ảnh này phải ghi vào cả ổ, không ghi vào một phân vùng được.") }
        } else if iso?.mode != .raw, now.size > 2_000_000_000_000 {
            guard opt.scheme == .gpt else { throw AppError("Ổ lớn hơn 2 TB phải chọn GPT.") }
            guard iso == nil ? opt.fs != .fat32 : opt.twoParts else { throw AppError("Ổ lớn hơn 2 TB: hãy bật tạo 2 phân vùng.") }
        }
        // Không được xóa nơi đang chứa file nguồn.
        let hit = opt.target.map { t in now.parts.filter { $0.id == t.id }.map(\.mount) } ?? now.mountPoints
        for u in [iso?.url, base?.url].compactMap({ $0 }) {
            let path = u.resolvingSymlinksInPath().path
            for m in hit where !m.isEmpty && m != "/" && path.hasPrefix(m + "/") {
                throw AppError("File \(u.lastPathComponent) đang nằm trên chính vùng sắp xóa. Hãy chép sang chỗ khác trước.")
            }
        }
        let room = opt.target?.size ?? now.size, want = need + (opt.twoParts && opt.target == nil && iso?.mode == .copyFiles ? 1_000_000_000 : 0)
        guard room >= want else { throw AppError("Không đủ chỗ: cần \(gb(want)), vùng đã chọn có \(gb(room)).") }
    }

    func run() throws {
        let act = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Đang ghi USB")
        defer { ProcessInfo.processInfo.endActivity(act) }
        try guardTarget(need: iso?.mode == .raw ? iso!.size : 0); try token.check()
        let ready = iso?.mode == .copyFiles ? try prepare(iso!) : nil
        defer { ready?.close() }
        if let r = ready { try guardTarget(need: bootNeed(r.list)) }
        if opt.target == nil, opt.badBlockPasses > 0 || !opt.quick { try surfaceTest() }
        switch iso?.mode {
        case .copyFiles: try writeFiles(iso!, ready!.list)
        case .raw: try writeRaw(iso!)
        case nil:
            let root = opt.target == nil ? try format(opt.fs, opt.label) : try formatPart(opt.target!, opt.fs, opt.label)
            if opt.autorun, let root { try writeAutorun(root) }
            sync(); log("Đã format xong (\(opt.scheme.rawValue), \(opt.fs.rawValue))")
        }
        tick(1, "Đang tháo USB an toàn…", force: true)
        if opt.target != nil { sync(); return }   // các phân vùng khác của ổ vẫn đang được dùng
        if !allowVirtual {
            do { try Shell.run(Disks.diskutil, ["eject", disk.id]) }
            catch { log("Chưa tự tháo được USB, hãy bấm Eject trong Finder trước khi rút.") }
        }
    }

    // MARK: Chép file (Windows, WinPE)

    private func fsLabel(_ fs: FileSystem, _ l: String) -> String {
        if fs == .fat32 { return Inspector.fatLabel(l) }
        let t = l.filter { !#"\/:*?"<>|"#.contains($0) && !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "USB" : String(t.prefix(fs == .ntfs ? 32 : 11))
    }

    /// Xóa ổ, tạo một phân vùng duy nhất, trả về nơi gắn (nil nếu là NTFS vì macOS chỉ đọc được).
    /// Luôn kiểm tra an toàn ngay trước khi xóa.
    private func format(_ fs: FileSystem, _ name: String) throws -> String? {
        let l = fsLabel(fs, name), tag = Self.randomTag()
        tick(0, "Đang format (\(opt.scheme.rawValue), \(fs.rawValue))…", force: true)
        log("Format \(disk.id): \(opt.scheme.rawValue), \(fs.rawValue), tên \(l)")
        try guardTarget(); try token.check()
        try Shell.run(Disks.diskutil, ["eraseDisk", "-noEFI", fs == .fat32 ? "FAT32" : "ExFAT", fs == .ntfs ? tag : l, opt.scheme.rawValue, disk.id])
        bootPart = disk.id + "s1"
        if fs == .ntfs, try makeNTFS(bootPart, l, tag) { return nil }
        return try mountPoint(bootPart)
    }

    /// Chỉ xóa một phân vùng có sẵn, không đụng tới các phân vùng khác.
    private func formatPart(_ p: Part, _ fs: FileSystem, _ name: String) throws -> String? {
        let l = fsLabel(fs, name), tag = Self.randomTag()
        tick(0, "Đang format phân vùng \(p.id) (\(fs.rawValue))…", force: true)
        log("Format riêng phân vùng \(p.id) (\(p.name)): \(fs.rawValue), tên \(l)")
        try guardTarget(); try token.check()
        try Shell.run(Disks.diskutil, ["eraseVolume", fs == .fat32 ? "FAT32" : "ExFAT", fs == .ntfs ? tag : l, p.id])
        bootPart = p.id
        if fs == .ntfs, try makeNTFS(p.id, l, tag) { return nil }
        return try mountPoint(p.id)
    }

    /// Hai phân vùng: boot FAT32 cỡ `boot`, phần còn lại là dữ liệu.
    private func formatTwo(_ boot: Int64) throws -> String {
        let l = fsLabel(.fat32, opt.label), dl = fsLabel(opt.dataFS, opt.dataLabel), tag = Self.randomTag()
        let ntfs = opt.dataFS == .ntfs
        tick(0, "Đang chia ổ thành 2 phân vùng…", force: true)
        log("Chia \(disk.id) (\(opt.scheme.rawValue)): boot \(gb(boot)) FAT32 tên \(l), phần còn lại \(opt.dataFS.rawValue) tên \(dl)")
        try guardTarget(need: boot); try token.check()
        try Shell.run(Disks.diskutil, ["partitionDisk", "-noEFI", disk.id, opt.scheme.rawValue,
                                       "FAT32", l, "\(boot)B", opt.dataFS == .fat32 ? "FAT32" : "ExFAT", ntfs ? tag : dl, "R"])
        bootPart = disk.id + "s1"
        // Làm NTFS ngay từ đầu để người dùng nhập mật khẩu lúc còn ngồi trước máy.
        if ntfs { _ = try makeNTFS(disk.id + "s2", dl, tag) }
        return try mountPoint(bootPart)
    }

    private static func randomTag() -> String { "T" + String((0..<9).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! }) }

    /// Tạo NTFS bằng công cụ có sẵn của Apple. Cần quyền quản trị nên macOS sẽ hỏi mật khẩu.
    /// `tag` là tên tạm ngẫu nhiên vừa đặt cho phân vùng: lệnh chạy quyền quản trị chỉ format khi thấy đúng tên này.
    /// Trả về false nếu người dùng không cấp quyền; khi đó phân vùng giữ ExFAT.
    private func makeNTFS(_ part: String, _ name: String, _ tag: String) throws -> Bool {
        let tool = "/System/Library/Filesystems/ntfs.fs/Contents/Resources/BootCampFormatter"
        let sh = #"/usr/sbin/diskutil info "$1" | /usr/bin/grep -qF "$2" || { echo "Sai phân vùng" >&2; exit 9; }; /usr/sbin/diskutil unmount "$1" && "$4" -v "$3" "/dev/$1""#
        let args = [part, tag, name, tool]
        tick(0, "Đang tạo NTFS… macOS sẽ hỏi mật khẩu", force: true)
        do {
            guard FileManager.default.isExecutableFile(atPath: tool) else { throw AppError("Máy này không có công cụ tạo NTFS.") }
            if allowVirtual { try Shell.run("/bin/sh", ["-c", sh, "sh"] + args) }
            else {
                // Tham số đi qua `quoted form` nên tên ổ không thể chen lệnh.
                try Shell.run("/usr/bin/osascript", ["-e", "on run a", "-e", "set c to \"/bin/sh -c\"", "-e", "repeat with x in a", "-e", "set c to c & \" \" & quoted form of (x as text)",
                                                     "-e", "end repeat", "-e", "do shell script c with administrator privileges", "-e", "end run", sh, "sh"] + args)
            }
            log("Đã tạo NTFS trên \(part), tên \(name)")
            _ = try? Shell.run(Disks.diskutil, ["mount", part])
            return true
        } catch {
            _ = try? Shell.run(Disks.diskutil, ["mount", part])
            _ = try? Shell.run(Disks.diskutil, ["rename", part, String(name.prefix(11))])
            note = "Chưa tạo được NTFS nên phân vùng dữ liệu đang là ExFAT."
            log("Không tạo được NTFS, giữ ExFAT: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Chuẩn bị nguồn

    private struct Ready { let list: [Entry]; let close: () -> Void }

    /// Dung lượng phân vùng boot vừa đủ, tính cả phần lẻ của từng file trên FAT32.
    private func bootNeed(_ l: [Entry]) -> Int64 {
        let c: Int64 = 32768
        let used = l.reduce(Int64(0)) { $0 + ($1.isDir ? c : ($1.size + c - 1) / c * c) }
        let n = max(used + used / 100 + 200_000_000, 700_000_000)
        return (n + 1_048_575) / 1_048_576 * 1_048_576
    }

    /// Gom mọi file sẽ nằm trên USB, trước khi xóa bất cứ thứ gì.
    private func prepare(_ iso: ISOInfo) throws -> Ready {
        tick(0, "Đang mở file nguồn…", force: true)
        let tmp = NSTemporaryDirectory() + "taousbboot-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        var mounted: MountedISO?
        // Biết chắc công cụ chạy được trước khi xóa bất cứ thứ gì.
        if iso.isSetup, let p = Self.wimlibProblem() { throw AppError(p) }
        let close = { mounted?.close(); _ = try? FileManager.default.removeItem(atPath: tmp) }
        do {
            var list: [Entry]
            func room(_ n: Int64) throws {
                let v = try URL(fileURLWithPath: tmp).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                guard v > n else { throw AppError("Mac cần trống khoảng \(gb(n)) để chuẩn bị bản Windows, hiện còn \(gb(v)).") }
            }
            func export(_ from: String, _ img: String, _ to: String, _ extra: [String], _ what: String) throws {
                try runWimlib(["export", from, img, to] + extra) { self.tick($0, what) }
            }
            if iso.esdMedia {
                let n = try WimInfo(iso.url.path).images.count
                try room(iso.size * 3)
                log("Dựng bộ cài từ \(iso.url.lastPathComponent)")
                try runWimlib(["apply", iso.url.path, "1", tmp + "/media"]) { self.tick($0, "Đang bung file bộ cài…") }
                let src = tmp + "/media/sources"
                for f in ["boot.wim", "install.wim", "install.esd"] { unlink(src + "/" + f) }
                try export(iso.url.path, "2", src + "/boot.wim", ["--compress=LZX"], "Đang tạo boot.wim…")
                try export(iso.url.path, "3", src + "/boot.wim", ["--boot"], "Đang tạo boot.wim…")
                for k in 4...n {
                    try export(iso.url.path, "\(k)", src + "/install.wim", k == 4 ? ["--compress=LZX"] : [], "Đang chuyển bản Windows \(k - 3)/\(n - 3)…")
                }
                list = try MountedISO.walk(tmp + "/media")
            } else if iso.needsBase {
                guard let base, base.isSetup, base.mode == .copyFiles, !base.needsBase, !base.esdMedia else { throw AppError("Hãy chọn thêm một ISO cài Windows để lấy phần khởi động.") }
                if let a = iso.arch, let b = base.arch, a != b { throw AppError("ISO khởi động là bản \(b) nhưng bản Windows là \(a). Hãy chọn ISO cùng loại.") }
                mounted = try MountedISO(base.url)
                // ei.cfg / pid.txt của ISO gốc có thể ép sai phiên bản nên bỏ đi.
                list = try mounted!.entries().filter {
                    let n = $0.rel.lowercased()
                    return !(n.hasPrefix("sources/install") && [".wim", ".esd", ".swm"].contains { n.hasSuffix($0) }) && n != "sources/ei.cfg" && n != "sources/pid.txt"
                }
                let ext = iso.url.pathExtension.lowercased()
                list.append(Entry(rel: "sources/install." + ext, size: iso.size, isDir: false, src: iso.url.path))
                log("Phần khởi động lấy từ \(base.url.lastPathComponent)")
            } else {
                mounted = try MountedISO(iso.url); list = try mounted!.entries()
            }
            // Bản Windows > 4 GB nén kiểu ESD không chia được: chuyển sang WIM trước.
            for (k, e) in list.enumerated() where e.size > fatMax && e.rel.lowercased().hasPrefix("sources/install.") {
                guard try WimInfo(e.src).isLZMS else { continue }
                try room(e.size * 2)
                log("Chuyển \(e.rel) sang WIM để chia nhỏ được")
                try export(e.src, "all", tmp + "/install.wim", ["--compress=LZX"], "Đang chuyển ESD sang WIM…")
                let n = (try FileManager.default.attributesOfItem(atPath: tmp + "/install.wim")[.size] as? NSNumber)?.int64Value ?? 0
                list[k] = Entry(rel: "sources/install.wim", size: n, isDir: false, src: tmp + "/install.wim")
            }
            if let e = list.first(where: { $0.size > fatMax && !$0.rel.lowercased().hasPrefix("sources/install.") }) {
                throw AppError("File \(e.rel) vượt giới hạn 4 GB của FAT32.")
            }
            // .esd nén WIM thường vẫn chia được khi đổi đuôi
            list = list.map { $0.size > fatMax && $0.rel.lowercased().hasSuffix(".esd") ? Entry(rel: "sources/install.wim", size: $0.size, isDir: false, src: $0.src) : $0 }
            return Ready(list: list, close: close)
        } catch { close(); throw error }
    }

    /// Ghi kín ổ rồi đọc lại. Mỗi khối 4 KB mang số thứ tự riêng nên phát hiện được cả USB giả dung lượng.
    /// Khi không chọn kiểm tra mà tắt "Định dạng nhanh" thì chỉ ghi số 0 để xóa hẳn dữ liệu cũ.
    private func surfaceTest() throws {
        let words = Self.chunk / 8, perFile = 256   // mỗi file 1 GB
        let passes = max(opt.badBlockPasses, 1), testing = opt.badBlockPasses > 0
        let seeds: [UInt64] = [0x5555_5555_5555_5555, 0xAAAA_AAAA_AAAA_AAAA, 0x0F0F_0F0F_0F0F_0F0F, 0xF0F0_F0F0_F0F0_F0F0]
        let x = buffer(), y = buffer(); defer { x.deallocate(); y.deallocate() }
        func fill(_ n: Int, _ seed: UInt64) {
            let p = x.assumingMemoryBound(to: UInt64.self)
            if !testing { memset(x, 0, Self.chunk); return }
            for b in stride(from: 0, to: words, by: 512) {
                let v = seed ^ (UInt64(n) << 20 | UInt64(b / 512)) &* 0x9E37_79B9_7F4A_7C15
                for k in b..<(b + 512) { p[k] = v }
            }
        }
        for pass in 0..<passes {
            let what = testing ? "Kiểm tra khối hỏng, lượt \(pass + 1)/\(passes)" : "Xóa toàn bộ dữ liệu cũ"
            guard var root = try format(.fat32, "KIEMTRA") else { throw AppError("Không gắn được USB.") }
            var fsinfo = statfs(); guard statfs(root, &fsinfo) == 0 else { throw AppError("Không đọc được dung lượng USB.") }
            let count = Int(UInt64(fsinfo.f_bavail) * UInt64(fsinfo.f_bsize) / UInt64(Self.chunk)) - 1
            guard count > 0 else { throw AppError("USB quá nhỏ để kiểm tra.") }
            log("\(what): \(gb(Int64(count) * Int64(Self.chunk)))")
            func each(_ flags: Int32, _ from: Double, _ w: Double, _ verb: String, _ body: (Int32) throws -> Void) throws {
                var fd: Int32 = -1; defer { if fd >= 0 { close(fd) } }
                for n in 0..<count {
                    try token.check()
                    if n % perFile == 0 {
                        if fd >= 0 { _ = fsync(fd); close(fd) }
                        fd = open("\(root)/t\(n / perFile).bin", flags, 0o644)
                        guard fd >= 0 else { throw AppError("Không mở được file kiểm tra trên USB: \(errText())") }
                        _ = fcntl(fd, F_NOCACHE, 1)
                    }
                    fill(n, seeds[pass % 4]); try body(fd)
                    tick(from + Double(n + 1) / Double(count) * w, "\(what): \(verb) \(gb(Int64(n + 1) * Int64(Self.chunk)))")
                }
                _ = fsync(fd)
            }
            try each(O_WRONLY | O_CREAT | O_TRUNC, 0, testing ? 0.5 : 1, "ghi") { try writeAll($0, x, Self.chunk) }
            guard testing else { return }
            try Shell.run(Disks.diskutil, ["unmount", disk.id + "s1"])
            try Shell.run(Disks.diskutil, ["mount", disk.id + "s1"])
            root = try mountPoint(disk.id + "s1")
            try each(O_RDONLY, 0.5, 0.5, "đọc lại") {
                guard try readFull($0, y, Self.chunk) == Self.chunk, memcmp(x, y, Self.chunk) == 0 else {
                    throw AppError("USB có khối hỏng hoặc dung lượng ghi trên vỏ không đúng thật. Không nên dùng USB này.")
                }
            }
        }
        log("Không thấy khối hỏng")
    }

    /// Nhãn dài (có dấu) và biểu tượng hiện trong Windows Explorer.
    private func writeAutorun(_ root: String) throws {
        let label = String(opt.label.filter { !$0.isNewline }.prefix(32))
        let fm = FileManager.default
        let old = (try? fm.contentsOfDirectory(atPath: root))?.first { $0.lowercased() == "autorun.inf" }
        let file = root + "/" + (old ?? "autorun.inf")
        var text = "[autorun]\r\nlabel=\(label)\r\nicon=usbboot.ico\r\n"
        if old != nil, let d = fm.contents(atPath: file) {
            // Giữ nguyên autorun của ISO, chỉ thêm nhãn.
            let t = String(data: d, encoding: d.starts(with: [0xFF, 0xFE]) ? .utf16 : .isoLatin1) ?? ""
            let lines = t.components(separatedBy: .newlines).filter { !$0.isEmpty && !$0.lowercased().hasPrefix("label") }
            text = lines.flatMap { $0.lowercased().hasPrefix("[autorun") ? [$0, "label=\(label)"] : [$0] }.joined(separator: "\r\n") + "\r\n"
        } else if let ico = Bundle.main.url(forResource: "usbboot", withExtension: "ico"), let d = try? Data(contentsOf: ico) {
            try d.write(to: URL(fileURLWithPath: root + "/usbboot.ico")); unlink(root + "/._usbboot.ico")
        }
        var out = Data([0xFF, 0xFE]); out.append(text.data(using: .utf16LittleEndian)!)
        try out.write(to: URL(fileURLWithPath: file)); unlink(root + "/._" + (file as NSString).lastPathComponent)
    }

    /// File trả lời cho bộ cài Windows. Chỉ gồm các khóa bỏ kiểm tra, mọi bước khác vẫn hỏi như thường.
    static func answerFile(bypass: Bool, local: Bool) -> String {
        func cmds(_ l: [String]) -> String {
            l.enumerated().map { "<RunSynchronousCommand wcm:action=\"add\"><Order>\($0 + 1)</Order><Path>\($1)</Path></RunSynchronousCommand>" }.joined(separator: "\n")
        }
        func comp(_ n: String, _ body: String) -> String {
            ["amd64", "arm64"].map { "<component name=\"\(n)\" processorArchitecture=\"\($0)\" language=\"neutral\" publicKeyToken=\"31bf3856ad364e35\" versionScope=\"nonSxS\">\n\(body)\n</component>" }.joined(separator: "\n")
        }
        var x = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<unattend xmlns=\"urn:schemas-microsoft-com:unattend\" xmlns:wcm=\"http://schemas.microsoft.com/WMIConfig/2002/State\">\n"
        if bypass {
            let keys = ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck", "BypassCPUCheck"]
            x += "<settings pass=\"windowsPE\">\n" + comp("Microsoft-Windows-Setup",
                "<UserData><ProductKey><Key /></ProductKey></UserData>\n<RunSynchronous>\n"
                + cmds(keys.map { "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v \($0) /t REG_DWORD /d 1 /f" }) + "\n</RunSynchronous>") + "\n</settings>\n"
        }
        if local {
            x += "<settings pass=\"specialize\">\n" + comp("Microsoft-Windows-Deployment", "<RunSynchronous>\n"
                + cmds(["reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f"]) + "\n</RunSynchronous>") + "\n</settings>\n"
        }
        return x + "</unattend>\n"
    }

    private func writeFiles(_ iso: ISOInfo, _ list: [Entry]) throws {
        if list.contains(where: \.needsSplit), !FileManager.default.isExecutableFile(atPath: Self.wimlib) {
            throw AppError("Thiếu công cụ wimlib trong app nên không chia được install.wim.")
        }
        // UEFI chỉ chắc chắn đọc được FAT32 nên phân vùng boot luôn dùng FAT32.
        let need = bootNeed(list)
        let root: String
        if let p = opt.target { root = try formatPart(p, .fat32, opt.label)! }
        else if opt.twoParts { root = try formatTwo(max(need, opt.bootSize ?? 0)) }
        else { root = try format(.fat32, opt.label)! }
        let part = bootPart

        let total = Double(max(list.reduce(0) { $0 + $1.size }, 1))
        let writeShare = verify ? 0.6 : 1.0
        var done: Int64 = 0
        for e in list {
            try token.check()
            let to = root + "/" + e.rel
            if e.isDir { try FileManager.default.createDirectory(atPath: to, withIntermediateDirectories: true); continue }
            if e.needsSplit {
                log("Chia \(e.rel) (\(gb(e.size))) thành các phần dưới 4 GB")
                let swm = String(to.dropLast(3)) + "swm"
                let base = done
                try runWimlib(["split", e.src, swm, "3800"]) { p in
                    self.tick((Double(base) + p * Double(e.size)) / total * writeShare, "Đang ghi install.wim (chia nhỏ)…")
                }
                done += e.size
            } else {
                try copy(e.src, to) { n in
                    done += Int64(n)
                    self.tick(Double(done) / total * writeShare, "Đang chép \(e.rel)")
                }
            }
        }
        tick(writeShare, "Đang ghi nốt dữ liệu xuống USB…", force: true)
        removeAppleDouble(root, list, list.first(where: \.needsSplit)?.rel)
        sync()
        log("Đã chép xong \(list.filter { !$0.isDir }.count) file")
        guard verify else { try finish(iso, root); return }

        // Tháo rồi gắn lại để đọc từ USB thật, không phải từ bộ nhớ đệm.
        try Shell.run(Disks.diskutil, ["unmount", part])
        try Shell.run(Disks.diskutil, ["mount", part])
        let root2 = try mountPoint(part)
        done = 0
        for e in list where !e.isDir {
            try token.check()
            if e.needsSplit {
                let stem = root2 + "/" + e.rel.dropLast(4)
                let base = done
                try runWimlib(["verify", stem + ".swm", "--ref=" + stem + "*.swm"]) { p in
                    self.tick(0.6 + (Double(base) + p * Double(e.size)) / total * 0.4, "Đang kiểm tra install.swm…")
                }
                done += e.size
            } else {
                try compare(e.src, root2 + "/" + e.rel, name: e.rel) { n in
                    done += Int64(n)
                    self.tick(0.6 + Double(done) / total * 0.4, "Đang kiểm tra \(e.rel)")
                }
            }
        }
        log("Kiểm tra xong: dữ liệu trên USB đúng với ISO")
        try finish(iso, root2)
    }

    /// Các file thêm vào sau cùng, để bước so sánh với ISO không bị ảnh hưởng.
    private func finish(_ iso: ISOInfo, _ root: String) throws {
        if iso.isSetup, !iso.hasAnswerFile, opt.win11Bypass || opt.localAccount {
            let p = root + "/autounattend.xml"
            try Self.answerFile(bypass: opt.win11Bypass, local: opt.localAccount).write(toFile: p, atomically: false, encoding: .utf8)
            unlink(root + "/._autounattend.xml")
            // Bộ cài chỉ dò thư mục gốc của ổ tháo rời; với SSD/HDD box nó đọc file trong sources.
            try Self.answerFile(bypass: opt.win11Bypass, local: opt.localAccount).write(toFile: root + "/sources/autounattend.xml", atomically: false, encoding: .utf8)
            unlink(root + "/sources/._autounattend.xml"); log("Đã thêm tùy chọn cài Windows (autounattend.xml)")
        }
        if opt.autorun { try writeAutorun(root) }
        sync()
    }

    /// macOS tự tạo file phụ "._tên" trên FAT32; bộ cài Windows không cần chúng nên xóa đi.
    /// FileManager giấu các file này khi liệt kê, nên phải xóa theo tên suy ra từ file đã chép.
    private func removeAppleDouble(_ root: String, _ list: [Entry], _ wim: String?) {
        var names = list.map { $0.rel }
        if let wim {
            let dir = (wim as NSString).deletingLastPathComponent
            for f in (try? FileManager.default.contentsOfDirectory(atPath: root + "/" + dir)) ?? []
                where f.lowercased().hasSuffix(".swm") { names.append(dir + "/" + f) }
        }
        let known = Set(names)
        for n in names {
            let p = n as NSString, d = p.deletingLastPathComponent
            let j = (d.isEmpty ? "" : d + "/") + "._" + p.lastPathComponent
            if !known.contains(j) { unlink(root + "/" + j) }
        }
    }

    private func mountPoint(_ part: String) throws -> String {
        for _ in 0..<20 {
            let i = try Shell.plist(Disks.diskutil, ["info", "-plist", part])
            if let m = i["MountPoint"] as? String, !m.isEmpty { return m }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw AppError("Đã format nhưng macOS không gắn được USB. Hãy rút ra cắm lại rồi thử lại.")
    }

    private func runWimlib(_ args: [String], onPercent: @escaping (Double) -> Void) throws {
        try Shell.run(Self.wimlib, args, token: token) { s in
            guard let r = s.range(of: #"\((\d+)%\)"#, options: [.regularExpression, .backwards]),
                  let v = Double(s[r].dropFirst().dropLast(2)) else { return }
            onPercent(v / 100)
        }
    }

    private static let chunk = 4 << 20
    private func buffer() -> UnsafeMutableRawPointer { .allocate(byteCount: Self.chunk, alignment: 4096) }
    private func errText() -> String { String(cString: strerror(errno)) }

    private func writeAll(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) throws {
        var o = 0
        while o < n {
            let w = write(fd, p + o, n - o)
            if w < 0 { if errno == EINTR { continue }; throw AppError("Lỗi khi ghi vào USB: \(errText())") }
            if w == 0 { throw AppError("USB không nhận thêm dữ liệu.") }
            o += w
        }
    }
    /// Đọc đủ n byte, chỉ trả về ít hơn khi hết file.
    private func readFull(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) throws -> Int {
        var o = 0
        while o < n {
            let r = read(fd, p + o, n - o)
            if r < 0 { if errno == EINTR { continue }; throw AppError("Lỗi khi đọc dữ liệu: \(errText())") }
            if r == 0 { break }
            o += r
        }
        return o
    }

    private func copy(_ a: String, _ b: String, step: (Int) -> Void) throws {
        let i = open(a, O_RDONLY); guard i >= 0 else { throw AppError("Không mở được \(a): \(errText())") }
        defer { close(i) }
        let o = open(b, O_WRONLY | O_CREAT | O_TRUNC, 0o644); guard o >= 0 else { throw AppError("Không tạo được \(b): \(errText())") }
        defer { close(o) }
        _ = fcntl(o, F_NOCACHE, 1)
        let buf = buffer(); defer { buf.deallocate() }
        while true {
            try token.check()
            let n = try readFull(i, buf, Self.chunk)
            if n == 0 { break }
            try writeAll(o, buf, n); step(n)
        }
        guard fsync(o) == 0 else { throw AppError("Lỗi khi ghi vào USB: \(errText())") }
    }

    private func compare(_ a: String, _ b: String, name: String, step: (Int) -> Void) throws {
        let i = open(a, O_RDONLY), o = open(b, O_RDONLY)
        defer { if i >= 0 { close(i) }; if o >= 0 { close(o) } }
        guard i >= 0, o >= 0 else { throw AppError("Không đọc lại được \(name): \(errText())") }
        _ = fcntl(o, F_NOCACHE, 1)
        let x = buffer(), y = buffer(); defer { x.deallocate(); y.deallocate() }
        while true {
            try token.check()
            let n = try readFull(i, x, Self.chunk), m = try readFull(o, y, Self.chunk)
            guard n == m, memcmp(x, y, n) == 0 else { throw AppError("File \(name) trên USB bị sai so với ISO. USB có thể đã hỏng.") }
            if n == 0 { break }
            step(n)
        }
    }

    // MARK: Ghi nguyên khối (Linux, .img)

    private func writeRaw(_ iso: ISOInfo) throws {
        let i = open(iso.url.path, O_RDONLY); guard i >= 0 else { throw AppError("Không mở được file ISO: \(errText())") }
        defer { close(i) }
        tick(0, "Đang chuẩn bị USB… macOS có thể hỏi mật khẩu", force: true)
        try guardTarget(); try token.check()
        try Shell.run(Disks.diskutil, ["unmountDisk", disk.id])
        let dev = "/dev/r" + disk.id
        var o = open(dev, O_RDWR)
        if o < 0 { o = try AuthOpen.open(dev) }
        defer { close(o) }
        let x = buffer(), y = buffer(); defer { x.deallocate(); y.deallocate() }
        let share = verify ? 0.6 : 1.0
        func pass(_ body: (Int) throws -> Void, _ from: Double, _ w: Double, _ s: String) throws {
            guard lseek(i, 0, SEEK_SET) == 0, lseek(o, 0, SEEK_SET) == 0 else { throw AppError("Không đọc được USB: \(errText())") }
            var done: Int64 = 0
            while true {
                try token.check()
                let n = try readFull(i, x, Self.chunk)
                if n == 0 { break }
                let padded = (n + 4095) / 4096 * 4096   // thiết bị thô chỉ nhận bội số của sector
                memset(x + n, 0, padded - n)
                try body(padded)
                done += Int64(n)
                tick(from + Double(done) / Double(iso.size) * w, "\(s) \(gb(done)) / \(gb(iso.size))")
            }
        }
        log("Ghi nguyên khối vào \(disk.id)")
        try pass({ try writeAll(o, x, $0) }, 0, share, "Đang ghi")
        _ = fsync(o)
        if verify {
            try pass({ n in
                guard try readFull(o, y, n) == n, memcmp(x, y, n) == 0 else {
                    throw AppError("Dữ liệu trên USB bị sai so với file gốc. USB có thể đã hỏng.")
                }
            }, 0.6, 0.4, "Đang kiểm tra")
            log("Kiểm tra xong: dữ liệu trên USB đúng với file gốc")
        }
    }
}

/// Mở thiết bị thô bằng /usr/libexec/authopen của Apple: macOS tự hỏi mật khẩu, app không thấy mật khẩu.
enum AuthOpen {
    static func open(_ path: String) throws -> Int32 {
        var sv: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw AppError("Không tạo được kênh cấp quyền.") }
        defer { close(sv[0]) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        p.arguments = ["-stdoutpipe", "-o", String(O_RDWR), path]
        p.standardOutput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: false)
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { close(sv[1]); throw error }
        close(sv[1])

        var byte: UInt8 = 0
        var fd: Int32 = -1
        let ctrl = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8); defer { ctrl.deallocate() }
        memset(ctrl, 0, 64)
        let got = withUnsafeMutablePointer(to: &byte) { bp -> Int in
            var iov = iovec(iov_base: bp, iov_len: 1)
            return withUnsafeMutablePointer(to: &iov) { ip in
                var m = msghdr(); m.msg_iov = ip; m.msg_iovlen = 1; m.msg_control = ctrl; m.msg_controllen = 64
                let r = recvmsg(sv[0], &m, 0)
                if r >= 0, m.msg_controllen >= 16 {   // cmsghdr 12 byte + 1 fd
                    let h = ctrl.load(as: cmsghdr.self)
                    if h.cmsg_level == SOL_SOCKET, h.cmsg_type == SCM_RIGHTS { fd = ctrl.load(fromByteOffset: 12, as: Int32.self) }
                }
                return r
            }
        }
        p.waitUntilExit()
        guard got >= 0, fd >= 0 else { throw AppError("Chưa được cấp quyền ghi USB (đã bấm Hủy hoặc sai mật khẩu).") }
        return fd
    }
}
