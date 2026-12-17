import Foundation
import Cocoa

// MARK: - In-memory index (VelaFind native)
//
// The index lives in RAM as compact byte blobs + fixed-size entry structs,
// sorted by lowercase filename. A binary snapshot on disk allows instant
// startup (one mmap + copy). FSEvents deltas are applied in O(log n) for
// single paths into a small sorted delta buffer, merged on read and compacted
// when it grows.

let ENTRY_FLAG_DIR: UInt8 = 1
let ENTRY_FLAG_HIDDEN: UInt8 = 2
let ENTRY_FLAG_DEAD: UInt8 = 0x80

struct IndexEntry {
    var size: Int64 = 0
    var mtime: Int64 = 0
    var ctime: Int64 = 0
    var nameOff: UInt32 = 0
    var lcOff: UInt32 = 0
    var dirID: UInt32 = 0
    var nameLen: UInt16 = 0
    var lcLen: UInt16 = 0
    var extStart: UInt16 = 0xFFFF
    var flags: UInt8 = 0
    var pad: UInt8 = 0

    @inline(__always) var isDir: Bool { (flags & ENTRY_FLAG_DIR) != 0 }
    @inline(__always) var isDead: Bool { (flags & ENTRY_FLAG_DEAD) != 0 }
}

struct DirMeta {
    var origOff: UInt32
    var origLen: UInt16
    var lcOff: UInt32
    var lcLen: UInt16
}

struct DirStore {
    var meta: [DirMeta] = []
    var origBlob: [UInt8] = []
    var lcBlob: [UInt8] = []
    var map: [String: UInt32] = [:]

    mutating func intern(_ path: String) -> UInt32 {
        if let id = map[path] { return id }
        let orig = Array(path.utf8)
        let lc = Array(path.lowercased().utf8)
        let id = UInt32(meta.count)
        let mo = DirMeta(origOff: UInt32(origBlob.count), origLen: UInt16(orig.count),
                         lcOff: UInt32(lcBlob.count), lcLen: UInt16(lc.count))
        meta.append(mo)
        origBlob.append(contentsOf: orig)
        lcBlob.append(contentsOf: lc)
        map[path] = id
        return id
    }
}

final class IndexData {
    // base snapshot, physically sorted by lowercase name bytes
    var entries: [IndexEntry] = []
    var nameBlob: [UInt8] = []
    var lcBlob: [UInt8] = []
    var dirs = DirStore()
    // live delta (sorted by lowercase name bytes) + its own blobs
    var delta: [IndexEntry] = []
    var deltaNameBlob: [UInt8] = []
    var deltaLcBlob: [UInt8] = []
    var liveCount: Int = 0
    var deadCount: Int = 0
    var version: Int = 0
}

// MARK: - Byte helpers

@inline(__always) func bytesCmp(_ a: UnsafePointer<UInt8>, _ al: Int,
                               _ b: UnsafePointer<UInt8>, _ bl: Int) -> Int {
    let m = min(al, bl)
    if m > 0 {
        let r = memcmp(a, b, m)
        if r != 0 { return r < 0 ? -1 : 1 }
    }
    if al == bl { return 0 }
    return al < bl ? -1 : 1
}

@inline(__always) func bytesContains(_ hay: UnsafePointer<UInt8>, _ hl: Int,
                                     _ nd: UnsafePointer<UInt8>, _ nl: Int) -> Bool {
    if nl == 0 { return true }
    if nl > hl { return false }
    if nl == 1 {
        return memchr(hay, Int32(nd.pointee), hl) != nil
    }
    var i = 0
    let limit = hl - nl
    while i <= limit {
        guard let p = memchr(hay + i, Int32(nd.pointee), limit - i + 1) else { return false }
        let q = p.assumingMemoryBound(to: UInt8.self)
        if memcmp(q, nd, nl) == 0 { return true }
        i = Int(bitPattern: q) - Int(bitPattern: hay) + 1
    }
    return false
}

@inline(__always) func stringFromBytes(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
    if n <= 0 { return "" }
    return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
}

@inline(__always) func extStartOf(_ lcBytes: [UInt8], isDir: Bool) -> UInt16 {
    if isDir { return 0xFFFF }
    var i = lcBytes.count - 1
    while i > 0 {
        if lcBytes[i] == 0x2E { return UInt16(i + 1) }
        i -= 1
    }
    return 0xFFFF
}

final class Needle {
    let ptr: UnsafeMutablePointer<UInt8>
    let count: Int

    init(_ bytes: [UInt8]) {
        count = bytes.count
        ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, count))
        if count > 0 {
            bytes.withUnsafeBufferPointer { b in
                if let base = b.baseAddress { memcpy(ptr, base, count) }
            }
        }
    }

    deinit { ptr.deallocate() }
}

// MARK: - Snapshot file

enum SnapshotFile {
    static let magic: [UInt8] = Array("EVINDEX1".utf8)

    @inline(__always) static func readU32(_ p: UnsafeRawPointer, _ off: Int) -> UInt32 {
        var v: UInt32 = 0
        memcpy(&v, p + off, 4)
        return UInt32(littleEndian: v)
    }

    @inline(__always) static func readU64(_ p: UnsafeRawPointer, _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        memcpy(&v, p + off, 8)
        return UInt64(littleEndian: v)
    }

    static func appendU32(_ d: inout Data, _ v: UInt32) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }

    static func appendU64(_ d: inout Data, _ v: UInt64) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }

    static func load(_ path: String) -> (IndexData, [String: String])? {
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]),
              raw.count >= 56 else { return nil }
        return raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> (IndexData, [String: String])? in
            guard let base = buf.baseAddress else { return nil }
            if memcmp(base, magic, 8) != 0 { return nil }
            if readU32(base, 8) != 1 { return nil }
            let entryCount = Int(readU32(base, 12))
            let dirCount = Int(readU32(base, 16))
            let metaSize = Int(readU32(base, 20))
            let nameRaw = readU64(base, 24)
            let lcRaw = readU64(base, 32)
            let dirOrigRaw = readU64(base, 40)
            let dirLcRaw = readU64(base, 48)
            if entryCount < 0 || entryCount > 20_000_000 { return nil }
            if dirCount < 0 || dirCount > 5_000_000 { return nil }
            if metaSize < 0 || metaSize > 50_000_000 { return nil }
            // Validate before converting to Int: Int(UInt64) traps on values > Int.max.
            let u32max = UInt64(UInt32.max)
            if nameRaw > u32max || lcRaw > u32max || dirOrigRaw > u32max || dirLcRaw > u32max { return nil }
            let nameSize = Int(nameRaw)
            let lcSize = Int(lcRaw)
            let dirOrigSize = Int(dirOrigRaw)
            let dirLcSize = Int(dirLcRaw)

            let entriesBytes = entryCount * MemoryLayout<IndexEntry>.stride
            let dirMetaBytes = dirCount * MemoryLayout<DirMeta>.stride
            let total = 56 + entriesBytes + dirMetaBytes + metaSize + nameSize + lcSize + dirOrigSize + dirLcSize
            if total != buf.count { return nil }

            var off = 56
            var entries = [IndexEntry](repeating: IndexEntry(), count: entryCount)
            if entriesBytes > 0 {
                entries.withUnsafeMutableBytes { dst in memcpy(dst.baseAddress!, base + off, entriesBytes) }
            }
            off += entriesBytes
            var dirMeta = [DirMeta](repeating: DirMeta(origOff: 0, origLen: 0, lcOff: 0, lcLen: 0), count: dirCount)
            if dirMetaBytes > 0 {
                dirMeta.withUnsafeMutableBytes { dst in memcpy(dst.baseAddress!, base + off, dirMetaBytes) }
            }
            off += dirMetaBytes

            var metaDict: [String: String] = [:]
            if metaSize > 0 {
                if let obj = try? JSONSerialization.jsonObject(with: Data(bytes: base + off, count: metaSize)) as? [String: String] {
                    metaDict = obj
                }
            }
            off += metaSize

            var nameBlob = [UInt8]()
            if nameSize > 0 {
                nameBlob = [UInt8](UnsafeBufferPointer(start: (base + off).assumingMemoryBound(to: UInt8.self), count: nameSize))
            }
            off += nameSize
            var lcBlob = [UInt8]()
            if lcSize > 0 {
                lcBlob = [UInt8](UnsafeBufferPointer(start: (base + off).assumingMemoryBound(to: UInt8.self), count: lcSize))
            }
            off += lcSize
            var dirOrig = [UInt8]()
            if dirOrigSize > 0 {
                dirOrig = [UInt8](UnsafeBufferPointer(start: (base + off).assumingMemoryBound(to: UInt8.self), count: dirOrigSize))
            }
            off += dirOrigSize
            var dirLc = [UInt8]()
            if dirLcSize > 0 {
                dirLc = [UInt8](UnsafeBufferPointer(start: (base + off).assumingMemoryBound(to: UInt8.self), count: dirLcSize))
            }

            // Validate offsets before any pointer arithmetic on possibly corrupt data.
            for e in entries {
                if Int(e.dirID) >= dirCount { return nil }
                if Int(e.nameOff) + Int(e.nameLen) > nameSize { return nil }
                if Int(e.lcOff) + Int(e.lcLen) > lcSize { return nil }
                if e.isDir {
                    if e.extStart != 0xFFFF { return nil }
                } else if e.extStart != 0xFFFF && Int(e.extStart) > Int(e.lcLen) {
                    return nil
                }
            }
            for m in dirMeta {
                if Int(m.origOff) + Int(m.origLen) > dirOrigSize { return nil }
                if Int(m.lcOff) + Int(m.lcLen) > dirLcSize { return nil }
            }

            var dirs = DirStore()
            dirs.meta = dirMeta
            dirs.origBlob = dirOrig
            dirs.lcBlob = dirLc
            dirs.map.reserveCapacity(dirCount)
            if dirCount > 0 {
                if dirOrig.isEmpty {
                    for i in 0..<dirCount { dirs.map[""] = UInt32(i) }
                } else {
                    dirOrig.withUnsafeBufferPointer { ob in
                        if let obase = ob.baseAddress {
                            for i in 0..<dirCount {
                                let m = dirMeta[i]
                                let s = m.origLen == 0 ? "" : stringFromBytes(obase + Int(m.origOff), Int(m.origLen))
                                dirs.map[s] = UInt32(i)
                            }
                        }
                    }
                }
            }

            let d = IndexData()
            d.entries = entries
            d.nameBlob = nameBlob
            d.lcBlob = lcBlob
            d.dirs = dirs
            d.liveCount = entryCount
            d.version = 1
            return (d, metaDict)
        }
    }

    /// Merge base (minus dead entries) + delta into a fresh sorted index with compacted blobs.
    static func compact(_ c: SnapshotCopy) -> IndexData {
        let nd = IndexData()
        nd.dirs = c.dirs
        nd.version = c.version
        let baseCount = c.entries.count
        let deltaCount = c.delta.count
        if baseCount == 0 && deltaCount == 0 { return nd }

        var newEntries: [IndexEntry] = []
        newEntries.reserveCapacity(max(0, baseCount + deltaCount))
        var newName: [UInt8] = []
        var newLc: [UInt8] = []
        newName.reserveCapacity(c.nameBlob.count + c.deltaNameBlob.count)
        newLc.reserveCapacity(c.lcBlob.count + c.deltaLcBlob.count)

        c.entries.withUnsafeBufferPointer { eb in
            c.nameBlob.withUnsafeBufferPointer { bName in
                c.lcBlob.withUnsafeBufferPointer { bLc in
                    c.delta.withUnsafeBufferPointer { de in
                        c.deltaNameBlob.withUnsafeBufferPointer { dName in
                            c.deltaLcBlob.withUnsafeBufferPointer { dLc in
                                var bi = 0
                                var di = 0
                                while true {
                                    while bi < baseCount && (eb[bi].flags & ENTRY_FLAG_DEAD) != 0 { bi += 1 }
                                    if bi >= baseCount && di >= deltaCount { break }
                                    var useBase = true
                                    if bi >= baseCount { useBase = false }
                                    else if di >= deltaCount { useBase = true }
                                    else {
                                        let be = eb[bi]
                                        let dd = de[di]
                                        let cmp = bytesCmp(bLc.baseAddress! + Int(be.lcOff), Int(be.lcLen),
                                                           dLc.baseAddress! + Int(dd.lcOff), Int(dd.lcLen))
                                        useBase = cmp <= 0
                                    }
                                    if useBase {
                                        let e = eb[bi]
                                        let srcName = bName.baseAddress! + Int(e.nameOff)
                                        let srcLc = bLc.baseAddress! + Int(e.lcOff)
                                        var ne = e
                                        ne.nameOff = UInt32(newName.count)
                                        ne.lcOff = UInt32(newLc.count)
                                        ne.flags &= ~ENTRY_FLAG_DEAD
                                        ne.pad = 0
                                        newName.append(contentsOf: UnsafeBufferPointer(start: srcName, count: Int(e.nameLen)))
                                        newLc.append(contentsOf: UnsafeBufferPointer(start: srcLc, count: Int(e.lcLen)))
                                        newEntries.append(ne)
                                        bi += 1
                                    } else {
                                        let e = de[di]
                                        let srcName = dName.baseAddress! + Int(e.nameOff)
                                        let srcLc = dLc.baseAddress! + Int(e.lcOff)
                                        var ne = e
                                        ne.nameOff = UInt32(newName.count)
                                        ne.lcOff = UInt32(newLc.count)
                                        ne.flags &= ~ENTRY_FLAG_DEAD
                                        ne.pad = 0
                                        newName.append(contentsOf: UnsafeBufferPointer(start: srcName, count: Int(e.nameLen)))
                                        newLc.append(contentsOf: UnsafeBufferPointer(start: srcLc, count: Int(e.lcLen)))
                                        newEntries.append(ne)
                                        di += 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        nd.entries = newEntries
        nd.nameBlob = newName
        nd.lcBlob = newLc
        nd.liveCount = newEntries.count
        nd.deadCount = 0
        return nd
    }

    static func write(_ d: IndexData, meta: [String: String], to path: String) -> Bool {
        let metaData = (try? JSONSerialization.data(withJSONObject: meta)) ?? Data("{}".utf8)
        let tmp = path + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd < 0 { return false }
        var ok = true
        func writeRaw(_ ptr: UnsafeRawPointer?, _ len: Int) {
            guard ok, len > 0, let ptr = ptr else { return }
            var written = 0
            while written < len {
                let n = Darwin.write(fd, ptr.advanced(by: written), len - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    ok = false
                    break
                }
                written += n
            }
        }
        var header = Data(capacity: 56)
        header.append(contentsOf: magic)
        appendU32(&header, 1)
        appendU32(&header, UInt32(d.entries.count))
        appendU32(&header, UInt32(d.dirs.meta.count))
        appendU32(&header, UInt32(metaData.count))
        appendU64(&header, UInt64(d.nameBlob.count))
        appendU64(&header, UInt64(d.lcBlob.count))
        appendU64(&header, UInt64(d.dirs.origBlob.count))
        appendU64(&header, UInt64(d.dirs.lcBlob.count))
        header.withUnsafeBytes { writeRaw($0.baseAddress, $0.count) }
        d.entries.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count * MemoryLayout<IndexEntry>.stride) }
        d.dirs.meta.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count * MemoryLayout<DirMeta>.stride) }
        metaData.withUnsafeBytes { writeRaw($0.baseAddress, $0.count) }
        d.nameBlob.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count) }
        d.lcBlob.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count) }
        d.dirs.origBlob.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count) }
        d.dirs.lcBlob.withUnsafeBufferPointer { buf in writeRaw(buf.baseAddress, buf.count) }
        close(fd)
        if ok {
            if rename(tmp, path) != 0 { ok = false }
        }
        if !ok { unlink(tmp) }
        // clean up legacy sqlite sidecars
        unlink(path + "-wal")
        unlink(path + "-shm")
        return ok
    }
}

