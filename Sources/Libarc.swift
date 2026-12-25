import Foundation

/// tar, gz, bz2, xz, iso, cab, cpio… qua libarchive. dest = nil: chỉ liệt kê.
@discardableResult
func libarc(_ src: URL, to dest: URL?, control c: Control?) throws -> [Item] {
    setlocale(LC_CTYPE, "UTF-8")
    guard let a = archive_read_new() else { throw ExtractError.failed }
    defer { _ = archive_read_free(a) }
    _ = archive_read_support_filter_all(a)
    _ = archive_read_support_format_all(a)
    // file nén đơn (abc.img.gz): không phải tar thì lấy nguyên dữ liệu
    if ["gz", "bz2", "xz", "zst", "lz4", "lzma", "z"].contains(src.pathExtension.lowercased()) {
        _ = archive_read_support_format_raw(a)
    }
    guard archive_read_open_filename(a, src.path, 1 << 20) == 0 else { throw ExtractError.failed }
    let total = max(1, (try? FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 1)
    var items: [Item] = []
    var buf = [UInt8](repeating: 0, count: 1 << 20)
    var entry: OpaquePointer?
    while true {
        let r = archive_read_next_header(a, &entry)
        if r == 1 { break }                     // hết file
        guard r == 0 || r == -20, let e = entry else { throw ExtractError.failed }
        if c?.cancelled == true { throw ExtractError.cancelled }
        var path = (archive_entry_pathname_utf8(e) ?? archive_entry_pathname(e)).map { String(cString: $0) } ?? "file"
        if archive_format(a) == 0x90000 { path = src.deletingPathExtension().lastPathComponent }
        if path.split(separator: "/").contains("..") { throw ExtractError.unsafePath }
        let kind = Int(archive_entry_filetype(e))
        let isDir = kind == 0o040000
        if !isDir && kind != 0o100000 { continue }   // bỏ symlink, file đặc biệt
        if path == "." || path == "./" { continue }
        items.append(Item(path: path, isDir: isDir, size: UInt64(max(0, archive_entry_size(e)))))
        guard let dest else { continue }
        let out = dest.appendingPathComponent(path)
        let fm = FileManager.default
        if isDir { try fm.createDirectory(at: out, withIntermediateDirectories: true); continue }
        try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: out.path, contents: nil)
        let h = try FileHandle(forWritingTo: out)
        defer { try? h.close() }
        while true {
            if c?.cancelled == true { throw ExtractError.cancelled }
            let n = archive_read_data(a, &buf, buf.count)
            if n == 0 { break }
            if n < 0 { throw ExtractError.failed }
            try h.write(contentsOf: Data(buf[0..<n]))
            c?.report(Double(archive_filter_bytes(a, -1)) / Double(total), out.lastPathComponent)
        }
    }
    return items
}
