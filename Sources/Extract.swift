import Foundation
import Unrar
import ZipArchive
import PLzmaSDK

struct Item { let path: String; let isDir: Bool; let size: UInt64 }

enum ExtractError: LocalizedError {
    case password, unsafePath, failed, cancelled, space(String, String), exists(String)
    var errorDescription: String? {
        switch self {
        case .password: return "Sai hoặc thiếu mật khẩu"
        case .unsafePath: return "File nén chứa đường dẫn không an toàn"
        case .failed: return "Không giải nén được (file lỗi hoặc thiếu phần?)"
        case .cancelled: return "Đã hủy"
        case .exists(let name): return "Đã có sẵn \(name), hãy đổi tên hoặc xóa trước"
        case .space(let need, let free): return "Không đủ chỗ trống: cần \(need), còn \(free)"
        }
    }
}

func fmt(_ b: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }

private func matches(_ s: String, _ p: String) -> Bool {
    s.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil
}

/// File cắt nhỏ không nén (demon.img.001…): chỉ cần ghép lại
func isPlainSplit(_ u: URL) -> Bool {
    u.pathExtension == "001" && !["zip", "rar", "7z"].contains(u.deletingPathExtension().pathExtension.lowercased())
}

func isArchive(_ u: URL) -> Bool {
    if isPlainSplit(u) { return true }
    let n = u.lastPathComponent
    if matches(n, #"\.part\d+\.rar$"#) { return matches(n, #"\.part0*1\.rar$"#) }
    return matches(n, #"\.(zip|rar|7z)(\.001)?$"#)
}

func baseName(_ u: URL) -> String {
    u.lastPathComponent.replacingOccurrences(of: #"(\.part\d+)?\.(zip|rar|7z)(\.\d{3})?$"#, with: "",
        options: [.regularExpression, .caseInsensitive])
}

/// Mọi phần của file nén (để đếm và xóa)
private func volumes(_ file: URL) -> [URL] {
    let dir = file.deletingLastPathComponent()
    let base = NSRegularExpression.escapedPattern(for: baseName(file))
    let n = file.lastPathComponent
    let pattern: String
    if n.hasSuffix(".001") {
        let stem = NSRegularExpression.escapedPattern(for: file.deletingPathExtension().lastPathComponent)
        pattern = "^\(stem)\\.\\d{3}$"
    } else if matches(n, #"\.part\d+\.rar$"#) {
        pattern = "^\(base)\\.part\\d+\\.rar$"
    } else if matches(n, #"\.rar$"#) {
        pattern = "^\(base)\\.(rar|r\\d\\d)$"
    } else { return [file] }
    let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    let found = all.filter { matches($0.lastPathComponent, pattern) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    return found.isEmpty ? [file] : found
}

final class Control: @unchecked Sendable {
    var cancelled = false
    var abort: (() -> Void)?
    var onReport: @Sendable (Double, String) -> Void = { _, _ in }
    private var last = Date.distantPast
    func report(_ f: Double, _ name: String) {
        guard Date().timeIntervalSince(last) > 0.12 else { return }
        last = Date()
        onReport(f, name)
    }
    func cancel() { cancelled = true; abort?() }
}

private final class ZipWatch: NSObject, SSZipArchiveDelegate {
    let c: Control
    init(_ c: Control) { self.c = c }
    func zipArchiveShouldUnzipFile(at fileIndex: Int, totalFiles: Int, archivePath: String, fileInfo: unz_file_info) -> Bool { !c.cancelled }
    func zipArchiveProgressEvent(_ loaded: UInt64, total: UInt64) { c.report(Double(loaded) / Double(max(total, 1)), "") }
}

private final class SevenWatch: DecoderDelegate {
    let c: Control
    init(_ c: Control) { self.c = c }
    func decoder(decoder: Decoder, path: String, progress: Double) { c.report(progress, (path as NSString).lastPathComponent) }
}

final class Pack: @unchecked Sendable {
    let file: URL
    let parts: [URL]
    private var type: String
    private var source: URL
    private var temp: URL?

    init(_ file: URL) throws {
        self.file = file
        parts = volumes(file)
        let split = file.pathExtension == "001"
        type = (split ? file.deletingPathExtension() : file).pathExtension.lowercased()
        source = file
        if isPlainSplit(file) { type = "join"; return }
        // zip/rar chia .001: nối thành file tạm
        if split && type != "7z" {
            let fm = FileManager.default
            let out = fm.temporaryDirectory.appendingPathComponent(file.deletingPathExtension().lastPathComponent)
            fm.createFile(atPath: out.path, contents: nil)
            temp = out
            let w = try FileHandle(forWritingTo: out)
            defer { try? w.close() }
            for part in parts {
                let r = try FileHandle(forReadingFrom: part)
                defer { try? r.close() }
                while try autoreleasepool(invoking: { () -> Bool in
                    guard let d = try r.read(upToCount: 4 << 20), !d.isEmpty else { return false }
                    try w.write(contentsOf: d)
                    return true
                }) {}
            }
            source = out
        }
    }

    deinit { if let temp { try? FileManager.default.removeItem(at: temp) } }

    private func seven(_ pw: String?, _ watch: SevenWatch?) throws -> Decoder {
        let stream = try type == "7z" && parts.count > 1
            ? InStream(streams: parts.map { try InStream(path: Path($0.path)) })
            : InStream(path: Path(source.path))
        let d = try Decoder(stream: stream, fileType: .sevenZ, delegate: watch)
        try d.setPassword(pw)
        guard try d.open() else { throw ExtractError.failed }
        return d
    }

    func list(_ pw: String?) throws -> [Item] {
        do {
            switch type {
            case "join":
                // thiếu phần ở giữa thì báo lỗi, tránh ghép ra file hỏng
                for (i, u) in parts.enumerated() where u.pathExtension != String(format: "%03d", i + 1) {
                    throw ExtractError.failed
                }
                let size = parts.reduce(UInt64(0)) { $0 + UInt64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
                return [Item(path: file.deletingPathExtension().lastPathComponent, isDir: false, size: size)]
            case "zip":
                if SSZipArchive.isFilePasswordProtected(atPath: source.path),
                   pw == nil || !SSZipArchive.isPasswordValidForArchive(atPath: source.path, password: pw!, error: nil) {
                    throw ExtractError.password
                }
                return try zipEntries(source)
            case "rar":
                let e = try Archive(fileURL: source, password: pw).entries()
                if pw == nil && e.contains(where: \.encrypted) { throw ExtractError.password }
                return e.map { Item(path: $0.fileName, isDir: $0.directory, size: $0.uncompressedSize) }
            default:
                let d = try seven(pw, nil)
                var out: [Item] = []
                for i in 0..<(try d.count()) {
                    let x = try d.item(at: i)
                    if x.encrypted && pw == nil { throw ExtractError.password }
                    out.append(Item(path: try x.path().description, isDir: x.isDir, size: x.size))
                }
                return out
            }
        } catch UnrarError.missingPassword { throw ExtractError.password }
        catch UnrarError.badPassword { throw ExtractError.password }
        catch let e as Exception where e.description.lowercased().contains("password") { throw ExtractError.password }
    }

    func extract(into parent: URL, subfolder: Bool, password pw: String?, control c: Control) throws -> (URL, Int) {
        let fm = FileManager.default
        let items = try list(pw)
        let paths = items.map { $0.path.replacingOccurrences(of: "\\", with: "/") }
        if paths.contains(where: { $0.split(separator: "/").contains("..") }) { throw ExtractError.unsafePath }
        let base = baseName(file)
        let roots = Set(paths.compactMap { $0.split(separator: "/").first?.lowercased() })
        // File nén đã có sẵn thư mục cùng tên: tránh abc/abc/
        let strip = type != "join" && subfolder && roots == [base.lowercased()] && paths.contains { $0.contains("/") }
        let dest = type != "join" && subfolder && !strip ? parent.appendingPathComponent(base) : parent
        // Không cho ghi đè lên chính file nén
        if dest.path == file.deletingLastPathComponent().path &&
            !roots.isDisjoint(with: parts.map { $0.lastPathComponent.lowercased() }) { throw ExtractError.unsafePath }
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        let total = items.reduce(UInt64(0)) { $0 + $1.size }
        let v = try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = v?.volumeAvailableCapacityForImportantUsage, free > 0, UInt64(free) < total {
            throw ExtractError.space(fmt(total), fmt(UInt64(free)))
        }
        do {
            switch type {
            case "join":
                let out = dest.appendingPathComponent(items[0].path)
                // không ghi đè file đã có
                if fm.fileExists(atPath: out.path) { throw ExtractError.exists(out.lastPathComponent) }
                guard fm.createFile(atPath: out.path, contents: nil) else { throw ExtractError.failed }
                var ok = false
                defer { if !ok { try? fm.removeItem(at: out) } }
                let w = try FileHandle(forWritingTo: out)
                defer { try? w.close() }
                var done: UInt64 = 0
                for part in parts {
                    let r = try FileHandle(forReadingFrom: part)
                    defer { try? r.close() }
                    while try autoreleasepool(invoking: { () -> Bool in
                        guard !c.cancelled, let d = try r.read(upToCount: 4 << 20), !d.isEmpty else { return false }
                        try w.write(contentsOf: d)
                        done += UInt64(d.count)
                        c.report(Double(done) / Double(max(total, 1)), part.lastPathComponent)
                        return true
                    }) {}
                }
                ok = !c.cancelled
            case "zip":
                let watch = ZipWatch(c)
                let ok = SSZipArchive.unzipFile(atPath: source.path, toDestination: dest.path,
                    preserveAttributes: true, overwrite: true, password: pw, error: nil, delegate: watch)
                if !ok { throw ExtractError.failed }
            case "rar":
                let arc = try Archive(fileURL: source, password: pw)
                var done: UInt64 = 0
                for e in try arc.entries() {
                    if c.cancelled { break }
                    let out = dest.appendingPathComponent(e.fileName.replacingOccurrences(of: "\\", with: "/"))
                    if e.directory { try fm.createDirectory(at: out, withIntermediateDirectories: true); continue }
                    try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                    fm.createFile(atPath: out.path, contents: nil)
                    let h = try FileHandle(forWritingTo: out)
                    defer { try? h.close() }
                    var written: UInt64 = 0
                    var writeError: Error?
                    try arc.extract(e) { data, progress in
                        do { try h.write(contentsOf: data) } catch { writeError = error }
                        written += UInt64(data.count)
                        done += UInt64(data.count)
                        c.report(Double(done) / Double(max(total, 1)), out.lastPathComponent)
                        if c.cancelled || writeError != nil { progress.cancel() }
                    }
                    if let writeError { throw writeError }
                    if written != e.uncompressedSize { throw ExtractError.failed }
                }
            default:
                let watch = SevenWatch(c)
                let d = try seven(pw, watch)
                c.abort = { try? d.abort() }
                if !(try d.extract(to: Path(dest.path))) { throw ExtractError.failed }
            }
        } catch {
            if c.cancelled { throw ExtractError.cancelled }
            if error is ExtractError { throw error }
            if pw != nil { throw ExtractError.password }
            throw error
        }
        if c.cancelled { throw ExtractError.cancelled }
        return (dest, items.filter { !$0.isDir }.count)
    }
}