struct SnapshotCopy {
    let entries: [IndexEntry]
    let nameBlob: [UInt8]
    let lcBlob: [UInt8]
    let dirs: DirStore
    let delta: [IndexEntry]
    let deltaNameBlob: [UInt8]
    let deltaLcBlob: [UInt8]
    let meta: [String: String]
    let version: Int
}

// MARK: - Query compilation (to in-memory predicate tree)

enum CmpOp { case eq, gt, ge, lt, le }

struct RangeCond {
    var hasLo = false
    var lo: Int64 = 0
    var loInc = true
    var hasHi = false
    var hi: Int64 = 0
    var hiInc = true
}

struct TimeCond {
    var useCtime = false
    var lo: Int64 = 0
    var hi: Int64 = 0
}

enum DupeKind { case name, namePart, size }

final class LikePattern {
    // -2 = % (any sequence), -1 = _ (one character), >= 0 = unicode scalar
    let toks: [Int32]
    let n: Int

    init(_ pattern: String) {
        var out: [Int32] = []
        let sc = Array(pattern.unicodeScalars)
        var i = 0
        while i < sc.count {
            let s = sc[i]
            if s == "\\", i + 1 < sc.count {
                out.append(Int32(sc[i + 1].value))
                i += 2
                continue
            }
            if s == "%" { out.append(-2) }
            else if s == "_" { out.append(-1) }
            else { out.append(Int32(s.value)) }
            i += 1
        }
        toks = out
        n = out.count
    }
}

final class GlobPattern {
    struct CharClass {
        var negated = false
        var ranges: [(UInt32, UInt32)] = []
    }
    enum Tok {
        case star
        case any
        case lit(UInt32)
        case cls(CharClass)
    }
    let toks: [Tok]

    init(_ pattern: String) {
        var out: [Tok] = []
        let sc = Array(pattern.unicodeScalars)
        var i = 0
        while i < sc.count {
            let s = sc[i]
            if s == "*" { out.append(.star); i += 1; continue }
            if s == "?" { out.append(.any); i += 1; continue }
            if s == "[", let close = sc[(i + 1)...].firstIndex(of: "]"), close > i + 1 {
                var j = i + 1
                var cc = CharClass()
                if sc[j] == "^" { cc.negated = true; j += 1 }
                var first = true
                while j < close {
                    if sc[j] == "-", !first, j + 1 < close {
                        let lo = sc[j - 1].value
                        let hi = sc[j + 1].value
                        cc.ranges.append((lo, hi))
                        j += 2
                        first = false
                        continue
                    }
                    cc.ranges.append((sc[j].value, sc[j].value))
                    j += 1
                    first = false
                }
                out.append(.cls(cc))
                i = close + 1
                continue
            }
            out.append(.lit(s.value))
            i += 1
        }
        toks = out
    }
}

final class ExtSet {
    static let bucketCount = 256
    let bytes: UnsafeMutablePointer<UInt8>
    let starts: UnsafeMutablePointer<Int32>
    let counts: UnsafeMutablePointer<Int32>

    init(_ exts: [String]) {
        var groups = Array(repeating: [[UInt8]](), count: ExtSet.bucketCount)
        for raw in exts {
            let e = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if e.isEmpty { continue }
            let b = Array(e.utf8)
            if b.count < ExtSet.bucketCount {
                groups[b.count].append(b)
            }
        }
        var total = 0
        for g in groups { for b in g { total += b.count } }
        let bytesPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, total))
        let startsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: ExtSet.bucketCount)
        let countsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: ExtSet.bucketCount)
        var off = 0
        for len in 0..<ExtSet.bucketCount {
            startsPtr[len] = Int32(off)
            countsPtr[len] = Int32(groups[len].count)
            for b in groups[len] {
                b.withUnsafeBufferPointer { bp in
                    if let p = bp.baseAddress, b.count > 0 { memcpy(bytesPtr + off, p, b.count) }
                }
                off += b.count
            }
        }
        bytes = bytesPtr
        starts = startsPtr
        counts = countsPtr
    }

    deinit {
        bytes.deallocate()
        starts.deallocate()
        counts.deallocate()
    }
}

indirect enum CNode {
    case any
    case and([CNode])
    case or([CNode])
    case not(CNode)
    case folderOnly
    case fileOnly
    case extIn(ExtSet)
    case contains(Needle, caseSensitive: Bool, onPath: Bool)
    case wholeWord(Needle, caseSensitive: Bool, onPath: Bool)
    case content(Needle)
    case like(LikePattern, onPath: Bool)
    case glob(GlobPattern, onPath: Bool)
    case namePrefix(Needle)
    case nameSuffix(Needle)
    case pathPrefix(Needle)
    case dirEquals(Needle)
    case size(RangeCond)
    case time(TimeCond)
    case nameLen(CmpOp, Int)
    case dupe(DupeKind)
    case regex(NSRegularExpression, onPath: Bool)
}

struct CompiledQuery {
    var limit: Int = 5000
    var unsupported: [String] = []
    var error: String? = nil
}

func cParseUnitValue(_ s: String) -> Double? {
    let str = s.trimmingCharacters(in: .whitespaces)
    let units: [(String, Double)] = [("bytes", 1), ("gb", Double(1 << 30)), ("g", Double(1 << 30)),
                                     ("mb", Double(1 << 20)), ("m", Double(1 << 20)),
                                     ("kb", Double(1 << 10)), ("k", Double(1 << 10)), ("b", 1)]
    for (u, m) in units {
        if str.hasSuffix(u), let v = Double(str.dropLast(u.count)) {
            return v * m
        }
    }
    return Double(str)
}

func cSplitOp(_ s: String) -> (op: String, rest: String) {
    for p in [">=", "<=", ">", "<", "="] {
        if s.hasPrefix(p) { return (p, String(s.dropFirst(p.count))) }
    }
    return ("=", s)
}

func cCompare(_ op: CmpOp, _ a: Int, _ b: Int) -> Bool {
    switch op {
    case .eq: return a == b
    case .gt: return a > b
    case .ge: return a >= b
    case .lt: return a < b
    case .le: return a <= b
    }
}

