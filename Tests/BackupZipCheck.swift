import Foundation
import CryptoKit

@main
struct BackupZipCheck {
static func main() throws {
let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("stillread-backup-zip-\(getpid())", isDirectory: true)
try? fm.removeItem(at: tmp)
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

let source = tmp.appendingPathComponent("source", isDirectory: true)
let books = source.appendingPathComponent("books", isDirectory: true)
try fm.createDirectory(at: books, withIntermediateDirectories: true)
let bookID = "9A89D812-2812-44C2-BDCB-5777F9A53AC9"
let manifest = source.appendingPathComponent("manifest.json")
let book = books.appendingPathComponent("\(bookID).epub")
let covers = source.appendingPathComponent("covers", isDirectory: true)
try fm.createDirectory(at: covers, withIntermediateDirectories: true)
let cover = covers.appendingPathComponent("\(bookID).png")
let largeID = "4C672DE7-C9F9-4A11-9484-64DCC49D20B1"
let largeBook = books.appendingPathComponent("\(largeID).pdf")
try "{\"format\":\"stillread-backup\"}".write(to: manifest, atomically: true, encoding: .utf8)
try Data(repeating: 0xA5, count: 180_000).write(to: book)
try Data("cover".utf8).write(to: cover)
fm.createFile(atPath: largeBook.path, contents: nil)
let largeHandle = try FileHandle(forWritingTo: largeBook)
try largeHandle.truncate(atOffset: 96 * 1024 * 1024)
try largeHandle.close()

let archive = tmp.appendingPathComponent("library.stillreadbackup")
let bookName = "books/\(bookID).epub"
let digest = SHA256.hash(data: try Data(contentsOf: book)).map { String(format: "%02x", $0) }.joined()
let expected = [bookName: digest]
try Zip.createStored(entries: [(manifest, "manifest.json"), (book, "books/\(bookID).epub"),
                               (largeBook, "books/\(largeID).pdf"), (cover, "covers/\(bookID).png")], to: archive,
                     expectedDigests: expected)

func allowed(_ name: String) -> Bool {
    name == "manifest.json" || name == "books/\(bookID).epub" || name == "books/\(largeID).pdf" || name == "covers/\(bookID).png"
}

let restored = tmp.appendingPathComponent("restored", isDirectory: true)
let count = try Zip.extract(archive, to: restored, limits: .backup, expectedDigests: expected, allowingName: allowed)
assert(count == 4, "备份 ZIP 应解出四个文件")
let restoredManifest = try Data(contentsOf: restored.appendingPathComponent("manifest.json"))
let originalManifest = try Data(contentsOf: manifest)
let restoredBook = try Data(contentsOf: restored.appendingPathComponent("books/\(bookID).epub"))
let originalBook = try Data(contentsOf: book)
assert(restoredManifest == originalManifest,
       "清单内容变了")
assert(restoredBook == originalBook,
       "书籍内容变了")
let restoredLarge = restored.appendingPathComponent("books/\(largeID).pdf")
let restoredLargeSize = try restoredLarge.resourceValues(forKeys: [.fileSizeKey]).fileSize
assert(restoredLargeSize == 96 * 1024 * 1024,
       "大文件没有按流式恢复完整")

let mismatch = [bookName: String(repeating: "0", count: 64)]
let badArchive = tmp.appendingPathComponent("mismatch.stillreadbackup")
do {
    try Zip.createStored(entries: [(book, bookName)], to: badArchive, expectedDigests: mismatch)
    preconditionFailure("已换书的文件不能随原标记导出")
} catch Zip.ZipError.corrupt {}
let mismatchOut = tmp.appendingPathComponent("mismatch-out", isDirectory: true)
do {
    _ = try Zip.extract(archive, to: mismatchOut, limits: .backup, expectedDigests: mismatch, allowingName: allowed)
    preconditionFailure("CRC 正确也不能恢复与清单摘要不符的书")
} catch Zip.ZipError.corrupt {}
precondition(!fm.fileExists(atPath: badArchive.path) && !fm.fileExists(atPath: mismatchOut.path))

// 不在白名单的条目必须在写任何恢复文件前被拒绝。
let unknownArchive = tmp.appendingPathComponent("unknown.stillreadbackup")
try Zip.createStored(entries: [(manifest, "manifest.json"), (book, "books/unknown.epub")], to: unknownArchive)
let rejected = tmp.appendingPathComponent("rejected", isDirectory: true)
do {
    _ = try Zip.extract(unknownArchive, to: rejected, limits: .backup, allowingName: allowed)
    assertionFailure("未知备份条目不该通过")
} catch {}
assert(!fm.fileExists(atPath: rejected.appendingPathComponent("manifest.json").path),
       "白名单预检失败后不应留下半份恢复数据")

// 创建端同样拒绝路径穿越，不能生成一个看似正常的恶意备份。
do {
    try Zip.createStored(entries: [(manifest, "../manifest.json")],
                         to: tmp.appendingPathComponent("evil.stillreadbackup"))
    assertionFailure("路径穿越条目不该被写入")
} catch {}

// 即使调用者在检查后把来源换成符号链接，createStored 也用 O_NOFOLLOW 拒绝它。
let sourceLink = tmp.appendingPathComponent("source-link.epub")
try fm.createSymbolicLink(at: sourceLink, withDestinationURL: book)
defer { try? fm.removeItem(at: sourceLink) }
do {
    try Zip.createStored(entries: [(sourceLink, "books/\(bookID).epub")],
                         to: tmp.appendingPathComponent("linked.stillreadbackup"))
    assertionFailure("符号链接来源不该被导出")
} catch {}

// 改坏中心目录 CRC 后，local/central/实际数据校验必须拦住。
let corrupt = tmp.appendingPathComponent("corrupt.stillreadbackup")
var bytes = try Data(contentsOf: archive)
let centralSignature = Data([0x50, 0x4B, 0x01, 0x02])
guard let central = bytes.range(of: centralSignature) else { fatalError("测试 ZIP 没有中心目录") }
bytes[central.lowerBound + 16] ^= 0x01
try bytes.write(to: corrupt)
do {
    _ = try Zip.extract(corrupt, to: tmp.appendingPathComponent("corrupt-out"), limits: .backup, allowingName: allowed)
    assertionFailure("CRC 损坏不该通过")
} catch {}
assert(!fm.fileExists(atPath: tmp.appendingPathComponent("corrupt-out").path),
       "校验失败不能留下半份恢复文件")

// 中心目录和本地头都没改、只篡改实际内容时，也必须由 CRC 拦住。
let tampered = tmp.appendingPathComponent("tampered.stillreadbackup")
var payloadBytes = try Data(contentsOf: archive)
let manifestNameLength = Int(payloadBytes[26]) | Int(payloadBytes[27]) << 8
payloadBytes[30 + manifestNameLength] ^= 0x01
try payloadBytes.write(to: tampered)
do {
    _ = try Zip.extract(tampered, to: tmp.appendingPathComponent("tampered-out"), limits: .backup, allowingName: allowed)
    assertionFailure("篡改的实际内容不该通过")
} catch {}
assert(!fm.fileExists(atPath: tmp.appendingPathComponent("tampered-out").path),
       "CRC 失败不能留下半份恢复文件")

// 伪造中心目录的解压长度，必须在读取 payload 前发现 local/central 不一致。
let fakeSize = tmp.appendingPathComponent("fake-size.stillreadbackup")
var sizeBytes = try Data(contentsOf: archive)
sizeBytes[central.lowerBound + 24] ^= 0x01
try sizeBytes.write(to: fakeSize)
let fakeSizeOut = tmp.appendingPathComponent("fake-size-out", isDirectory: true)
do {
    _ = try Zip.extract(fakeSize, to: fakeSizeOut, limits: .backup, allowingName: allowed)
    assertionFailure("伪造长度不该通过")
} catch {}
assert(!fm.fileExists(atPath: fakeSizeOut.path), "假声明长度拒绝后不应留下恢复目录")

// 第二条目录记录不能回指第一条 payload，否则会用同一段数据制造多份落盘输出。
let overlap = tmp.appendingPathComponent("overlap.stillreadbackup")
var overlapBytes = try Data(contentsOf: archive)
let firstNameLength = Int(overlapBytes[central.lowerBound + 28]) | Int(overlapBytes[central.lowerBound + 29]) << 8
let secondCentral = central.lowerBound + 46 + firstNameLength
guard Data(overlapBytes[secondCentral..<(secondCentral + 4)]) == centralSignature else { fatalError("测试 ZIP 缺少第二条目录") }
for byteOffset in 0..<4 { overlapBytes[secondCentral + 42 + byteOffset] = 0 }
try overlapBytes.write(to: overlap)
let overlapOut = tmp.appendingPathComponent("overlap-out", isDirectory: true)
do {
    _ = try Zip.extract(overlap, to: overlapOut, limits: .backup, allowingName: allowed)
    assertionFailure("重叠 payload 不该通过")
} catch {}
assert(!fm.fileExists(atPath: overlapOut.path), "重叠 payload 拒绝后不应留下恢复目录")

let padded = tmp.appendingPathComponent("padded.stillreadbackup")
var paddedBytes = try Data(contentsOf: archive)
let endSignature = Data([0x50, 0x4b, 0x05, 0x06])
guard let endRecord = paddedBytes.range(of: endSignature, options: .backwards) else { fatalError("测试 ZIP 没有结束记录") }
paddedBytes.insert(contentsOf: [0, 0, 0, 0], at: endRecord.lowerBound)
try paddedBytes.write(to: padded)
do {
    _ = try Zip.readStoredEntry(padded, named: "manifest.json", limits: .backup, allowingName: allowed)
    preconditionFailure("中心目录和结束记录之间的多余数据必须被拒绝")
} catch { }

// 同名条目可造成“最后一个覆盖前一个”的歧义，恢复必须在写文件前拒绝。
let duplicate = tmp.appendingPathComponent("duplicate.stillreadbackup")
try Zip.createStored(entries: [(manifest, "manifest.json"), (manifest, "manifest.json")], to: duplicate)
let duplicateOut = tmp.appendingPathComponent("duplicate-out", isDirectory: true)
do {
    _ = try Zip.extract(duplicate, to: duplicateOut, limits: .backup, allowingName: allowed)
    assertionFailure("重复条目不该通过")
} catch {}
assert(!fm.fileExists(atPath: duplicateOut.path), "重复条目拒绝后不应留下恢复目录")

// manifest 是唯一会先读入内存的条目，中心目录宣称超过 10MB 时必须在写盘前拒绝。
let oversizedManifest = source.appendingPathComponent("oversized-manifest.json")
fm.createFile(atPath: oversizedManifest.path, contents: nil)
let oversizedManifestHandle = try FileHandle(forWritingTo: oversizedManifest)
try oversizedManifestHandle.truncate(atOffset: UInt64(Zip.Limits.backup.maxManifestBytes))
let limitArchive = tmp.appendingPathComponent("at-limit.stillreadbackup")
try Zip.createStored(entries: [(oversizedManifest, "manifest.json")], to: limitArchive)
let limitSize = try Zip.readStoredEntry(limitArchive, named: "manifest.json", limits: .backup, allowingName: allowed).count
precondition(limitSize == Zip.Limits.backup.maxManifestBytes)
try oversizedManifestHandle.truncate(atOffset: UInt64(Zip.Limits.backup.maxManifestBytes + 1))
try oversizedManifestHandle.close()
let oversizedManifestArchive = tmp.appendingPathComponent("oversized-manifest.stillreadbackup")
try Zip.createStored(entries: [(oversizedManifest, "manifest.json")], to: oversizedManifestArchive)
let oversizedManifestOut = tmp.appendingPathComponent("oversized-manifest-out", isDirectory: true)
do {
    _ = try Zip.extract(oversizedManifestArchive, to: oversizedManifestOut, limits: .backup, allowingName: allowed)
    assertionFailure("超大 manifest 不该通过")
} catch CocoaError.fileReadTooLarge {}
assert(!fm.fileExists(atPath: oversizedManifestOut.path), "超大 manifest 拒绝后不应留下恢复目录")

let descriptor = tmp.appendingPathComponent("descriptor.stillreadbackup")
var descriptorBytes = try Data(contentsOf: archive)
descriptorBytes[6] |= 0x08
descriptorBytes[central.lowerBound + 8] |= 0x08
descriptorBytes.replaceSubrange(14..<18, with: Data(count: 4))
try descriptorBytes.write(to: descriptor)
let descriptorOut = tmp.appendingPathComponent("descriptor-out", isDirectory: true)
do {
    _ = try Zip.extract(descriptor, to: descriptorOut, limits: .backup, allowingName: allowed)
    assertionFailure("备份包不接受 data descriptor 条目")
} catch {}
assert(!fm.fileExists(atPath: descriptorOut.path), "data descriptor 备份拒绝后不应留下恢复目录")

print("✅ 全部通过：流式大文件恢复 / 白名单预检 / 重复和路径穿越拒绝 / local-central-CRC 校验 / 失败不留半成品")
}
}
