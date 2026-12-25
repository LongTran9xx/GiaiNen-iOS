import Foundation
import Unrar
import ZipArchive
import PLzmaSDK

enum ExtractError: LocalizedError {
    case password, unsafePath, failed
    var errorDescription: String? {
        switch self {
        case .password: return "Sai hoặc thiếu mật khẩu"
        case .unsafePath: return "File nén chứa đường dẫn không an toàn"
        case .failed: return "Không giải nén được (file lỗi?)"
        }
    }
}

let partPattern = #"\.part(\d+)\.rar$"#

func isArchive(_ u: URL) -> Bool {
    guard ["zip", "rar", "7z"].contains(u.pathExtension.lowercased()) else { return false }
    let n = u.lastPathComponent.lowercased()
    guard let r = n.range(of: partPattern, options: .regularExpression) else { return true }
    return Int(n[r].filter(\.isNumber)) == 1
}

func baseName(_ u: URL) -> String {
    u.lastPathComponent.replacingOccurrences(of: #"(\.part\d+)?\.(zip|rar|7z)$"#, with: "",
        options: [.regularExpression, .caseInsensitive])
}

private func checkSafe(_ path: String) throws {
    let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    if parts.contains("..") { throw ExtractError.unsafePath }
}

func extract(_ file: URL, to dest: URL, password: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    let pw: String? = password.isEmpty ? nil : password
    switch file.pathExtension.lowercased() {
    case "zip":
        if SSZipArchive.isFilePasswordProtected(atPath: file.path),
           pw == nil || !SSZipArchive.isPasswordValidForArchive(atPath: file.path, password: password, error: nil) {
            throw ExtractError.password
        }
        guard SSZipArchive.unzipFile(atPath: file.path, toDestination: dest.path, overwrite: true,
                                     password: pw, progressHandler: nil, completionHandler: nil)
        else { throw ExtractError.failed }
    case "rar":
        do {
            let arc = try Archive(fileURL: file, password: pw)
            let entries = try arc.entries()
            if pw == nil && entries.contains(where: \.encrypted) { throw ExtractError.password }
            for e in entries {
                try checkSafe(e.fileName)
                let out = dest.appendingPathComponent(e.fileName.replacingOccurrences(of: "\\", with: "/"))
                if e.directory {
                    try fm.createDirectory(at: out, withIntermediateDirectories: true)
                    continue
                }
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: out.path, contents: nil) else { throw ExtractError.failed }
                let h = try FileHandle(forWritingTo: out)
                defer { try? h.close() }
                var written: UInt64 = 0
                var writeError: Error?
                try arc.extract(e) { data, progress in
                    do { try h.write(contentsOf: data); written += UInt64(data.count) }
                    catch { writeError = error; progress.cancel() }
                }
                if let writeError { throw writeError }
                if written != e.uncompressedSize { throw ExtractError.failed }
            }
        } catch let e as ExtractError { throw e }
        catch { throw pw == nil ? error : ExtractError.password }
    default:
        do {
            let d = try Decoder(stream: InStream(path: Path(file.path)), fileType: .sevenZ)
            try d.setPassword(pw)
            guard try d.open() else { throw ExtractError.failed }
            for i in 0..<(try d.count()) {
                let item = try d.item(at: i)
                if item.encrypted && pw == nil { throw ExtractError.password }
                try checkSafe(item.path().description)
            }
            guard try d.extract(to: Path(dest.path)) else { throw ExtractError.failed }
        } catch let e as ExtractError { throw e }
        catch { throw ExtractError.password }
    }
}

/// Xóa file nén, gồm mọi phần .partN.rar
func deleteArchive(_ file: URL) throws {
    let fm = FileManager.default
    var files = [file]
    if file.lastPathComponent.range(of: partPattern, options: [.regularExpression, .caseInsensitive]) != nil {
        let base = baseName(file)
        files = try fm.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { baseName($0) == base && $0.lastPathComponent.range(of: partPattern, options: [.regularExpression, .caseInsensitive]) != nil }
    }
    for f in files { try fm.removeItem(at: f) }
}