func cCompileTerm(_ t: String, options: SearchOptions, cq: inout CompiledQuery) -> CNode {
    let hasWildcard = t.contains("*") || t.contains("?")
    if options.matchCase {
        let onPath = options.matchPath
        if hasWildcard {
            let pat = options.wildcardWholeName ? t : "*" + t + "*"
            return .glob(GlobPattern(pat), onPath: onPath)
        }
        let nd = Needle(Array(t.utf8))
        if options.wholeWord {
            return .wholeWord(nd, caseSensitive: true, onPath: onPath)
        }
        return .contains(nd, caseSensitive: true, onPath: onPath)
    }
    let lower = t.lowercased()
    if hasWildcard {
        let pat = wildcardPattern(lower)
        if options.wildcardWholeName {
            return .like(LikePattern(pat), onPath: options.matchPath)
        }
        return .like(LikePattern("%" + pat + "%"), onPath: options.matchPath)
    }
    let nd = Needle(Array(lower.utf8))
    if options.wholeWord {
        return .wholeWord(nd, caseSensitive: false, onPath: options.matchPath)
    }
    return .contains(nd, caseSensitive: false, onPath: options.matchPath)
}

func escapeGlobLiteral(_ s: String) -> String {
    var out = ""
    for ch in s {
        if ch == "*" || ch == "?" || ch == "[" || ch == "]" { out.append("["); out.append(ch); out.append("]") }
        else { out.append(ch) }
    }
    return out
}

func cCompileFunction(_ name: String, _ arg: String, options: SearchOptions, cq: inout CompiledQuery) -> CNode {
    switch name {
    case "ext":
        let exts = arg.lowercased().split(separator: ";").map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }.filter { !$0.isEmpty }
        return exts.isEmpty ? .any : .extIn(ExtSet(exts))
    case "doc": return .extIn(ExtSet(presetDocExts))
    case "pic": return .extIn(ExtSet(presetPicExts))
    case "audio": return .extIn(ExtSet(presetAudioExts))
    case "video": return .extIn(ExtSet(presetVideoExts))
    case "zip": return .extIn(ExtSet(presetZipExts))
    case "exe": return .extIn(ExtSet(presetExeExts))
    case "file", "files": return .fileOnly
    case "folder", "folders": return .folderOnly
    case "size":
        let s = arg.lowercased()
        var r = RangeCond()
        switch s {
        case "empty": r.hasLo = true; r.lo = 0; r.loInc = true; r.hasHi = true; r.hi = 0; r.hiInc = true; return .size(r)
        case "tiny": r.hasLo = true; r.lo = 0; r.loInc = false; r.hasHi = true; r.hi = 10 * 1024; r.hiInc = true; return .size(r)
        case "small": r.hasLo = true; r.lo = 10 * 1024; r.loInc = false; r.hasHi = true; r.hi = 100 * 1024; r.hiInc = true; return .size(r)
        case "medium": r.hasLo = true; r.lo = 100 * 1024; r.loInc = false; r.hasHi = true; r.hi = 1024 * 1024; r.hiInc = true; return .size(r)
        case "large": r.hasLo = true; r.lo = 1024 * 1024; r.loInc = false; r.hasHi = true; r.hi = 16 * 1024 * 1024; r.hiInc = true; return .size(r)
        case "huge": r.hasLo = true; r.lo = 16 * 1024 * 1024; r.loInc = false; r.hasHi = true; r.hi = 128 * 1024 * 1024; r.hiInc = true; return .size(r)
        case "gigantic": r.hasLo = true; r.lo = 128 * 1024 * 1024; r.loInc = false; return .size(r)
        default: break
        }
        if let rng = s.range(of: "..") {
            if let lo = cParseUnitValue(String(s[..<rng.lowerBound])), let hi = cParseUnitValue(String(s[rng.upperBound...])) {
                r.hasLo = true; r.lo = Int64(lo); r.loInc = true
                r.hasHi = true; r.hi = Int64(hi); r.hiInc = true
                return .size(r)
            }
        }
        let (op, rest) = cSplitOp(s)
        if let v = cParseUnitValue(rest) {
            let iv = Int64(v)
            switch op {
            case ">": r.hasLo = true; r.lo = iv; r.loInc = false
            case ">=": r.hasLo = true; r.lo = iv; r.loInc = true
            case "<": r.hasHi = true; r.hi = iv; r.hiInc = false
            case "<=": r.hasHi = true; r.hi = iv; r.hiInc = true
            default: r.hasLo = true; r.lo = iv; r.loInc = true; r.hasHi = true; r.hi = iv; r.hiInc = true
            }
            return .size(r)
        }
        cq.unsupported.append("size:\(arg)")
        return .any
    case "dm", "dc":
        if let rng = parseDateArg(arg) {
            return .time(TimeCond(useCtime: name == "dc", lo: rng.0, hi: rng.1))
        }
        cq.unsupported.append("\(name):\(arg)")
        return .any
    case "len":
        let (op, rest) = cSplitOp(arg)
        if let v = Int(rest) {
            let cOp: CmpOp
            switch op {
            case ">": cOp = .gt
            case ">=": cOp = .ge
            case "<": cOp = .lt
            case "<=": cOp = .le
            default: cOp = .eq
            }
            return .nameLen(cOp, v)
        }
        cq.unsupported.append("len:\(arg)")
        return .any
    case "startwith":
        if options.matchCase {
            return .glob(GlobPattern(escapeGlobLiteral(arg) + "*"), onPath: false)
        }
        return .namePrefix(Needle(Array(arg.lowercased().utf8)))
    case "endwith":
        if options.matchCase {
            return .glob(GlobPattern("*" + escapeGlobLiteral(arg)), onPath: false)
        }
        return .nameSuffix(Needle(Array(arg.lowercased().utf8)))
    case "parent", "infolder":
        let p = normalizePathArg(arg)
        return .pathPrefix(Needle(Array((p + "/").utf8)))
    case "nosubfolders":
        let p = normalizePathArg(arg)
        return .dirEquals(Needle(Array(p.utf8)))
    case "dupe": return .dupe(.name)
    case "namepartdupe": return .dupe(.namePart)
    case "sizedupe": return .dupe(.size)
    case "count":
        if let n = Int(arg), n > 0 { cq.limit = min(n, 5000) }
        return .any
    case "content":
        return .content(Needle(Array(arg.lowercased().utf8)))
    default:
        cq.unsupported.append("\(name):")
        return .any
    }
}

func isAnyNode(_ n: CNode) -> Bool {
    if case .any = n { return true }
    return false
}

func cCompileNode(_ node: Node, options: SearchOptions, cq: inout CompiledQuery) -> CNode {
    switch node {
    case .and(let kids):
        var parts: [CNode] = []
        for k in kids {
            let c = cCompileNode(k, options: options, cq: &cq)
            if !isAnyNode(c) { parts.append(c) }
        }
        if parts.isEmpty { return .any }
        return parts.count == 1 ? parts[0] : .and(parts)
    case .or(let kids):
        var parts: [CNode] = []
        for k in kids {
            let c = cCompileNode(k, options: options, cq: &cq)
            if isAnyNode(c) { return .any }
            parts.append(c)
        }
        if parts.isEmpty { return .any }
        return parts.count == 1 ? parts[0] : .or(parts)
    case .not(let k):
        return .not(cCompileNode(k, options: options, cq: &cq))
    case .term(let t):
        return cCompileTerm(t, options: options, cq: &cq)
    case .fn(let name, let arg):
        return cCompileFunction(name, arg, options: options, cq: &cq)
    }
}

func cDupesUsed(_ n: CNode, _ out: inout (Bool, Bool, Bool)) {
    switch n {
    case .any, .folderOnly, .fileOnly, .extIn, .contains, .wholeWord, .content, .like, .glob,
         .namePrefix, .nameSuffix, .pathPrefix, .dirEquals, .size, .time, .nameLen, .regex:
        break
    case .and(let kids), .or(let kids):
        for k in kids { cDupesUsed(k, &out) }
    case .not(let k):
        cDupesUsed(k, &out)
    case .dupe(let kind):
        switch kind {
        case .name: out.0 = true
        case .namePart: out.1 = true
        case .size: out.2 = true
        }
    }
}

// MARK: - Runtime evaluation helpers

final class DupeSets {
    var names: Set<String>? = nil
    var nameParts: Set<String>? = nil
    var sizes: Set<Int64>? = nil
}

final class Scratch {
    var pathBuf: [UInt8] = []
    var scalars: [Unicode.Scalar] = []
}

final class SearchRuntime {
    let dirMeta: UnsafePointer<DirMeta>
    let dirOrig: UnsafePointer<UInt8>
    let dirLc: UnsafePointer<UInt8>
    let dupe: DupeSets?

    init(dirMeta: UnsafePointer<DirMeta>, dirOrig: UnsafePointer<UInt8>, dirLc: UnsafePointer<UInt8>, dupe: DupeSets?) {
        self.dirMeta = dirMeta
        self.dirOrig = dirOrig
        self.dirLc = dirLc
        self.dupe = dupe
    }
}

@inline(__always) func decodeUTF8Scalars(_ p: UnsafePointer<UInt8>, _ len: Int, _ out: inout [Unicode.Scalar]) {
    out.removeAll(keepingCapacity: true)
    var i = 0
    while i < len {
        let b0 = p[i]
        if b0 < 0x80 {
            out.append(Unicode.Scalar(b0))
            i += 1
        } else if b0 >= 0xC0 && b0 < 0xE0 && i + 1 < len {
            let cp = (UInt32(b0 & 0x1F) << 6) | UInt32(p[i + 1] & 0x3F)
            out.append(Unicode.Scalar(cp) ?? Unicode.Scalar(0xFFFD)!)
            i += 2
        } else if b0 >= 0xE0 && b0 < 0xF0 && i + 2 < len {
            let cp = (UInt32(b0 & 0x0F) << 12) | (UInt32(p[i + 1] & 0x3F) << 6) | UInt32(p[i + 2] & 0x3F)
            out.append(Unicode.Scalar(cp) ?? Unicode.Scalar(0xFFFD)!)
            i += 3
        } else if b0 >= 0xF0 && i + 3 < len {
            let cp = (UInt32(b0 & 0x07) << 18) | (UInt32(p[i + 1] & 0x3F) << 12) | (UInt32(p[i + 2] & 0x3F) << 6) | UInt32(p[i + 3] & 0x3F)
            out.append(Unicode.Scalar(cp) ?? Unicode.Scalar(0xFFFD)!)
            i += 4
        } else {
            out.append(Unicode.Scalar(0xFFFD)!)
            i += 1
        }
    }
}

func likeMatch(_ pat: LikePattern, _ text: [Unicode.Scalar]) -> Bool {
    let toks = pat.toks
    let pn = pat.n
    let tn = text.count
    var ti = 0
    var pi = 0
    var starP = -1
    var starT = 0
    while ti < tn {
        if pi < pn {
            let t = toks[pi]
            if t == -1 {
                pi += 1
                ti += 1
                continue
            }
            if t >= 0 && t == Int32(text[ti].value) {
                pi += 1
                ti += 1
                continue
            }
            if t == -2 {
                starP = pi
                starT = ti
                pi += 1
                continue
            }
        }
        if starP >= 0 {
            pi = starP + 1
            starT += 1
            if starT > tn { return false }
            ti = starT
            continue
        }
        return false
    }
    while pi < pn && toks[pi] == -2 { pi += 1 }
    return pi == pn
}

