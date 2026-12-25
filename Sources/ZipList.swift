import Foundation
import ZIPFoundation

func zipEntries(_ url: URL) throws -> [Item] {
    let a = try Archive(url: url, accessMode: .read)
    return a.map { Item(path: $0.path, isDir: $0.type == .directory, size: UInt64($0.uncompressedSize)) }
}
