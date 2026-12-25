import SwiftUI
import GameController
import UniformTypeIdentifiers

private let bg = Color(red: 0.035, green: 0.02, blue: 0.09)
private let panel = Color(red: 0.08, green: 0.06, blue: 0.17)
private let cyan = Color(red: 0.0, green: 0.95, blue: 1.0)
private let pink = Color(red: 1.0, green: 0.16, blue: 0.66)

/// Ô vát góc trên-trái và dưới-phải
struct CutShape: Shape {
    func path(in r: CGRect) -> Path {
        let c: CGFloat = 12
        var p = Path()
        p.addLines([CGPoint(x: c, y: 0), CGPoint(x: r.maxX, y: 0), CGPoint(x: r.maxX, y: r.maxY - c),
                    CGPoint(x: r.maxX - c, y: r.maxY), CGPoint(x: 0, y: r.maxY), CGPoint(x: 0, y: c)])
        p.closeSubpath()
        return p
    }
}

extension View {
    func box(_ color: Color, glow: Bool) -> some View {
        padding(12).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(CutShape().fill(panel))
            .overlay(CutShape().stroke(color.opacity(glow ? 1 : 0.45), lineWidth: glow ? 2 : 1))
            .shadow(color: glow ? color.opacity(0.7) : .clear, radius: 7)
    }
    func plainRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
    }
    func neon(_ color: Color, glow: Bool = false) -> some View { box(color, glow: glow).plainRow() }
}

/// Khung nằm trong nút nên bấm chỗ nào trong ô cũng nhận
struct NeonButton: ButtonStyle {
    let color: Color
    let glow: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.box(color, glow: glow)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

@main struct GiaiNenApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

/// Một dòng bấm được: dùng chung cho cảm ứng và tay cầm
struct Row { let title: String; var sub = ""; var icon = ""; let action: () -> Void }

@MainActor final class Model: ObservableObject {
    @Published var roots: [URL] = []
    @Published var dir: URL?
    @Published var found: [URL]?
    @Published var file: URL?
    @Published var items: [Item]?
    @Published var needPassword = false
    @Published var password = ""
    @Published var progress: Double?
    @Published var current = ""
    @Published var message = ""
    @Published var focus = 0
    @Published var picking = false
    @Published var deleteAfter = UserDefaults.standard.object(forKey: "xoa_sau") as? Bool ?? true {
        didSet { UserDefaults.standard.set(deleteAfter, forKey: "xoa_sau") }
    }
    @Published var subfolder = UserDefaults.standard.object(forKey: "thu_muc_rieng") as? Bool ?? true {
        didSet { UserDefaults.standard.set(subfolder, forKey: "thu_muc_rieng") }
    }
    @Published var freeing = UserDefaults.standard.bool(forKey: "ghep_xoa") {
        didSet { UserDefaults.standard.set(freeing, forKey: "ghep_xoa") }
    }
    private var pack: Pack?
    private var control: Control?
    private var request = UUID()
    let home = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    init() {
        roots = [home]
        // Có file bên trong thì thư mục app chắc chắn hiện trong Tệp
        try? "Chép file nén vào thư mục này rồi mở app Giải nén.".write(
            to: home.appendingPathComponent("Huong dan.txt"), atomically: true, encoding: .utf8)
        for d in UserDefaults.standard.array(forKey: "folders") as? [Data] ?? [] {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: d, bookmarkDataIsStale: &stale) { add(u) }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            let pad = (n.object as? GCController)?.extendedGamepad
            func on(_ b: GCControllerButtonInput?, _ act: @escaping @MainActor (Model) -> Void) {
                b?.pressedChangedHandler = { _, _, down in
                    if down { Task { @MainActor in if let self { act(self) } } }
                }
            }
            on(pad?.dpad.up) { $0.focus = max(0, $0.focus - 1) }
            on(pad?.dpad.down) { $0.focus = max(0, min($0.rows.count - 1, $0.focus + 1)) }
            on(pad?.buttonA) { m in if m.rows.indices.contains(m.focus) { m.rows[m.focus].action() } }
            on(pad?.buttonB) { $0.back() }
        }
    }

    func add(_ u: URL) {
        _ = u.startAccessingSecurityScopedResource()
        if !roots.contains(where: { $0.path == u.path }) { roots.append(u) }
        save()
    }
    func remove(_ u: URL) { roots.removeAll { $0 == u }; save(); focus = 0 }
    private func save() {
        UserDefaults.standard.set(roots.dropFirst().compactMap { try? $0.bookmarkData() }, forKey: "folders")
    }