func globMatch(_ pat: GlobPattern, _ text: [Unicode.Scalar]) -> Bool {
    let toks = pat.toks
    let pn = toks.count
    let tn = text.count
    var ti = 0
    var pi = 0
    var starP = -1
    var starT = 0
    func tokenMatches(_ tok: GlobPattern.Tok, _ sc: Unicode.Scalar) -> Bool {
        switch tok {
        case .any: return true
        case .lit(let v): return v == sc.value
        case .cls(let cc):
            var hit = false
            for (lo, hi) in cc.ranges where sc.value >= lo && sc.value <= hi { hit = true; break }
            return cc.negated ? !hit : hit
        case .star: return true
        }
    }
    while ti < tn {
        if pi < pn {
            if case .star = toks[pi] {
                starP = pi
                starT = ti
                pi += 1
                continue
            }
            if tokenMatches(toks[pi], text[ti]) {
                pi += 1
                ti += 1
                continue
            }
        }
        if starP >= 0 {
            pi = starP + 1
            starT += 1
            if starT > tn { return false }
            ti = starT
            continue
        }
        return false
    }
    while pi < pn {
        if case .star = toks[pi] { pi += 1 } else { break }
    }
    return pi == pn
}

@inline(__always) func buildPathLC(_ e: IndexEntry, _ rt: SearchRuntime, _ nameP: UnsafePointer<UInt8>, _ lcP: UnsafePointer<UInt8>, _ scratch: Scratch) -> (UnsafePointer<UInt8>, Int) {
    let dm = rt.dirMeta[Int(e.dirID)]
    let dlen = Int(dm.lcLen)
    scratch.pathBuf.removeAll(keepingCapacity: true)
    scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: rt.dirLc + Int(dm.lcOff), count: dlen))
    if dlen == 0 || scratch.pathBuf[scratch.pathBuf.count - 1] != 0x2F {
        scratch.pathBuf.append(0x2F)
    }
    scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: lcP + Int(e.lcOff), count: Int(e.lcLen)))
    return scratch.pathBuf.withUnsafeBufferPointer { ($0.baseAddress!, $0.count) }
}

func fullPathForEntry(_ e: IndexEntry, _ nameP: UnsafePointer<UInt8>, _ rt: SearchRuntime) -> String {
    let dm = rt.dirMeta[Int(e.dirID)]
    let dir = stringFromBytes(rt.dirOrig + Int(dm.origOff), Int(dm.origLen))
    let name = stringFromBytes(nameP + Int(e.nameOff), Int(e.nameLen))
    return dir == "/" ? "/" + name : dir + "/" + name
}

// Flat compiled predicate program: evaluation touches only raw memory (no ARC traffic).

let K_ANY: Int32 = 0
let K_AND: Int32 = 1
let K_OR: Int32 = 2
let K_NOT: Int32 = 3
let K_FOLDER: Int32 = 4
let K_FILE: Int32 = 5
let K_EXT: Int32 = 6
let K_CONTAINS: Int32 = 7
let K_LIKE: Int32 = 8
let K_GLOB: Int32 = 9
let K_PREFIX: Int32 = 10
let K_SUFFIX: Int32 = 11
let K_PATHPREFIX: Int32 = 12
let K_DIREQUALS: Int32 = 13
let K_SIZE: Int32 = 14
let K_TIME: Int32 = 15
let K_NAMELEN: Int32 = 16
let K_DUPE: Int32 = 17
let K_REGEX: Int32 = 18
let K_WHOLEWORD: Int32 = 19
let K_CONTENT: Int32 = 20

struct CGNode {
    var kind: Int32 = 0
    var aux: Int32 = 0
    var a: Int32 = 0
    var b: Int32 = 0
    var ptr: UnsafeMutableRawPointer? = nil
    var lo: Int64 = 0
    var hi: Int64 = 0
}

struct ExtRaw {
    var bytes: UnsafeMutablePointer<UInt8>
    var starts: UnsafeMutablePointer<Int32>
    var counts: UnsafeMutablePointer<Int32>
}

final class CGProgram {
    let nodesPtr: UnsafeMutablePointer<CGNode>
    let kidsPtr: UnsafeMutablePointer<Int32>
    let extRawsPtr: UnsafeMutablePointer<ExtRaw>
    let rootIdx: Int32
    let keepers: [AnyObject]
    let dupeName: Bool
    let dupeNamePart: Bool
    let dupeSize: Bool
    var hasContent: Bool

    init(root: CNode) {
        var nodes: [CGNode] = []
        var kidsPool: [Int32] = []
        var exts: [ExtRaw] = []
        var keep: [AnyObject] = []
        var dName = false
        var dNamePart = false
        var dSize = false
        var hasContent = false

        func emit(_ n: CNode) -> Int32 {
            switch n {
            case .any:
                nodes.append(CGNode(kind: K_ANY))
                return Int32(nodes.count - 1)
            case .and(let ks):
                var ids: [Int32] = []
                ids.reserveCapacity(ks.count)
                for k in ks { ids.append(emit(k)) }
                let start = Int32(kidsPool.count)
                kidsPool.append(contentsOf: ids)
                nodes.append(CGNode(kind: K_AND, aux: 0, a: start, b: Int32(ids.count)))
                return Int32(nodes.count - 1)
            case .or(let ks):
                var ids: [Int32] = []
                ids.reserveCapacity(ks.count)
                for k in ks { ids.append(emit(k)) }
                let start = Int32(kidsPool.count)
                kidsPool.append(contentsOf: ids)
                nodes.append(CGNode(kind: K_OR, aux: 0, a: start, b: Int32(ids.count)))
                return Int32(nodes.count - 1)
            case .not(let k):
                let child = emit(k)
                nodes.append(CGNode(kind: K_NOT, aux: 0, a: child, b: 0))
                return Int32(nodes.count - 1)
            case .folderOnly:
                nodes.append(CGNode(kind: K_FOLDER))
                return Int32(nodes.count - 1)
            case .fileOnly:
                nodes.append(CGNode(kind: K_FILE))
                return Int32(nodes.count - 1)
            case .extIn(let set):
                let raw = ExtRaw(bytes: set.bytes, starts: set.starts, counts: set.counts)
                exts.append(raw)
                keep.append(set)
                nodes.append(CGNode(kind: K_EXT, aux: 0, a: Int32(exts.count - 1), b: 0))
                return Int32(nodes.count - 1)
            case .contains(let nd, let cs, let onPath):
                keep.append(nd)
                var node = CGNode(kind: K_CONTAINS)
                node.aux = (cs ? 1 : 0) | (onPath ? 2 : 0)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .wholeWord(let nd, let cs, let onPath):
                keep.append(nd)
                var node = CGNode(kind: K_WHOLEWORD)
                node.aux = (cs ? 1 : 0) | (onPath ? 2 : 0)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .content(let nd):
                keep.append(nd)
                hasContent = true
                var node = CGNode(kind: K_CONTENT)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .like(let pat, let onPath):
                keep.append(pat)
                var node = CGNode(kind: K_LIKE)
                node.aux = onPath ? 1 : 0
                node.ptr = Unmanaged.passUnretained(pat).toOpaque()
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .glob(let pat, let onPath):
                keep.append(pat)
                var node = CGNode(kind: K_GLOB)
                node.aux = onPath ? 1 : 0
                node.ptr = Unmanaged.passUnretained(pat).toOpaque()
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .namePrefix(let nd):
                keep.append(nd)
                var node = CGNode(kind: K_PREFIX)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .nameSuffix(let nd):
                keep.append(nd)
                var node = CGNode(kind: K_SUFFIX)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .pathPrefix(let nd):
                keep.append(nd)
                var node = CGNode(kind: K_PATHPREFIX)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .dirEquals(let nd):
                keep.append(nd)
                var node = CGNode(kind: K_DIREQUALS)
                node.a = Int32(nd.count)
                node.ptr = UnsafeMutableRawPointer(nd.ptr)
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .size(let r):
                var node = CGNode(kind: K_SIZE)
                node.aux = (r.hasLo ? 1 : 0) | (r.loInc ? 2 : 0) | (r.hasHi ? 4 : 0) | (r.hiInc ? 8 : 0)
                node.lo = r.lo
                node.hi = r.hi
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .time(let t):
                var node = CGNode(kind: K_TIME)
                node.aux = t.useCtime ? 1 : 0
                node.lo = t.lo
                node.hi = t.hi
                nodes.append(node)
                return Int32(nodes.count - 1)
            case .nameLen(let op, let value):
                var code: Int32 = 0
                switch op {
                case .eq: code = 0
                case .gt: code = 1
                case .ge: code = 2
                case .lt: code = 3
                case .le: code = 4
                }
                nodes.append(CGNode(kind: K_NAMELEN, aux: code, a: Int32(value), b: 0))
                return Int32(nodes.count - 1)
            case .dupe(let kind):
                var code: Int32 = 0
                switch kind {
                case .name: code = 0; dName = true
                case .namePart: code = 1; dNamePart = true
                case .size: code = 2; dSize = true
                }
                nodes.append(CGNode(kind: K_DUPE, aux: code, a: 0, b: 0))
                return Int32(nodes.count - 1)
            case .regex(let re, let onPath):
                keep.append(re)
                var node = CGNode(kind: K_REGEX)
                node.aux = onPath ? 1 : 0
                node.ptr = Unmanaged.passUnretained(re).toOpaque()
                nodes.append(node)
                return Int32(nodes.count - 1)
            }
        }

        let rootIndex = emit(root)
        nodesPtr = UnsafeMutablePointer<CGNode>.allocate(capacity: max(1, nodes.count))
        for i in 0..<nodes.count { nodesPtr[i] = nodes[i] }
        kidsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: max(1, kidsPool.count))
        for i in 0..<kidsPool.count { kidsPtr[i] = kidsPool[i] }
        extRawsPtr = UnsafeMutablePointer<ExtRaw>.allocate(capacity: max(1, exts.count))
        for i in 0..<exts.count { extRawsPtr[i] = exts[i] }
        rootIdx = rootIndex
        keepers = keep
        dupeName = dName
        dupeNamePart = dNamePart
        dupeSize = dSize
        self.hasContent = hasContent
    }

    deinit {
        nodesPtr.deallocate()
        kidsPtr.deallocate()
        extRawsPtr.deallocate()
    }
}

