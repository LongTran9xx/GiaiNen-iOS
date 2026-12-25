import SwiftUI
import GameController
import UniformTypeIdentifiers

@main struct GiaiNenApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

@MainActor final class Model: ObservableObject {
    @Published var folder: URL?
    @Published var files: [URL] = []
    @Published var selected = 0
    @Published var target: URL?
    @Published var password = ""
    @Published var message = ""
    @Published var busy = false
    @AppStorage("xoa_sau") var deleteAfter = false

    init() {
        var stale = false
        if let data = UserDefaults.standard.data(forKey: "folder"),
           let u = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) { use(u) }
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            let pad = (n.object as? GCController)?.extendedGamepad
            func on(_ b: GCControllerButtonInput?, _ act: @escaping @MainActor (Model) -> Void) {
                b?.pressedChangedHandler = { _, _, down in
                    if down { Task { @MainActor in if let self { act(self) } } }
                }
            }
            on(pad?.dpad.up) { $0.selected = max(0, $0.selected - 1) }
            on(pad?.dpad.down) { $0.selected = max(0, min($0.files.count - 1, $0.selected + 1)) }
            on(pad?.buttonA) { m in
                if m.target != nil { m.run() } else if m.files.indices.contains(m.selected) { m.target = m.files[m.selected] }
            }
            on(pad?.buttonB) { m in if !m.busy { m.target = nil } }
        }
    }

    func use(_ u: URL) {
        folder?.stopAccessingSecurityScopedResource()
        _ = u.startAccessingSecurityScopedResource()
        folder = u
        if let d = try? u.bookmarkData() { UserDefaults.standard.set(d, forKey: "folder") }
        scan()
    }

    func scan() {
        guard let folder else { return }
        let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        files = (all?.allObjects as? [URL] ?? []).filter(isArchive)
        selected = 0
    }

    func run() {
        guard let file = target, !busy else { return }
        busy = true
        message = "Đang giải nén \(file.lastPathComponent)…"
        UIApplication.shared.isIdleTimerDisabled = true
        // File mở từ ngoài thư mục đã chọn: giải nén vào Documents của app
        let inside = folder.map { file.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") } ?? false
        let parent = inside ? file.deletingLastPathComponent()
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var dest = parent.appendingPathComponent(baseName(file))
        var i = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = parent.appendingPathComponent("\(baseName(file)) (\(i))"); i += 1
        }
        let pw = password, remove = deleteAfter && inside
        Task {
            do {
                try await Task.detached { [dest] in
                    let scoped = file.startAccessingSecurityScopedResource()
                    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                    try extract(file, to: dest, password: pw)
                }.value
                message = "Đã giải nén vào \(dest.lastPathComponent)"
                if remove {
                    do { try deleteArchive(file) } catch { message += ". Chưa xóa được file nén." }
                }
                target = nil; password = ""; scan()
            } catch {
                try? FileManager.default.removeItem(at: dest)
                message = error.localizedDescription + ". File nén vẫn giữ nguyên."
            }
            busy = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}

struct ContentView: View {
    @StateObject private var m = Model()
    @State private var picking = false
    private let red = Color(red: 0.78, green: 0.20, blue: 0.24)

    var body: some View {
        NavigationStack {
            List {
                if !m.message.isEmpty { Text(m.message) }
                if m.busy { ProgressView() }
                if let t = m.target {
                    Section(t.lastPathComponent) {
                        SecureField("Mật khẩu (nếu có)", text: $m.password)
                        Toggle("Xóa file nén sau khi xong", isOn: $m.deleteAfter)
                        Button("Giải nén") { m.run() }.bold()
                        Button("Hủy") { m.target = nil }
                    }.disabled(m.busy)
                }
                Section(m.folder?.lastPathComponent ?? "Chưa chọn thư mục") {
                    ForEach(Array(m.files.enumerated()), id: \.element) { i, f in
                        Button { m.selected = i; m.target = f; m.password = "" } label: {
                            Label(f.lastPathComponent, systemImage: "doc.zipper")
                        }
                        .listRowBackground(i == m.selected ? red.opacity(0.3) : nil)
                    }
                    if m.files.isEmpty { Text("Không có file .zip, .rar, .7z").foregroundStyle(.secondary) }
                }.disabled(m.busy)
            }
            .navigationTitle("Giải nén")
            .toolbar { Button("Chọn thư mục") { picking = true }.disabled(m.busy) }
            .refreshable { m.scan() }
        }
        .tint(red)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { r in
            if case .success(let u) = r { m.use(u) }
        }
        .onOpenURL { u in if !m.busy { m.target = u; m.password = "" } }
    }
}