    private func inside(_ u: URL) -> Bool {
        roots.contains { u.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    func go(_ d: URL?) { dir = d; focus = 0 }

    func back() {
        if progress != nil { control?.cancel(); return }
        focus = 0
        if file != nil { close() }
        else if found != nil { found = nil }
        else if let d = dir { dir = roots.contains(d) ? nil : d.deletingLastPathComponent() }
    }

    func close() { file = nil; pack = nil; items = nil; needPassword = false; password = ""; request = UUID() }

    func scan() {
        focus = 0
        var all: [URL] = []
        for r in roots {
            let e = FileManager.default.enumerator(at: r, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
            all += (e?.allObjects as? [URL] ?? []).filter(isArchive)
        }
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        found = all.sorted { date($0) > date($1) }
    }

    func open(_ u: URL) {
        guard progress == nil else { return }
        close(); file = u; message = ""; focus = 0
        load()
    }

    func load() {
        guard let u = file else { return }
        let pw = password.isEmpty ? nil : password, old = pack, id = UUID()
        request = id
        items = nil; needPassword = false
        Task {
            do {
                let (p, list) = try await Task.detached { () -> (Pack, [Item]) in
                    _ = u.startAccessingSecurityScopedResource()
                    let p = try old ?? Pack(u)
                    return (p, try p.list(pw))
                }.value
                guard id == request else { return }
                pack = p; items = list
            } catch ExtractError.password {
                guard id == request else { return }
                needPassword = true
                if pw != nil { message = "Sai mật khẩu, nhập lại" }
            } catch {
                guard id == request else { return }
                message = "Không mở được file: \(error.localizedDescription)"; close()
            }
        }
    }

    func start() {
        guard let p = pack, progress == nil else { return }
        let c = Control()
        c.onReport = { [weak self] f, name in
            Task { @MainActor in
                if self?.progress != nil { self?.progress = min(f, 1); if !name.isEmpty { self?.current = name } }
            }
        }
        control = c; progress = 0; current = ""; message = ""; focus = 0
        UIApplication.shared.isIdleTimerDisabled = true
        let allowed = inside(p.file)
        let parent = allowed ? p.file.deletingLastPathComponent() : home
        let pw = password.isEmpty ? nil : password, sub = subfolder || !allowed, plain = isPlainSplit(p.file), free = plain && freeing && allowed
        let remove = !plain && deleteAfter && allowed
        Task {
            do {
                let (dest, count) = try await Task.detached {
                    try p.extract(into: parent, subfolder: sub, password: pw, control: c, freeing: free)
                }.value
                message = "Đã giải nén \(count) file vào \(dest.lastPathComponent)."
                if remove {
                    let n = p.parts.filter { (try? FileManager.default.removeItem(at: $0)) != nil }.count
                    message += n == p.parts.count ? " Đã xóa \(n) file nén." : " Chưa xóa được file nén."
                }
                progress = nil; close(); found = nil; go(dest)
            } catch {
                progress = nil
                message = error.localizedDescription + (free ? ". Tiến độ đã lưu, bấm file .001 để ghép tiếp." : ". File nén vẫn giữ nguyên.")
                if case ExtractError.password = error { needPassword = true; items = nil }
            }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    var rows: [Row] {
        if progress != nil { return [Row(title: "Hủy", icon: "xmark", action: { self.control?.cancel() })] }
        let back = Row(title: "Quay lại", icon: "arrow.uturn.left", action: { self.back() })
        if let file {
            if needPassword { return [Row(title: "Mở", icon: "lock.open", action: { self.load() }), back] }
            if items == nil { return [back] }
            let name = file.deletingLastPathComponent().lastPathComponent
            let delete = Row(title: "Xóa file nén sau khi xong: \(deleteAfter ? "BẬT" : "TẮT")", icon: "trash", action: { self.deleteAfter.toggle() })
            if isPlainSplit(file) {
                let merge = Row(title: "Ghép tới đâu xóa tới đó: \(freeing ? "BẬT" : "TẮT")", sub: "Tiết kiệm chỗ, các phần bị xóa dần", icon: "trash", action: { self.freeing.toggle() })
                return [merge, Row(title: "Ghép file", icon: "arrow.down.doc", action: { self.start() }), back]
            }
            return [
                Row(title: "Giải nén vào thư mục riêng: \(subfolder ? "BẬT" : "TẮT")",
                    sub: subfolder ? "→ \(name)/\(baseName(file))/" : "→ thẳng vào \(name)/", icon: "folder", action: { self.subfolder.toggle() }),
                delete,
                Row(title: "Giải nén", icon: "arrow.down.doc", action: { self.start() }), back]
        }
        func archive(_ u: URL, _ where_: String = "") -> Row {
            let size = UInt64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            return Row(title: u.lastPathComponent, sub: fmt(size) + where_, icon: "doc.zipper", action: { self.open(u) })
        }
        if let found { return [back] + found.map { archive($0, "  •  " + $0.deletingLastPathComponent().lastPathComponent) } }
        if let dir {
            let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            func isDir(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            let sorted = all.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            return [Row(title: ".. (lên trên)", icon: "arrow.up", action: { self.back() })]
                + sorted.filter(isDir).map { d in Row(title: d.lastPathComponent, sub: "Thư mục", icon: "folder", action: { self.go(d) }) }
                + sorted.filter { !isDir($0) && isArchive($0) }.map { archive($0) }
        }
        return [Row(title: "Tìm file nén trong máy", sub: "Quét các thư mục đã thêm", icon: "magnifyingglass", action: { self.scan() }),
                Row(title: "Thêm thư mục", sub: "Tải về, thẻ nhớ, USB…", icon: "plus", action: { self.picking = true })]
            + roots.map { r in Row(title: r == home ? "Bộ nhớ của app" : r.lastPathComponent, icon: "externaldrive", action: { self.go(r) }) }
    }
}

struct ContentView: View {
    @StateObject private var m = Model()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("// GIẢI NÉN").font(.system(.title2, design: .monospaced).weight(.black))
                    .foregroundStyle(cyan).shadow(color: pink, radius: 0, x: 2, y: 2)
                Text(m.file?.lastPathComponent ?? m.dir?.lastPathComponent ?? "CHỌN BỘ NHỚ")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(pink).lineLimit(1)
                Rectangle().fill(LinearGradient(colors: [cyan, pink, .clear], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 2)
            }.padding(.horizontal, 14).padding(.top, 8)
            List {
                if !m.message.isEmpty { Text(m.message).neon(pink) }
                if let p = m.progress {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ĐANG XỬ LÝ \(Int(p * 100))%").bold().foregroundStyle(cyan)
                        ProgressView(value: p).tint(pink).shadow(color: pink, radius: 6)
                        Text(m.current).font(.caption).lineLimit(1)
                    }.neon(cyan, glow: true)
                } else if m.file != nil {
                    if m.needPassword {
                        SecureField("Mật khẩu", text: $m.password).onSubmit { m.load() }.neon(pink, glow: true)
                    } else if let list = m.items {
                        let files = list.filter { !$0.isDir }
                        Text("\(files.count) file  •  \(fmt(files.reduce(0) { $0 + $1.size }))")
                            .foregroundStyle(cyan).neon(cyan)
                    } else { ProgressView("Đang đọc file…").neon(cyan) }
                }
                ForEach(Array(m.rows.enumerated()), id: \.offset) { i, row in
                    Button(action: row.action) {
                        HStack(spacing: 12) {
                            Image(systemName: row.icon).foregroundStyle(i == m.focus ? pink : cyan).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).foregroundStyle(.white)
                                if !row.sub.isEmpty { Text(row.sub).font(.caption).foregroundStyle(cyan.opacity(0.6)) }
                            }
                        }
                    }
                    .buttonStyle(NeonButton(color: i == m.focus ? pink : cyan, glow: i == m.focus))
                    .plainRow()
                    .contextMenu {
                        if m.dir == nil && m.file == nil && m.found == nil && i > 2, m.roots.indices.contains(i - 2) {
                            Button("Bỏ khỏi danh sách", role: .destructive) { m.remove(m.roots[i - 2]) }
                        }
                    }
                }
                if m.progress == nil, !m.needPassword, let list = m.items {
                    Section("> NỘI DUNG") {
                        ForEach(Array(list.prefix(500).enumerated()), id: \.offset) { _, e in
                            HStack {
                                Text(e.path).lineLimit(1)
                                Spacer()
                                if !e.isDir { Text(fmt(e.size)).foregroundStyle(cyan) }
                            }.font(.caption).listRowBackground(panel)
                        }
                        if list.count > 500 { Text("… và \(list.count - 500) mục nữa").font(.caption) }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .fontDesign(.monospaced)
        .background(bg.ignoresSafeArea())
        .tint(cyan)
        .fileImporter(isPresented: $m.picking, allowedContentTypes: [.folder]) { r in
            if case .success(let u) = r { m.add(u) }
        }
        .onOpenURL { m.open($0) }
    }
}