@inline(__always) func evalCG(_ nodes: UnsafePointer<CGNode>, _ kids: UnsafePointer<Int32>,
                             _ exts: UnsafePointer<ExtRaw>, _ idx: Int32,
                             _ e: IndexEntry, _ rt: SearchRuntime,
                             _ nameP: UnsafePointer<UInt8>, _ lcP: UnsafePointer<UInt8>,
                             _ scratch: Scratch) -> Bool {
    let n = nodes[Int(idx)]
    switch n.kind {
    case K_ANY:
        return true
    case K_AND:
        let start = Int(n.a)
        let cnt = Int(n.b)
        var i = 0
        while i < cnt {
            if !evalCG(nodes, kids, exts, kids[start + i], e, rt, nameP, lcP, scratch) { return false }
            i += 1
        }
        return true
    case K_OR:
        let start = Int(n.a)
        let cnt = Int(n.b)
        var i = 0
        while i < cnt {
            if evalCG(nodes, kids, exts, kids[start + i], e, rt, nameP, lcP, scratch) { return true }
            i += 1
        }
        return false
    case K_NOT:
        return !evalCG(nodes, kids, exts, n.a, e, rt, nameP, lcP, scratch)
    case K_FOLDER:
        return e.isDir
    case K_FILE:
        return !e.isDir
    case K_EXT:
        if e.isDir || e.extStart == 0xFFFF { return false }
        let extLen = Int(e.lcLen) - Int(e.extStart)
        if extLen <= 0 || extLen >= ExtSet.bucketCount { return false }
        let er = exts[Int(n.a)]
        let c = Int(er.counts[extLen])
        if c == 0 { return false }
        let base = UnsafePointer(er.bytes) + Int(er.starts[extLen])
        let p = lcP + Int(e.lcOff) + Int(e.extStart)
        var i = 0
        while i < c {
            if memcmp(p, base + i * extLen, extLen) == 0 { return true }
            i += 1
        }
        return false
    case K_CONTAINS:
        let needleP = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        let cs = (n.aux & 1) != 0
        let onPath = (n.aux & 2) != 0
        let src = cs ? nameP : lcP
        let off = cs ? Int(e.nameOff) : Int(e.lcOff)
        let len = cs ? Int(e.nameLen) : Int(e.lcLen)
        if !onPath {
            return bytesContains(src + off, len, needleP, nl)
        }
        let dm = rt.dirMeta[Int(e.dirID)]
        scratch.pathBuf.removeAll(keepingCapacity: true)
        let dirBase = cs ? rt.dirOrig : rt.dirLc
        let doff = cs ? Int(dm.origOff) : Int(dm.lcOff)
        let dlen = cs ? Int(dm.origLen) : Int(dm.lcLen)
        scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: dirBase + doff, count: dlen))
        if dlen == 0 || scratch.pathBuf[scratch.pathBuf.count - 1] != 0x2F {
            scratch.pathBuf.append(0x2F)
        }
        scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: src + off, count: len))
        return scratch.pathBuf.withUnsafeBufferPointer { buf in
            bytesContains(buf.baseAddress!, buf.count, needleP, nl)
        }
    case K_WHOLEWORD:
        let needleP = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        let cs = (n.aux & 1) != 0
        let onPath = (n.aux & 2) != 0
        let needle = stringFromBytes(needleP, nl)
        let hay: String
        if onPath {
            if cs {
                hay = fullPathForEntry(e, nameP, rt)
            } else {
                let r = buildPathLC(e, rt, nameP, lcP, scratch)
                hay = stringFromBytes(r.0, r.1)
            }
        } else if cs {
            hay = stringFromBytes(nameP + Int(e.nameOff), Int(e.nameLen))
        } else {
            hay = stringFromBytes(lcP + Int(e.lcOff), Int(e.lcLen))
        }
        return containsWholeWord(hay, needle)
    case K_CONTENT:
        if e.isDir { return false }
        let needleP = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let needle = stringFromBytes(needleP, Int(n.a))
        return fileContains(path: fullPathForEntry(e, nameP, rt), needle: needle)
    case K_LIKE:
        let pat = Unmanaged<LikePattern>.fromOpaque(n.ptr!).takeUnretainedValue()
        let tp: UnsafePointer<UInt8>
        let tl: Int
        if (n.aux & 1) != 0 {
            let r = buildPathLC(e, rt, nameP, lcP, scratch)
            tp = r.0; tl = r.1
        } else {
            tp = lcP + Int(e.lcOff); tl = Int(e.lcLen)
        }
        decodeUTF8Scalars(tp, tl, &scratch.scalars)
        return likeMatch(pat, scratch.scalars)
    case K_GLOB:
        let pat = Unmanaged<GlobPattern>.fromOpaque(n.ptr!).takeUnretainedValue()
        if (n.aux & 1) != 0 {
            let dm = rt.dirMeta[Int(e.dirID)]
            scratch.pathBuf.removeAll(keepingCapacity: true)
            let dlen = Int(dm.origLen)
            scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: rt.dirOrig + Int(dm.origOff), count: dlen))
            if dlen == 0 || scratch.pathBuf[scratch.pathBuf.count - 1] != 0x2F { scratch.pathBuf.append(0x2F) }
            scratch.pathBuf.append(contentsOf: UnsafeBufferPointer(start: nameP + Int(e.nameOff), count: Int(e.nameLen)))
            scratch.pathBuf.withUnsafeBufferPointer { buf in
                decodeUTF8Scalars(buf.baseAddress!, buf.count, &scratch.scalars)
            }
        } else {
            decodeUTF8Scalars(nameP + Int(e.nameOff), Int(e.nameLen), &scratch.scalars)
        }
        return globMatch(pat, scratch.scalars)
    case K_PREFIX:
        let nd = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        if nl > Int(e.lcLen) { return false }
        return memcmp(lcP + Int(e.lcOff), nd, nl) == 0
    case K_SUFFIX:
        let nd = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        let len = Int(e.lcLen)
        if nl > len { return false }
        return memcmp(lcP + Int(e.lcOff) + len - nl, nd, nl) == 0
    case K_PATHPREFIX:
        let nd = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        let dm = rt.dirMeta[Int(e.dirID)]
        let dlen = Int(dm.lcLen)
        let dptr = rt.dirLc + Int(dm.lcOff)
        let plen = nl - 1
        if plen < 0 { return true }
        if dlen == plen { return memcmp(dptr, nd, plen) == 0 }
        if dlen >= nl { return memcmp(dptr, nd, nl) == 0 }
        return false
    case K_DIREQUALS:
        let nd = n.ptr!.assumingMemoryBound(to: UInt8.self)
        let nl = Int(n.a)
        let dm = rt.dirMeta[Int(e.dirID)]
        if Int(dm.lcLen) != nl { return false }
        return memcmp(rt.dirLc + Int(dm.lcOff), nd, nl) == 0
    case K_SIZE:
        if e.isDir { return false }
        let s = e.size
        if (n.aux & 1) != 0 {
            if (n.aux & 2) != 0 { if s < n.lo { return false } } else if s <= n.lo { return false }
        }
        if (n.aux & 4) != 0 {
            if (n.aux & 8) != 0 { if s > n.hi { return false } } else if s >= n.hi { return false }
        }
        return true
    case K_TIME:
        let v = (n.aux & 1) != 0 ? e.ctime : e.mtime
        return v >= n.lo && v < n.hi
    case K_NAMELEN:
        let len = stringFromBytes(nameP + Int(e.nameOff), Int(e.nameLen)).count
        let v = Int(n.a)
        switch n.aux {
        case 0: return len == v
        case 1: return len > v
        case 2: return len >= v
        case 3: return len < v
        case 4: return len <= v
        default: return false
        }
    case K_DUPE:
        guard let ds = rt.dupe else { return false }
        if n.aux == 0 {
            let s = stringFromBytes(lcP + Int(e.lcOff), Int(e.lcLen))
            return ds.names?.contains(s) ?? false
        } else if n.aux == 1 {
            let len = Int(e.lcLen)
            let p = lcP + Int(e.lcOff)
            var cut = len
            var i = 1
            while i < len {
                if p[i] == 0x2E { cut = i; break }
                i += 1
            }
            let s = stringFromBytes(p, cut)
            return ds.nameParts?.contains(s) ?? false
        } else {
            if e.isDir || e.size <= 0 { return false }
            return ds.sizes?.contains(e.size) ?? false
        }
    case K_REGEX:
        let re = Unmanaged<AnyObject>.fromOpaque(n.ptr!).takeUnretainedValue() as! NSRegularExpression
        let s: String
        if (n.aux & 1) != 0 {
            s = fullPathForEntry(e, nameP, rt)
        } else {
            s = stringFromBytes(nameP + Int(e.nameOff), Int(e.nameLen))
        }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re.firstMatch(in: s, options: [], range: range) != nil
    default:
        return false
    }
}

// MARK: - Search pointers & scanning

struct SearchPointers {
    var entries: UnsafePointer<IndexEntry>?
    var entryCount: Int
    var nameBlob: UnsafePointer<UInt8>?
    var lcBlob: UnsafePointer<UInt8>?
    var delta: UnsafePointer<IndexEntry>?
    var deltaCount: Int
    var deltaNameBlob: UnsafePointer<UInt8>?
    var deltaLcBlob: UnsafePointer<UInt8>?
    var dirMeta: UnsafePointer<DirMeta>?
    var dirOrig: UnsafePointer<UInt8>?
    var dirLc: UnsafePointer<UInt8>?
}

// MARK: - Database facade

final class Database {
    let path: String
    private let writable: Bool
    private let lock = NSRecursiveLock()
    private let saveLock = NSLock()
    private var data = IndexData()
    private var metaDict: [String: String] = [:]
    private var dirty = false
    private var saveScheduled = false
    private var indexedRoots: Set<String> = []
    private let saveQueue = DispatchQueue(label: "velafind.snapshot-save", qos: .utility)

    init(path: String, readOnly: Bool = false) throws {
        self.path = path
        self.writable = !readOnly
        if let loaded = SnapshotFile.load(path) {
            self.data = loaded.0
            self.metaDict = loaded.1
        }
    }

    func ensureSchema() {}

    func setIndexRoots(_ roots: [String]) {
        indexedRoots = Set(roots.map { r -> String in
            var p = r
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        })
    }

    func close() {
        lock.lock()
        let needSave = writable && dirty
        lock.unlock()
        if needSave { save() }
    }

    func count() -> Int {
        lock.lock(); defer { lock.unlock() }
        return data.liveCount
    }

    func meta(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return metaDict[key]
    }

    func setMeta(_ key: String, _ value: String) {
        lock.lock()
        metaDict[key] = value
        dirty = true
        lock.unlock()
    }

    // MARK: Save / compact

    func save() {
        guard writable else { return }
        saveLock.lock()
        defer { saveLock.unlock() }
        lock.lock()
        let copy = SnapshotCopy(entries: data.entries, nameBlob: data.nameBlob, lcBlob: data.lcBlob,
                                dirs: data.dirs, delta: data.delta, deltaNameBlob: data.deltaNameBlob,
                                deltaLcBlob: data.deltaLcBlob, meta: metaDict, version: data.version)
        dirty = false
        lock.unlock()

        let compact = SnapshotFile.compact(copy)
        let ok = SnapshotFile.write(compact, meta: copy.meta, to: path)

        lock.lock()
        if ok {
            if data.version == copy.version {
                data = compact
            } else {
                dirty = true
            }
        } else {
            dirty = true
        }
        let needReschedule = dirty && !ok
        lock.unlock()
        if needReschedule { scheduleSave() }
    }

