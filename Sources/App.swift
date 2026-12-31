import SwiftUI
import UniformTypeIdentifiers

enum WinOption: String, CaseIterable, Identifiable {
    case standard = "Cài đặt Windows tiêu chuẩn"
    case bypass = "Windows 11: bỏ kiểm tra TPM, Secure Boot, RAM, CPU"
    case bypassLocal = "Như trên + tạo tài khoản không cần mạng"
    var id: String { rawValue }
}

@MainActor
final class Model: ObservableObject {
    enum Outcome { case ok(String), failed(String), stopped }
    @Published var iso: ISOInfo?
    @Published var isoError: String?
    @Published var inspecting = false
    @Published var formatOnly = false { didSet { outcome = nil; if !formatOnly { opt.fs = .fat32 } } }
    @Published var allDisks: [Disk] = []
    @Published var selected: String? { didSet { if selected != oldValue { opt.target = nil; outcome = nil } } }
    @Published var base: ISOInfo?        // ISO lấy phần khởi động khi nguồn là .wim/.esd
    @Published var baseError: String?
    @Published var opt = Options()
    @Published var winOption = WinOption.standard
    @Published var checkBlocks = false
    @Published var passes = 1
    @Published var running = false
    @Published var hashing = false
    @Published var hashes: [(String, String)]?
    @Published var fraction = 0.0
    @Published var status = ""
    @Published var outcome: Outcome?
    @Published var logs: [String] = []
    @Published var began: Date?
    private var token = CancelToken()
    private var timer: Timer?
    private var scanning = false

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in Task { @MainActor in self.refresh() } }
    }
    var busy: Bool { running || hashing }
    var disks: [Disk] { allDisks }
    var twoParts: Bool { opt.twoParts && opt.target == nil && !formatOnly && !isRaw }
    var disk: Disk? { disks.first { $0.id == selected } }
    var isRaw: Bool { !formatOnly && iso?.mode == .raw }
    var canStart: Bool { disk != nil && !busy && !inspecting && (formatOnly || (iso != nil && (iso?.needsBase != true || base != nil))) }

    func log(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        logs.append("\(f.string(from: Date()))  \(s)")
    }

    func refresh() {
        guard !busy, !scanning else { return }
        scanning = true
        Task.detached {
            let d = Disks.usable()
            await MainActor.run {
                self.scanning = false
                guard !self.running else { return }
                // Ổ đang chọn bị đổi thì bỏ chọn; không bao giờ tự chọn thay người dùng.
                if let old = self.disk, !d.contains(where: { $0.sameDevice(as: old) }) { self.selected = nil }
                if self.allDisks != d {
                    self.allDisks = d
                    if let t = self.opt.target, self.disk?.parts.contains(t) != true { self.opt.target = nil }
                }
            }
        }
    }

    func pick() {
        let p = NSOpenPanel()
        p.allowedContentTypes = ["iso", "img", "wim", "esd"].compactMap { UTType(filenameExtension: $0) }
        p.message = "Chọn file ISO, IMG, WIM hoặc ESD"
        if p.runModal() == .OK, let u = p.url { load(u) }
    }

    func load(_ u: URL) {
        guard !busy, !inspecting else { return }
        formatOnly = false; iso = nil; hashes = nil; outcome = nil; winOption = .standard
        guard ["iso", "img", "wim", "esd"].contains(u.pathExtension.lowercased()) else { isoError = "Hãy chọn file .iso, .img, .wim hoặc .esd."; return }
        isoError = nil; inspecting = true
        Task.detached {
            let r = Result { try Inspector.inspect(u) }
            await MainActor.run {
                self.inspecting = false
                switch r {
                case .success(let i): self.iso = i; if i.mode == .raw { self.opt.target = nil }; self.opt.label = i.label; self.log("Đã đọc \(u.lastPathComponent): \(i.kind)")
                case .failure(let e): self.isoError = e.localizedDescription; self.log("LỖI: \(e.localizedDescription)")
                }
            }
        }
    }

    func pickBase() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "iso")!]
        p.message = "Chọn ISO cài Windows để lấy phần khởi động"
        guard p.runModal() == .OK, let u = p.url else { return }
        loadBase(u)
    }
    func loadBase(_ u: URL) {
        base = nil; baseError = nil; inspecting = true
        Task.detached {
            let r = Result { try Inspector.inspect(u) }
            await MainActor.run {
                self.inspecting = false
                switch r {
                case .success(let i) where i.isSetup && i.mode == .copyFiles: self.base = i
                case .success: self.baseError = "File này không phải ISO cài Windows."
                case .failure(let e): self.baseError = e.localizedDescription
                }
            }
        }
    }

    func hash() {
        guard let iso, !busy else { return }
        hashing = true; outcome = nil; fraction = 0; status = "Đang tính mã kiểm tra"; began = Date()
        let t = CancelToken(); token = t; let url = iso.url
        Thread.detachNewThread {
            var last = -1
            let r = Result { try checksums(url, token: t) { f in
                let p = Int(f * 100); if p != last { last = p; Task { @MainActor in self.fraction = f } }
            } }
            Task { @MainActor in
                self.hashing = false
                switch r {
                case .success(let h): self.hashes = h; h.forEach { self.log("\($0.0): \($0.1)") }
                case .failure(let e): self.outcome = e is Cancelled ? nil : .failed(e.localizedDescription)
                }
            }
        }
    }

    /// target là đúng ổ đã hiện trong hộp xác nhận.
    func start(_ target: Disk) {
        guard !busy, formatOnly || iso != nil else { return }
        let job = formatOnly ? nil : iso
        var o = opt; o.twoParts = twoParts
        if job?.mode == .raw { o.target = nil }
        let from = job?.needsBase == true ? base : nil
        o.badBlockPasses = checkBlocks ? passes : 0
        let win = job?.isSetup == true && job?.hasAnswerFile == false
        o.win11Bypass = win && winOption != .standard; o.localAccount = win && winOption == .bypassLocal
        running = true; outcome = nil; fraction = 0; status = "Đang chuẩn bị…"; began = Date()
        log("Bắt đầu ghi vào \(o.target?.title ?? target.title)")
        let t = CancelToken(); token = t
        Thread.detachNewThread {
            let w = Writer(iso: job, base: from, disk: target, opt: o, token: t,
                           progress: { f, s in Task { @MainActor in if self.running { self.fraction = f; self.status = s } } },
                           log: { s in Task { @MainActor in self.log(s) } })
            let r = Result { try w.run() }
            Task { @MainActor in
                self.running = false
                switch r {
                case .success:
                    self.log("Hoàn tất")
                    self.outcome = .ok((w.note.map { $0 + " " } ?? "") + (o.target != nil ? "Hãy Eject ổ trong Finder trước khi rút. " : "") + (job == nil ? "Đã format xong."
                                       : "Cắm ổ vào PC, mở menu khởi động và chọn ổ này" + (job?.mode == .copyFiles ? " (mục có chữ UEFI)." : ".")))
                case .failure(let e):
                    if e is Cancelled || t.isCancelled { self.outcome = .stopped; self.log("Đã dừng") }
                    else { self.outcome = .failed(e.localizedDescription); self.log("LỖI: \(e.localizedDescription)") }
                }
                self.refresh()
            }
        }
    }
    func cancel() { status = "Đang dừng…"; token.cancel() }
}