    private func scheduleSave() {
        guard writable else { return }
        lock.lock()
        dirty = true
        let already = saveScheduled
        if !already { saveScheduled = true }
        lock.unlock()
        if already { return }
        saveQueue.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.saveScheduled = false
            let need = self.dirty
            self.lock.unlock()
            if need { self.save() }
        }
    }

    private func compactLocked() {
        let copy = SnapshotCopy(entries: data.entries, nameBlob: data.nameBlob, lcBlob: data.lcBlob,
                                dirs: data.dirs, delta: data.delta, deltaNameBlob: data.deltaNameBlob,
                                deltaLcBlob: data.deltaLcBlob, meta: metaDict, version: data.version)
        data = SnapshotFile.compact(copy)
    }

    // MARK: Rebuild

    func rebuild(roots: [String], progress: @escaping (Int) -> Void) -> Int {
        setIndexRoots(roots)
        let newData = IndexScanner.scan(roots: roots, progress: progress)
        lock.lock()
        data = newData
        data.version += 1
        dirty = true
        let c = data.liveCount
        lock.unlock()
        return c
    }

    // MARK: Query

    func search(_ raw: String, options: SearchOptions, filterExts: [String]?, foldersOnly: Bool) -> SearchOutcome {
        lock.lock()
        defer { lock.unlock() }
        return searchLocked(raw, options: options, filterExts: filterExts, foldersOnly: foldersOnly)
    }

    private func searchLocked(_ raw: String, options: SearchOptions, filterExts: [String]?, foldersOnly: Bool) -> SearchOutcome {
        var outcome = SearchOutcome()
        var cq = CompiledQuery()
        var gateParts: [CNode] = []
        if foldersOnly { gateParts.append(.folderOnly) }
        if let exts = filterExts, !exts.isEmpty { gateParts.append(.extIn(ExtSet(exts))) }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var eff = options
        var useRegex = options.regex
        var regexPattern = trimmed
        var hasQuery = !trimmed.isEmpty

        if !useRegex && hasQuery {
            // Consume a leading modifier chain (e.g. case:path:regex:...) without
            // splitting the regular expression body on spaces.
            let chars = Array(trimmed)
            var scan = options
            var i = 0
            while i < chars.count {
                var j = i
                while j < chars.count && chars[j] != ":" && !chars[j].isWhitespace { j += 1 }
                guard j < chars.count, chars[j] == ":", j > i else { break }
                let name = String(chars[i..<j]).lowercased()
                guard modifierNames.contains(name) else { break }
                let after = j + 1
                var enterRegex = false
                switch name {
                case "case": scan.matchCase = true
                case "nocase": scan.matchCase = false
                case "path": scan.matchPath = true
                case "nopath": scan.matchPath = false
                case "wfn", "wholefilename": scan.wildcardWholeName = true
                case "nowfn", "nowholefilename": scan.wildcardWholeName = false
                case "wholeword", "ww": scan.wholeWord = true
                case "nowholeword", "noww": scan.wholeWord = false
                case "regex":
                    scan.regex = true
                    useRegex = true
                    regexPattern = String(chars[after...])
                    eff = scan
                    enterRegex = true
                case "noregex":
                    scan.regex = false
                default:
                    break
                }
                if enterRegex { break }
                i = after
            }
        }

        if useRegex {
            if !regexPattern.isEmpty {
                let pat = eff.matchCase ? regexPattern : "(?i)" + regexPattern
                if let re = try? NSRegularExpression(pattern: pat) {
                    gateParts.append(.regex(re, onPath: eff.matchPath))
                } else {
                    outcome.error = "invalid regex"
                    outcome.unsupported = []
                    return outcome
                }
            }
        } else if hasQuery {
            var parser = QueryParser(toks: lexQuery(trimmed), pos: 0, options: eff)
            let node = parser.parse()
            eff = parser.options
            if eff.regex {
                useRegex = true
                regexPattern = trimmed.replacingOccurrences(of: "regex:", with: "").trimmingCharacters(in: .whitespaces)
                if !regexPattern.isEmpty {
                    let pat = eff.matchCase ? regexPattern : "(?i)" + regexPattern
                    if let re = try? NSRegularExpression(pattern: pat) {
                        gateParts.append(.regex(re, onPath: eff.matchPath))
                    } else {
                        outcome.error = "invalid regex"
                        return outcome
                    }
                }
            } else if let n = node {
                let c = cCompileNode(n, options: eff, cq: &cq)
                if !isAnyNode(c) { gateParts.append(c) }
            }
        } else {
            hasQuery = false
        }
        outcome.unsupported = cq.unsupported
        if let err = cq.error {
            outcome.error = err
            return outcome
        }
        let root: CNode = gateParts.isEmpty ? .any : (gateParts.count == 1 ? gateParts[0] : .and(gateParts))
        let program = CGProgram(root: root)

        data.withPointers { sp in
            self.runSearchSP(sp: sp, program: program, cq: cq, outcome: &outcome)
        }
        return outcome
    }

    private func runSearchSP(sp: SearchPointers, program: CGProgram, cq: CompiledQuery, outcome: inout SearchOutcome) {
        let total = sp.entryCount
        let deltaCount = sp.deltaCount
        if total == 0 && deltaCount == 0 { return }
        guard let dirMeta = sp.dirMeta, let dirOrig = sp.dirOrig, let dirLc = sp.dirLc else { return }

        var dupeSets: DupeSets? = nil
        if program.dupeName || program.dupeNamePart || program.dupeSize {
            dupeSets = buildDupeSets(needName: program.dupeName, needNamePart: program.dupeNamePart, needSize: program.dupeSize, sp: sp)
        }
        let nodesP = UnsafePointer(program.nodesPtr)
        let kidsP = UnsafePointer(program.kidsPtr)
        let extsP = UnsafePointer(program.extRawsPtr)
        let rootIdx = program.rootIdx
        let rt = SearchRuntime(dirMeta: dirMeta, dirOrig: dirOrig, dirLc: dirLc, dupe: dupeSets)

        let cap = cq.limit + 1
        // content: reads files from disk, keep it single-threaded and simple.
        let needPost = program.hasContent

        let entriesP = sp.entries
        let nameP = sp.nameBlob
        let lcP = sp.lcBlob
        let deltaP = sp.delta
        let deltaNameP = sp.deltaNameBlob
        let deltaLcP = sp.deltaLcBlob

        var finalIDs: [Int32] = []
        finalIDs.reserveCapacity(min(cap, 8192))

        let useParallel = !needPost && total >= 60_000 && entriesP != nil && nameP != nil && lcP != nil
        if useParallel, let ep = entriesP, let np = nameP, let lp = lcP {
            let chunkCount = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
            let buf = UnsafeMutablePointer<Int32>.allocate(capacity: chunkCount * cap)
            let cnt = UnsafeMutablePointer<Int32>.allocate(capacity: chunkCount)
            cnt.initialize(repeating: 0, count: chunkCount)
            defer { buf.deallocate(); cnt.deallocate() }
            let chunkSize = (total + chunkCount - 1) / chunkCount
            let work: (Int) -> Void = { ci in
                let start = ci * chunkSize
                let end = min(total, start + chunkSize)
                if start >= end { cnt[ci] = 0; return }
                let scratch = Scratch()
                let baseIdx = ci * cap
                var c = 0
                var i = start
                while i < end {
                    let e = ep[i]
                    if !e.isDead {
                        if evalCG(nodesP, kidsP, extsP, rootIdx, e, rt, np, lp, scratch) {
                            buf[baseIdx + c] = Int32(i)
                            c += 1
                            if c >= cap { break }
                        }
                    }
                    i += 1
                }
                cnt[ci] = Int32(c)
            }
            if chunkCount == 1 {
                work(0)
            } else {
                DispatchQueue.concurrentPerform(iterations: chunkCount) { ci in work(ci) }
            }

            var deltaMatches: [Int32] = []
            if deltaCount > 0, let dp = deltaP, let dnp = deltaNameP, let dlp = deltaLcP {
                let scratch = Scratch()
                var j = 0
                while j < deltaCount && deltaMatches.count < cap {
                    let e = dp[j]
                    if evalCG(nodesP, kidsP, extsP, rootIdx, e, rt, dnp, dlp, scratch) {
                        deltaMatches.append(Int32(j))
                    }
                    j += 1
                }
            }

            var chunkCur = 0
            var offCur = 0
            func nextBaseID() -> Int32? {
                while chunkCur < chunkCount {
                    if Int(cnt[chunkCur]) > 0 && offCur < Int(cnt[chunkCur]) {
                        let v = buf[chunkCur * cap + offCur]
                        offCur += 1
                        return v
                    }
                    chunkCur += 1
                    offCur = 0
                }
                return nil
            }
            var dpos = 0
            while finalIDs.count < cap {
                let bid = nextBaseID()
                let did: Int32? = dpos < deltaMatches.count ? deltaMatches[dpos] : nil
                if bid == nil && did == nil { break }
                if let bid = bid, let did = did {
                    let be = ep[Int(bid)]
                    let de = deltaP![Int(did)]
                    let cmp = bytesCmp(lp + Int(be.lcOff), Int(be.lcLen),
                                       deltaLcP! + Int(de.lcOff), Int(de.lcLen))
                    if cmp <= 0 {
                        finalIDs.append(bid)
                    } else {
                        finalIDs.append(-did - 1)
                        dpos += 1
                    }
                } else if let bid = bid {
                    finalIDs.append(bid)
                } else if let did = did {
                    finalIDs.append(-did - 1)
                    dpos += 1
                }
            }
        } else {
            // Serial merged scan (handles post filters, small indexes, empty base)
            let scratch = Scratch()
            var bi = 0
            var di = 0
            let scratchUnused = scratch
            _ = scratchUnused
            while finalIDs.count < cap {
                while bi < total, let ep = entriesP, ep[bi].isDead { bi += 1 }
                if bi >= total && di >= deltaCount { break }
                var useBase = true
                if bi >= total || entriesP == nil { useBase = false }
                else if di >= deltaCount || deltaP == nil || deltaLcP == nil { useBase = true }
                else {
                    let be = entriesP![bi]
                    let de = deltaP![di]
                    let cmp = bytesCmp(lcP! + Int(be.lcOff), Int(be.lcLen),
                                       deltaLcP! + Int(de.lcOff), Int(de.lcLen))
                    useBase = cmp <= 0
                }
                var code: Int32
                var e: IndexEntry
                var srcName: UnsafePointer<UInt8>
                var srcLc: UnsafePointer<UInt8>
                if useBase {
                    e = entriesP![bi]
                    code = Int32(bi)
                    bi += 1
                    srcName = nameP!
                    srcLc = lcP!
                } else {
                    e = deltaP![di]
                    code = -Int32(di) - 1
                    di += 1
                    srcName = deltaNameP!
                    srcLc = deltaLcP!
                }
                guard evalCG(nodesP, kidsP, extsP, rootIdx, e, rt, srcName, srcLc, scratch) else { continue }
                finalIDs.append(code)
            }
        }

        if finalIDs.count >= cap {
            outcome.truncated = true
            finalIDs.removeLast()
        }

        var items: [FileItem] = []
        items.reserveCapacity(finalIDs.count)
        for code in finalIDs {
            let e: IndexEntry
            let nP: UnsafePointer<UInt8>
            if code >= 0 {
                e = entriesP![Int(code)]
                nP = nameP!
            } else {
                let j = Int(-code - 1)
                e = deltaP![j]
                nP = deltaNameP!
            }
            let dm = dirMeta[Int(e.dirID)]
            let dir = stringFromBytes(dirOrig + Int(dm.origOff), Int(dm.origLen))
            let name = stringFromBytes(nP + Int(e.nameOff), Int(e.nameLen))
            items.append(FileItem(name: name, dir: dir, size: e.size, mtime: e.mtime, isDir: e.isDir))
        }
        outcome.items = items
    }

    private func buildDupeSets(needName: Bool, needNamePart: Bool, needSize: Bool, sp: SearchPointers) -> DupeSets {
        let ds = DupeSets()
        var nameCounts: [String: Int]? = needName ? [:] : nil
        var partCounts: [String: Int]? = needNamePart ? [:] : nil
        var sizeCounts: [Int64: Int]? = needSize ? [:] : nil

        func visit(_ e: IndexEntry, _ lcP: UnsafePointer<UInt8>) {
            if needName {
                let s = stringFromBytes(lcP + Int(e.lcOff), Int(e.lcLen))
                nameCounts![s, default: 0] += 1
            }
            if needNamePart {
                let len = Int(e.lcLen)
                let p = lcP + Int(e.lcOff)
                var cut = len
                var i = 1
                while i < len {
                    if p[i] == 0x2E { cut = i; break }
                    i += 1
                }
                let s = stringFromBytes(p, cut)
                partCounts![s, default: 0] += 1
            }
            if needSize && !e.isDir && e.size > 0 {
                sizeCounts![e.size, default: 0] += 1
            }
        }

        if let ep = sp.entries, let lp = sp.lcBlob {
            var i = 0
            while i < sp.entryCount {
                let e = ep[i]
                if !e.isDead { visit(e, lp) }
                i += 1
            }
        }
        if let dp = sp.delta, let dlp = sp.deltaLcBlob {
            var i = 0
            while i < sp.deltaCount {
                visit(dp[i], dlp)
                i += 1
            }
        }
        if let nc = nameCounts {
            var s = Set<String>()
            for (k, v) in nc where v > 1 { s.insert(k) }
            ds.names = s
        }
        if let pc = partCounts {
            var s = Set<String>()
            for (k, v) in pc where v > 1 { s.insert(k) }
            ds.nameParts = s
        }
        if let sc = sizeCounts {
            var s = Set<Int64>()
            for (k, v) in sc where v > 1 { s.insert(k) }
            ds.sizes = s
        }
        return ds
    }

    // MARK: Incremental updates (FSEvents)

    @discardableResult
    func syncChanges(paths: [String]) -> Int {
        guard writable else { return 0 }
        lock.lock()
        var inserted = 0
        var touched = false
        for raw in paths {
            var path = raw
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            if path.isEmpty { continue }
            if isExcludedFromIndex(path) { continue }
            touched = true

            var stt = stat()
            if lstat(path, &stt) != 0 {
                // Removed: drop exact entry and, if it was a directory, its subtree.
                removePathAndDescendantsLocked(path)
                continue
            }
            let isDir = (stt.st_mode & S_IFMT) == S_IFDIR
            // The roots themselves are not stored in the index; individual child
            // events cover changes below them. Recursively scanning the home
            // directory on a root mtime event would stall for seconds.
            if isDir && indexedRoots.contains(path) { continue }

            let prev = removeExactLocked(path)
            if isDir {
                if prev.found && prev.wasDir {
                    // Metadata update of an already indexed directory: only refresh
                    // the directory entry itself; children have their own events.
                    inserted += insertSingleLocked(path, stt: stt, isDir: true)
                } else {
                    // Newly seen (or type-changed) directory: clear anything partial
                    // and scan this subtree to cover directory moves.
                    removeDescendantsLocked(path)
                    inserted += insertPathLocked(path)
                }
            } else {
                if prev.found && prev.wasDir { removeDescendantsLocked(path) }
                inserted += insertSingleLocked(path, stt: stt, isDir: false)
            }
        }
        if touched {
            data.version += 1
            metaDict["lastUpdate"] = "\(Int(Date().timeIntervalSince1970))"
            if data.deadCount + data.delta.count > 40_000 {
                compactLocked()
            }
        }
        lock.unlock()
        if touched { scheduleSave() }
        return inserted
    }

    private func baseLowerBound(_ nameLc: [UInt8]) -> Int {
        let n = data.entries.count
        if n == 0 { return 0 }
        var lo = 0
        var hi = n
        nameLc.withUnsafeBufferPointer { nb in
            guard let nbp = nb.baseAddress else { return }
            data.entries.withUnsafeBufferPointer { eb in
                data.lcBlob.withUnsafeBufferPointer { lb in
                    guard let lbp = lb.baseAddress else { return }
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        let e = eb[mid]
                        let c = bytesCmp(lbp + Int(e.lcOff), Int(e.lcLen), nbp, nameLc.count)
                        if c < 0 { lo = mid + 1 } else { hi = mid }
                    }
                }
            }
        }
        return lo
    }

    private func dirLcEquals(_ dirID: UInt32, _ bytes: [UInt8]) -> Bool {
        let m = data.dirs.meta[Int(dirID)]
        if Int(m.lcLen) != bytes.count { return false }
        if bytes.isEmpty { return true }
        return bytes.withUnsafeBufferPointer { bb in
            data.dirs.lcBlob.withUnsafeBufferPointer { lb in
                guard let bp = bb.baseAddress, let lp = lb.baseAddress else { return false }
                return memcmp(lp + Int(m.lcOff), bp, bytes.count) == 0
            }
        }
    }

    private func dirIsUnderPath(_ dirID: UInt32, _ pathLc: [UInt8]) -> Bool {
        let m = data.dirs.meta[Int(dirID)]
        let dlen = Int(m.lcLen)
        let plen = pathLc.count
        if dlen == plen {
            return pathLc.withUnsafeBufferPointer { pb in
                data.dirs.lcBlob.withUnsafeBufferPointer { lb in
                    guard let bp = pb.baseAddress, let lp = lb.baseAddress else { return false }
                    return memcmp(lp + Int(m.lcOff), bp, plen) == 0
                }
            }
        }
        if dlen > plen {
            return pathLc.withUnsafeBufferPointer { pb in
                data.dirs.lcBlob.withUnsafeBufferPointer { lb in
                    guard let bp = pb.baseAddress, let lp = lb.baseAddress else { return false }
                    if memcmp(lp + Int(m.lcOff), bp, plen) != 0 { return false }
                    return lp[Int(m.lcOff) + plen] == 0x2F
                }
            }
        }
        return false
    }

    /// Removes only the exact path entry (not descendants).
    private func removeExactLocked(_ path: String) -> (found: Bool, wasDir: Bool) {
        let ns = path as NSString
        let name = ns.lastPathComponent
        let dir = ns.deletingLastPathComponent
        if name.isEmpty { return (false, false) }
        let nameLc = Array(name.lowercased().utf8)
        let dirLc = Array(dir.lowercased().utf8)

        var found = false
        var wasDir = false

        // base
        let lb = baseLowerBound(nameLc)
        if lb < data.entries.count {
            var i = lb
            while i < data.entries.count {
                let e = data.entries[i]
                let cmp = nameLc.withUnsafeBufferPointer { nb in
                    data.lcBlob.withUnsafeBufferPointer { lbp in
                        guard let nbp = nb.baseAddress, let lbpp = lbp.baseAddress else { return 1 }
                        return bytesCmp(lbpp + Int(e.lcOff), Int(e.lcLen), nbp, nameLc.count)
                    }
                }
                if cmp != 0 { break }
                if !e.isDead && dirLcEquals(e.dirID, dirLc) {
                    var ne = e
                    ne.flags |= ENTRY_FLAG_DEAD
                    data.entries[i] = ne
                    data.liveCount -= 1
                    data.deadCount += 1
                    found = true
                    wasDir = e.isDir
                    break
                }
                i += 1
            }
        }
        // delta
        if !found {
            var j = 0
            while j < data.delta.count {
                let e = data.delta[j]
                let cmp = nameLc.withUnsafeBufferPointer { nb in
                    data.deltaLcBlob.withUnsafeBufferPointer { dlb in
                        guard let nbp = nb.baseAddress, let dlp = dlb.baseAddress else { return 1 }
                        return bytesCmp(dlp + Int(e.lcOff), Int(e.lcLen), nbp, nameLc.count)
                    }
                }
                if cmp == 0 && dirLcEquals(e.dirID, dirLc) {
                    data.delta.remove(at: j)
                    data.liveCount -= 1
                    found = true
                    wasDir = e.isDir
                    break
                }
                j += 1
            }
        }
        return (found, wasDir)
    }

    /// Removes every indexed descendant living below `path` (path itself must already be removed).
    private func removeDescendantsLocked(_ path: String) {
        let pathLc = Array(path.lowercased().utf8)
        var removed = 0
        var i = 0
        while i < data.entries.count {
            let e = data.entries[i]
            if !e.isDead && dirIsUnderPath(e.dirID, pathLc) {
                var ne = e
                ne.flags |= ENTRY_FLAG_DEAD
                data.entries[i] = ne
                removed += 1
            }
            i += 1
        }
        if removed > 0 {
            data.liveCount -= removed
            data.deadCount += removed
        }
        if !data.delta.isEmpty {
            var newDelta: [IndexEntry] = []
            newDelta.reserveCapacity(data.delta.count)
            var dRemoved = 0
            for e in data.delta {
                if dirIsUnderPath(e.dirID, pathLc) {
                    dRemoved += 1
                } else {
                    newDelta.append(e)
                }
            }
            if dRemoved > 0 {
                data.delta = newDelta
                data.liveCount -= dRemoved
            }
        }
    }

    /// Removes the exact path (file or dir) and, for directories, every indexed descendant.
    private func removePathAndDescendantsLocked(_ path: String) {
        let r = removeExactLocked(path)
        // Unknown paths (typical for replay of temp files never indexed) must not
        // trigger an O(index size) descendant scan.
        if r.found && r.wasDir { removeDescendantsLocked(path) }
    }

    private func insertSingleLocked(_ path: String, stt: stat, isDir: Bool) -> Int {
        let ns = path as NSString
        let name = ns.lastPathComponent
        let dir = ns.deletingLastPathComponent
        if name.isEmpty || dir.isEmpty { return 0 }
        return addEntriesLocked([(name, dir, stt, isDir)])
    }

    private func insertPathLocked(_ path: String) -> Int {
        var stt = stat()
        if lstat(path, &stt) != 0 { return 0 }
        let isDir = (stt.st_mode & S_IFMT) == S_IFDIR
        let ns = path as NSString
        let name = ns.lastPathComponent
        let dir = ns.deletingLastPathComponent
        if name.isEmpty || dir.isEmpty { return 0 }
        var raw: [(String, String, stat, Bool)] = []
        raw.append((name, dir, stt, isDir))
        let rootDev = stt.st_dev
        if isDir && !isBundleDirName(name) {
            var stack: [(String, stat)] = [(path, stt)]
            while let (cur, _) = stack.popLast() {
                guard let d = opendir(cur) else { continue }
                defer { closedir(d) }
                while let ent = readdir(d) {
                    var dname = ent.pointee.d_name
                    let cname: String = withUnsafePointer(to: &dname) { ptr in
                        ptr.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
                    }
                    if cname == "." || cname == ".." { continue }
                    let full = cur == "/" ? "/" + cname : cur + "/" + cname
                    var cst = stat()
                    if lstat(full, &cst) != 0 { continue }
                    let cIsDir = (cst.st_mode & S_IFMT) == S_IFDIR
                    // Do not cross mount points, matching the full scanner.
                    if cst.st_dev != rootDev { continue }
                    if cIsDir && (excludedNames.contains(cname) || isExcludedLibraryPath(full)) { continue }
                    raw.append((cname, cur, cst, cIsDir))
                    if cIsDir && !isBundleDirName(cname) { stack.append((full, cst)) }
                }
            }
        }
        return addEntriesLocked(raw)
    }

    private func addEntriesLocked(_ raw: [(String, String, stat, Bool)]) -> Int {
        if raw.isEmpty { return 0 }
        let baseNameOff = data.deltaNameBlob.count
        let baseLcOff = data.deltaLcBlob.count
        var newEntries: [IndexEntry] = []
        newEntries.reserveCapacity(raw.count)
        var newName: [UInt8] = []
        var newLc: [UInt8] = []
        newName.reserveCapacity(raw.count * 24)
        newLc.reserveCapacity(raw.count * 24)

        for r in raw {
            let name = r.0
            let dirPath = r.1
            let stt = r.2
            let isDir = r.3
            let dirID = data.dirs.intern(dirPath)
            let nameBytes = Array(name.utf8)
            let lcBytes = Array(name.lowercased().utf8)
            var e = IndexEntry()
            e.size = Int64(stt.st_size)
            e.mtime = Int64(stt.st_mtimespec.tv_sec)
            let ctime = stt.st_birthtimespec.tv_sec != 0 ? stt.st_birthtimespec.tv_sec : stt.st_ctimespec.tv_sec
            e.ctime = Int64(ctime)
            e.nameOff = UInt32(baseNameOff + newName.count)
            e.nameLen = UInt16(nameBytes.count)
            e.lcOff = UInt32(baseLcOff + newLc.count)
            e.lcLen = UInt16(lcBytes.count)
            e.dirID = dirID
            e.extStart = extStartOf(lcBytes, isDir: isDir)
            e.flags = (isDir ? ENTRY_FLAG_DIR : 0) | (name.hasPrefix(".") ? ENTRY_FLAG_HIDDEN : 0)
            newName.append(contentsOf: nameBytes)
            newLc.append(contentsOf: lcBytes)
            newEntries.append(e)
        }

        // sort new entries by lowercase name
        let newBaseOff = baseLcOff
        newLc.withUnsafeBufferPointer { nl in
            guard let nlp = nl.baseAddress else { return }
            newEntries.sort { a, b in
                let ao = Int(a.lcOff) - newBaseOff
                let bo = Int(b.lcOff) - newBaseOff
                return bytesCmp(nlp + ao, Int(a.lcLen), nlp + bo, Int(b.lcLen)) < 0
            }
        }

        // merge with existing sorted delta
        var merged: [IndexEntry] = []
        merged.reserveCapacity(data.delta.count + newEntries.count)
        data.delta.withUnsafeBufferPointer { old in
            data.deltaLcBlob.withUnsafeBufferPointer { olp in
                newLc.withUnsafeBufferPointer { nl in
                    guard let nlp = nl.baseAddress else {
                        merged.append(contentsOf: data.delta)
                        return
                    }
                    var oi = 0
                    var ni = 0
                    while oi < old.count && ni < newEntries.count {
                        let oe = old[oi]
                        let ne = newEntries[ni]
                        let cmp: Int
                        if let op = olp.baseAddress {
                            cmp = bytesCmp(op + Int(oe.lcOff), Int(oe.lcLen), nlp + Int(ne.lcOff) - newBaseOff, Int(ne.lcLen))
                        } else {
                            cmp = 1
                        }
                        if cmp <= 0 {
                            merged.append(oe)
                            oi += 1
                        } else {
                            merged.append(ne)
                            ni += 1
                        }
                    }
                    while oi < old.count { merged.append(old[oi]); oi += 1 }
                    while ni < newEntries.count { merged.append(newEntries[ni]); ni += 1 }
                }
            }
        }
        data.delta = merged
        data.deltaNameBlob.append(contentsOf: newName)
        data.deltaLcBlob.append(contentsOf: newLc)
        data.liveCount += newEntries.count
        return newEntries.count
    }
}

// MARK: - Fast parallel scanner

func isBundleDirName(_ name: String) -> Bool {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
    return bundleExts.contains(name[name.index(after: dot)...].lowercased())
}

final class ScanQueue {
    let cond = NSCondition()
    var stack: [(String, UInt32, dev_t)] = []
    var active = 0

    func push(_ item: (String, UInt32, dev_t)) {
        cond.lock()
        stack.append(item)
        cond.signal()
        cond.unlock()
    }

    func pop() -> (String, UInt32, dev_t)? {
        cond.lock()
        while stack.isEmpty && active > 0 { cond.wait() }
        if stack.isEmpty {
            cond.broadcast()
            cond.unlock()
            return nil
        }
        active += 1
        let item = stack.removeLast()
        cond.unlock()
        return item
    }

    func doneTask() {
        cond.lock()
        active -= 1
        if stack.isEmpty && active == 0 { cond.broadcast() }
        cond.unlock()
    }
}

final class ScanShared {
    let lock = NSLock()
    var dirs = DirStore()
    var total = 0
    var lastReported = 0
    let progress: (Int) -> Void

    init(progress: @escaping (Int) -> Void) { self.progress = progress }

    func internDir(_ path: String) -> UInt32 {
        lock.lock()
        let id = dirs.intern(path)
        lock.unlock()
        return id
    }