// MARK: - Giao diện

enum Theme {
    static let a = Color(red: 0.12, green: 0.62, blue: 0.70)   // xanh ngọc
    static let b = Color(red: 0.30, green: 0.40, blue: 0.86)   // xanh chàm
    static let grad = LinearGradient(colors: [a, b], startPoint: .leading, endPoint: .trailing)
    static let ok = LinearGradient(colors: [Color(red: 0.10, green: 0.62, blue: 0.42), Color(red: 0.16, green: 0.70, blue: 0.52)], startPoint: .leading, endPoint: .trailing)
    static let bad = LinearGradient(colors: [Color(red: 0.80, green: 0.26, blue: 0.26), Color(red: 0.88, green: 0.40, blue: 0.34)], startPoint: .leading, endPoint: .trailing)
}

struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 600
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct MainButton: ButtonStyle {
    var filled: Bool
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .semibold)).frame(width: 118, height: 32)
            .foregroundStyle(filled ? Color.white : Color.primary)
            .background(RoundedRectangle(cornerRadius: 8).fill(filled ? AnyShapeStyle(Theme.grad) : AnyShapeStyle(Color.primary.opacity(0.08))))
            .opacity(enabled ? (c.isPressed ? 0.75 : 1) : 0.4)
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model
    @State private var confirm = false
    @State private var pending: Disk?
    @State var showDrive = false
    @State var showFormat = false
    @State private var typed = ""
    @State private var optionsHeight: CGFloat = 600
    @State private var showLog = false
    @State private var showInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ScrollView { VStack(alignment: .leading, spacing: 10) {
                header("Thuộc tính ổ đĩa", "externaldrive.fill")
                device
                region
                boot
                if !m.formatOnly, m.iso?.needsBase == true { baseRow }
                imageOption
                HStack(alignment: .top, spacing: 16) {
                    field("Định dạng phân vùng") {
                        if m.isRaw { fixed("Theo file ảnh") }
                        else if m.opt.target != nil { fixed("Giữ nguyên của ổ") }
                        else { picker($m.opt.scheme) { ForEach(Scheme.allCases, id: \.self) { Text($0.rawValue).tag($0) } } }
                    }
                    field("Hệ thống áp dụng") { fixed(m.formatOnly ? "Chỉ lưu dữ liệu" : m.isRaw ? "Theo file ảnh" : "UEFI (không CSM)") }
                }
                if !m.formatOnly, !m.isRaw, m.opt.target == nil { partitions }
                fold($showDrive, "Hiện thuộc tính nâng cao ổ đĩa", "Ẩn thuộc tính nâng cao ổ đĩa")
                if showDrive {
                    Toggle("Đọc lại và so với ISO sau khi ghi", isOn: $m.opt.verify).disabled(m.formatOnly)
                }

                header("Tùy chọn định dạng", "slider.horizontal.3")
                field("Nhãn ổ đĩa") {
                    TextField("", text: $m.opt.label).textFieldStyle(.roundedBorder).disabled(m.isRaw)
                }
                HStack(alignment: .top, spacing: 16) {
                    field("Hệ thống tập tin") {
                        if m.formatOnly { picker($m.opt.fs) { ForEach(FileSystem.allCases, id: \.self) { Text($0.rawValue).tag($0) } } }
                        else { fixed(m.isRaw ? "Theo file ảnh" : "FAT32 (bắt buộc để boot UEFI)") }
                    }
                    field("Kích thước liên cung") { fixed(m.isRaw ? "Theo file ảnh" : "Mặc định theo dung lượng") }
                }
                if m.formatOnly, m.opt.fs == .ntfs { ntfsNote }
                fold($showFormat, "Hiện tùy chọn định dạng nâng cao", "Ẩn tùy chọn định dạng nâng cao")
                if showFormat {
                    Toggle("Định dạng nhanh (tắt: ghi đè số 0 lên toàn bộ ổ)", isOn: $m.opt.quick).disabled(m.opt.target != nil)
                    Toggle("Tạo nhãn mở rộng và biểu tượng", isOn: $m.opt.autorun).disabled(m.isRaw)
                    HStack {
                        Toggle("Kiểm tra khối hỏng và USB giả dung lượng", isOn: $m.checkBlocks).disabled(m.opt.target != nil)
                        Spacer()
                        Picker("", selection: $m.passes) { ForEach([1, 2, 4], id: \.self) { Text("Qua \($0) lần").tag($0) } }
                            .labelsHidden().frame(width: 120).disabled(!m.checkBlocks)
                    }
                }
            }.disabled(m.busy).padding(.trailing, 2)
                .background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            }
            .onPreferenceChange(HeightKey.self) { optionsHeight = $0 }
            .frame(height: min(optionsHeight, max(320, (NSScreen.main?.visibleFrame.height ?? 800) - 250)))

            header("Trạng thái", "waveform.path.ecg")
            statusBar
            if let t = detail { Text(t.0).font(.callout).foregroundStyle(t.1).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }

            HStack(spacing: 14) {
                icon("info.circle", "Giới thiệu") { showInfo = true }
                icon("number.circle", "Tính MD5, SHA-1, SHA-256 của ISO") { m.hash() }.disabled(m.iso == nil || m.busy)
                icon("arrow.clockwise.circle", "Tìm lại ổ") { m.refresh() }.disabled(m.busy)
                icon("list.bullet.rectangle", "Nhật ký") { showLog = true }
                Spacer()
                if m.busy { Button("DỪNG") { m.cancel() }.buttonStyle(MainButton(filled: false)) }
                else {
                    Button("BẮT ĐẦU") { typed = ""; pending = m.disk; confirm = pending != nil }.buttonStyle(MainButton(filled: true)).disabled(!m.canStart)
                    Button("ĐÓNG") { NSApp.terminate(nil) }.buttonStyle(MainButton(filled: false))
                }
            }.padding(.top, 4)
            Divider()
            HStack {
                Circle().fill(m.disks.isEmpty ? Color.orange : Color.green).frame(width: 7, height: 7)
                Text("Phát hiện \(m.disks.count) thiết bị")
                Spacer()
                if m.busy, let b = m.began { Text(b, style: .timer).monospacedDigit() }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .toggleStyle(.checkbox).tint(Theme.a)
        .padding(.horizontal, 22).padding(.vertical, 14).frame(width: 540)
        .background(LinearGradient(colors: [Theme.a.opacity(0.10), Theme.b.opacity(0.05), .clear], startPoint: .topLeading, endPoint: .bottomTrailing))
        .onDrop(of: [.fileURL], isTargeted: nil) { ps in
            _ = ps.first?.loadObject(ofClass: URL.self) { u, _ in if let u { Task { @MainActor in m.load(u) } } }
            return true
        }
        .alert(m.opt.target != nil ? "Xóa phân vùng này?" : "Xóa sạch toàn bộ ổ này?", isPresented: $confirm, presenting: pending) { d in
            // Xóa cả một SSD/HDD thì phải gõ xác nhận, vì thường có nhiều dữ liệu.
            if mustType(d) { TextField("Gõ XOA", text: $typed) }
            Button(m.formatOnly ? "Xóa và format" : "Xóa và ghi", role: .destructive) {
                if mustType(d), typed.trimmingCharacters(in: .whitespaces).uppercased() != "XOA" { m.outcome = .failed("Chưa ghi gì cả: bạn chưa gõ đúng chữ XOA để xác nhận xóa ổ cứng.") }
                else { m.start(d) }
            }
            Button("Hủy", role: .cancel) {}
        } message: { d in Text(warning(d)) }
        .sheet(isPresented: $showLog) { logSheet }
        .sheet(isPresented: $showInfo) { infoSheet }
        .sheet(isPresented: Binding(get: { m.hashes != nil }, set: { if !$0 { m.hashes = nil } })) { hashSheet }
    }

    func mustType(_ d: Disk) -> Bool { !d.removable && m.opt.target == nil }
    func warning(_ d: Disk) -> String {
        if let p = m.opt.target { return "\(p.title)\ntrên ổ \(d.name)\n\nMọi dữ liệu trong phân vùng này sẽ mất. Các phân vùng khác giữ nguyên." }
        let names = d.parts.filter { !$0.name.isEmpty && $0.content != "EFI" }.map { "• \($0.name) (\(gb($0.size)))" }
        return "\(d.name) · \(gb(d.size)) · \(d.id)\n\nSẽ mất hết dữ liệu và không lấy lại được:\n" + (names.isEmpty ? "• toàn bộ ổ" : names.joined(separator: "\n"))
            + (mustType(d) ? "\n\nĐây là SSD/HDD, không phải USB thường. Gõ XOA để xác nhận." : "")
    }

    // MARK: Các dòng

    var region: some View {
        field("Vùng cần ghi") {
            if m.isRaw { fixed("Toàn bộ ổ (bắt buộc với file ảnh này)") }
            else {
                picker($m.opt.target) {
                    Text("Toàn bộ ổ (xóa sạch mọi phân vùng)").tag(Part?.none)
                    ForEach((m.disk?.parts ?? []).filter(\.usable)) { Text("Chỉ phân vùng \($0.title)").tag(Part?.some($0)) }
                }.disabled(m.disk == nil)
            }
        }
    }
    var baseRow: some View {
        field("ISO để lấy phần khởi động") {
            HStack {
                fixed(m.base?.url.lastPathComponent ?? "Chọn một ISO cài Windows bất kỳ, nên cùng đời")
                Button { m.pickBase() } label: { Text("CHỌN").fontWeight(.medium).frame(width: 70) }
            }
            if let e = m.baseError { Text(e).font(.caption).foregroundStyle(.red) }
        }
    }
    var bootSizes: [Int64] {
        let all: [Int64] = [8_000_000_000, 16_000_000_000, 32_000_000_000]
        let most: Int64 = (m.disk?.size ?? 64_000_000_000) - 1_000_000_000
        return all.filter { $0 < most }
    }
    @ViewBuilder var partitions: some View {
        Toggle("Tạo 2 phân vùng: boot vừa đủ + phần còn lại để chứa dữ liệu", isOn: $m.opt.twoParts)
        if m.opt.twoParts {
            HStack(alignment: .top, spacing: 12) {
                field("Cỡ phân vùng boot") {
                    picker($m.opt.bootSize) {
                        Text("Vừa đủ (tự tính)").tag(Int64?.none)
                        ForEach(bootSizes, id: \.self) { (n: Int64) in Text("Ít nhất \(gb(n))").tag(Int64?.some(n)) }
                    }
                }
                field("Phân vùng dữ liệu") {
                    picker($m.opt.dataFS) { Text("exFAT").tag(FileSystem.exfat); Text("NTFS").tag(FileSystem.ntfs) }
                }
                field("Tên dữ liệu") { TextField("DATA", text: $m.opt.dataLabel).textFieldStyle(.roundedBorder) }
            }
            if m.opt.dataFS == .ntfs { ntfsNote }
        }
    }
    var ntfsNote: some View {
        Text("NTFS: macOS sẽ hỏi mật khẩu khi tạo. Trên Mac chỉ đọc được, trên Windows đọc ghi bình thường.").font(.caption).foregroundStyle(.secondary)
    }

    var device: some View {
        field("Thiết bị") {
            picker($m.selected) {
                Text(m.disks.isEmpty ? "Chưa thấy ổ nào, hãy cắm USB hoặc SSD/HDD box" : "Chọn USB hoặc SSD/HDD").tag(String?.none)
                ForEach(m.disks) { Text($0.title).tag(String?.some($0.id)) }
            }
        }
    }
    var boot: some View {
        field("Phương thức khởi động") {
            HStack {
                picker($m.formatOnly) {
                    Text(m.iso?.url.lastPathComponent ?? (m.inspecting ? "Đang đọc file…" : "ISO, IMG, WIM, ESD: bấm CHỌN hoặc kéo thả")).tag(false)
                    Text("Chỉ format, không khởi động").tag(true)
                }
                if m.iso != nil, !m.formatOnly { Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(Theme.a) }
                Button { m.pick() } label: { Text("CHỌN").fontWeight(.medium).frame(width: 70) }
            }
            if !m.formatOnly {
                if let e = m.isoError { Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                else if let i = m.iso { Text(describe(i)).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    @ViewBuilder var imageOption: some View {
        field("Tùy chọn file ảnh") {
            if !m.formatOnly, let i = m.iso, i.isSetup, !i.hasAnswerFile {
                picker($m.winOption) { ForEach(WinOption.allCases) { Text($0.rawValue).tag($0) } }
            } else {
                fixed(m.formatOnly ? "Không dùng file ảnh" : m.iso == nil ? "Chọn file ISO trước"
                      : m.isRaw ? "Ghi nguyên khối (chế độ DD)" : m.iso!.isSetup ? "ISO đã có sẵn tùy chọn cài riêng" : "Chép file (chế độ ISO)")
            }
        }
    }

    var statusBar: some View {
        let (text, fill, frac): (String, LinearGradient, Double) = {
            if m.busy { return ("\(m.status)  \(Int(m.fraction * 100))%", Theme.grad, m.fraction) }
            switch m.outcome {
            case .ok: return ("HOÀN TẤT", Theme.ok, 1)
            case .failed: return ("CÓ LỖI", Theme.bad, 1)
            case .stopped: return ("ĐÃ DỪNG", Theme.bad, 1)
            case nil: return m.canStart ? ("SẴN SÀNG", Theme.ok, 1) : (m.inspecting ? "ĐANG ĐỌC FILE" : m.disk == nil ? "HÃY CHỌN Ổ" : m.iso == nil ? "HÃY CHỌN FILE NGUỒN" : "HÃY CHỌN ISO KHỞI ĐỘNG", Theme.grad, 0)
            }
        }()
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.10))
            GeometryReader { g in Rectangle().fill(fill).frame(width: g.size.width * frac) }
            Text(text).font(.system(size: 12, weight: .semibold)).monospacedDigit().lineLimit(1).truncationMode(.middle)
                .foregroundStyle(frac > 0.5 ? Color.white : Color.primary)
                .padding(.horizontal, 10).frame(maxWidth: .infinity)
        }.frame(height: 30).clipShape(RoundedRectangle(cornerRadius: 7))
    }
    var detail: (String, Color)? {
        guard !m.busy else { return nil }
        switch m.outcome {
        case .ok(let t): return (t, .secondary)
        case .failed(let t): return (t, .red)
        case .stopped: return ("Ổ có thể đang ghi dở, chưa dùng được.", .secondary)
        case nil: return nil
        }
    }
    func describe(_ i: ISOInfo) -> String {
        "\(i.winName.map { $0 + " · " } ?? "")\(i.kind) · \(gb(i.size))" + (i.bigImage ? " · tự chia nhỏ" : "")
    }

    // MARK: Mảnh ghép

    func header(_ t: String, _ sym: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: sym).foregroundStyle(Theme.grad).font(.system(size: 15, weight: .semibold))
            Text(t).font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.grad).fixedSize()
            Capsule().fill(Theme.grad).frame(height: 2).opacity(0.55)
        }.padding(.top, 4)
    }
    func field<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(t).font(.system(size: 12)).foregroundStyle(.secondary); c() }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    func picker<V: Hashable, C: View>(_ b: Binding<V>, @ViewBuilder _ c: () -> C) -> some View {
        Picker("", selection: b, content: c).labelsHidden().frame(maxWidth: .infinity)
    }
    func fixed(_ t: String) -> some View {
        Text(t).lineLimit(1).foregroundStyle(.secondary).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.05)))
    }
    func fold(_ b: Binding<Bool>, _ show: String, _ hide: String) -> some View {
        Button { b.wrappedValue.toggle() } label: {
            Label(b.wrappedValue ? hide : show, systemImage: b.wrappedValue ? "chevron.up" : "chevron.down").contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Theme.b)
    }
    func icon(_ s: String, _ help: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: s).font(.system(size: 20)).foregroundStyle(Theme.a) }.buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
    func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }

    var logSheet: some View {
        VStack(alignment: .leading) {
            Text("Nhật ký").font(.headline)
            ScrollView { Text(m.logs.isEmpty ? "Chưa có gì." : m.logs.joined(separator: "\n")).font(.caption.monospaced())
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            HStack { Button("Sao chép") { copy(m.logs.joined(separator: "\n")) }; Spacer(); Button("Đóng") { showLog = false }.keyboardShortcut(.defaultAction) }
        }.padding(16).frame(width: 500, height: 320)
    }
    var hashSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mã kiểm tra").font(.headline)
            Text(m.iso?.url.lastPathComponent ?? "").font(.caption).foregroundStyle(.secondary)
            ForEach(m.hashes ?? [], id: \.0) { h in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(h.0).bold(); Button("Sao chép") { copy(h.1) }.controlSize(.small) }
                    Text(h.1).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            HStack { Spacer(); Button("Đóng") { m.hashes = nil }.keyboardShortcut(.defaultAction) }
        }.padding(16).frame(width: 500)
    }
    var infoSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tạo USB Boot 3.2").font(.title3.bold()).foregroundStyle(Theme.grad)
            Text("Tạo USB khởi động cho PC ngay trên Mac.\n\n• Bộ cài Windows 10/11 và WinPE: khởi động UEFI.\n• File .wim, .esd của Windows: làm thành bộ cài.\n• ISO Linux và file .img: ghi nguyên khối.\n• Chưa hỗ trợ khởi động BIOS/Legacy cho ISO Windows.\n\nKèm wimlib-imagex 1.14.5 (GPLv3+, wimlib.net).")
                .fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Đóng") { showInfo = false }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 420)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: Model?
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        guard model?.busy == true else { return .terminateNow }
        let a = NSAlert(); a.messageText = "Đang làm việc"
        a.informativeText = "Hãy bấm Dừng hoặc đợi xong rồi mới thoát."; a.runModal()
        return .terminateCancel
    }
}

struct USBBootApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()
    var body: some Scene {
        Window("Tạo USB Boot", id: "main") {
            ContentView().environmentObject(model).onAppear { delegate.model = model }
        }.windowResizability(.contentSize)
    }
}