    func addCount(_ n: Int) {
        var report: Int? = nil
        lock.lock()
        total += n
        if total - lastReported >= 20_000 {
            lastReported = total
            report = total
        }
        lock.unlock()
        if let r = report { progress(r) }
    }
}

final class ScanBuf {
    var entries: [IndexEntry] = []
    var nameBlob: [UInt8] = []
    var lcBlob: [UInt8] = []
}

enum IndexScanner {
    static func scan(roots: [String], progress: @escaping (Int) -> Void) -> IndexData {
        let shared = ScanShared(progress: progress)
        let queue = ScanQueue()
        let workerCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        var rootTasks = 0
        for root in roots {
            var norm = root
            if norm.count > 1 && norm.hasSuffix("/") { norm.removeLast() }
            if norm.isEmpty { continue }
            var st = stat()
            guard lstat(norm, &st) == 0 else { continue }
            let dirID = shared.internDir(norm)
            queue.push((norm, dirID, st.st_dev))
            rootTasks += 1
        }
        if rootTasks == 0 {
            return IndexData()
        }

        let bufs: [ScanBuf] = (0..<workerCount).map { _ in ScanBuf() }
        let group = DispatchGroup()
        let q = DispatchQueue.global(qos: .userInitiated)
        for w in 0..<workerCount {
            group.enter()
            q.async {
                let buf = bufs[w]
                var pending = 0
                while let task = queue.pop() {
                    let path = task.0
                    let dirID = task.1
                    let dev = task.2
                    if let d = opendir(path) {
                        while let ent = readdir(d) {
                            var dname = ent.pointee.d_name
                            let name: String = withUnsafePointer(to: &dname) { ptr in
                                ptr.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
                            }
                            if name == "." || name == ".." { continue }
                            let full = path == "/" ? "/" + name : path + "/" + name
                            var stt = stat()
                            if lstat(full, &stt) != 0 { continue }
                            let isDir = (stt.st_mode & S_IFMT) == S_IFDIR
                            if isDir && (excludedNames.contains(name) || isExcludedLibraryPath(full)) { continue }
                            let nameBytes = Array(name.utf8)
                            let lcBytes = Array(name.lowercased().utf8)
                            var e = IndexEntry()
                            e.size = Int64(stt.st_size)
                            e.mtime = Int64(stt.st_mtimespec.tv_sec)
                            let ctime = stt.st_birthtimespec.tv_sec != 0 ? stt.st_birthtimespec.tv_sec : stt.st_ctimespec.tv_sec
                            e.ctime = Int64(ctime)
                            e.nameOff = UInt32(buf.nameBlob.count)
                            e.nameLen = UInt16(nameBytes.count)
                            e.lcOff = UInt32(buf.lcBlob.count)
                            e.lcLen = UInt16(lcBytes.count)
                            e.dirID = dirID
                            e.extStart = extStartOf(lcBytes, isDir: isDir)
                            e.flags = (isDir ? ENTRY_FLAG_DIR : 0) | (name.hasPrefix(".") ? ENTRY_FLAG_HIDDEN : 0)
                            buf.nameBlob.append(contentsOf: nameBytes)
                            buf.lcBlob.append(contentsOf: lcBytes)
                            buf.entries.append(e)
                            pending += 1
                            if pending >= 512 {
                                shared.addCount(pending)
                                pending = 0
                            }
                            if isDir && !isBundleDirName(name) && stt.st_dev == dev {
                                let childID = shared.internDir(full)
                                queue.push((full, childID, dev))
                            }
                        }
                        closedir(d)
                    }
                    if pending > 0 {
                        shared.addCount(pending)
                        pending = 0
                    }
                    queue.doneTask()
                }
                group.leave()
            }
        }
        group.wait()

        var totalCount = 0
        for b in bufs { totalCount += b.entries.count }
        var entries: [IndexEntry] = []
        entries.reserveCapacity(totalCount)
        var nameBlob: [UInt8] = []
        var lcBlob: [UInt8] = []
        nameBlob.reserveCapacity(totalCount * 20)
        lcBlob.reserveCapacity(totalCount * 20)
        for b in bufs {
            let no = UInt32(nameBlob.count)
            let lo = UInt32(lcBlob.count)
            nameBlob.append(contentsOf: b.nameBlob)
            lcBlob.append(contentsOf: b.lcBlob)
            for var e in b.entries {
                e.nameOff &+= no
                e.lcOff &+= lo
                entries.append(e)
            }
        }

        if entries.count > 1 {
            lcBlob.withUnsafeBufferPointer { lb in
                guard let base = lb.baseAddress else { return }
                entries.sort { a, b in
                    let la = Int(a.lcLen)
                    let lbLen = Int(b.lcLen)
                    let m = min(la, lbLen)
                    if m > 0 {
                        let c = memcmp(base + Int(a.lcOff), base + Int(b.lcOff), m)
                        if c != 0 { return c < 0 }
                    }
                    return la < lbLen
                }
            }
        }

        let d = IndexData()
        d.entries = entries
        d.nameBlob = nameBlob
        d.lcBlob = lcBlob
        d.dirs = shared.dirs
        d.liveCount = entries.count
        d.deadCount = 0
        d.version = 1
        progress(entries.count)
        return d
    }
}

// MARK: - Pointer bracket for search

extension IndexData {
    func withPointers<R>(_ body: (SearchPointers) -> R) -> R {
        return entries.withUnsafeBufferPointer { eb in
            nameBlob.withUnsafeBufferPointer { nb in
                lcBlob.withUnsafeBufferPointer { lb in
                    delta.withUnsafeBufferPointer { db in
                        deltaNameBlob.withUnsafeBufferPointer { dnb in
                            deltaLcBlob.withUnsafeBufferPointer { dlb in
                                dirs.meta.withUnsafeBufferPointer { dm in
                                    dirs.origBlob.withUnsafeBufferPointer { dob in
                                        dirs.lcBlob.withUnsafeBufferPointer { dlc in
                                            let sp = SearchPointers(
                                                entries: eb.baseAddress, entryCount: entries.count,
                                                nameBlob: nb.baseAddress, lcBlob: lb.baseAddress,
                                                delta: db.baseAddress, deltaCount: delta.count,
                                                deltaNameBlob: dnb.baseAddress, deltaLcBlob: dlb.baseAddress,
                                                dirMeta: dm.baseAddress, dirOrig: dob.baseAddress, dirLc: dlc.baseAddress)
                                            return body(sp)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}