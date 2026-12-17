import Cocoa
import Quartz
import CoreServices
import SQLite3

// MARK: - SQLite helpers

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum DBError: Error { case open(String) }

struct FileItem {
    let name: String
    let dir: String
    let size: Int64
    let mtime: Int64
    let isDir: Bool
}

func fullPath(_ item: FileItem) -> String {
    item.dir == "/" ? "/" + item.name : item.dir + "/" + item.name
}

// MARK: - Paths / formatting

func appSupportDir() -> String {
    let base = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
        ?? NSHomeDirectory() + "/Library/Application Support"
    let dir = base + "/VelaFind"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

func dbPath() -> String {
    if let overridden = ProcessInfo.processInfo.environment["VELAFIND_DB"], !overridden.isEmpty {
        return overridden
    }
    return appSupportDir() + "/index.db"
}

let countFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.usesGroupingSeparator = true
    return f
}()

func formatCount(_ n: Int) -> String {
    countFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
}

let sizeFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowsNonnumericFormatting = true
    return f
}()

let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
}()

func sizeString(_ bytes: Int64, isDir: Bool) -> String {
    if isDir { return "--" }
    return sizeFormatter.string(fromByteCount: bytes)
}

func dateString(_ t: Int64) -> String {
    dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
}

// MARK: - Presets / filters

let presetDocExts = ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "pdf", "txt", "rtf", "md", "csv",
                     "pages", "numbers", "key", "wps", "et", "dps", "odt", "ods", "odp"]
let presetPicExts = ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif",
                     "svg", "psd", "ai", "raw", "cr2", "nef", "ico", "icns"]
let presetAudioExts = ["mp3", "wav", "flac", "aac", "m4a", "ogg", "wma", "aiff", "mid", "midi", "amr", "opus"]
let presetVideoExts = ["mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts", "rmvb", "3gp"]
let presetZipExts = ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "tgz", "zst"]
let presetExeExts = ["exe", "msi", "bat", "cmd", "com", "app", "sh", "run"]
let presetCodeExts = ["swift", "py", "js", "ts", "jsx", "tsx", "html", "css", "java", "c", "cpp", "h", "hpp",
                      "go", "rs", "rb", "php", "sh", "json", "xml", "yaml", "yml", "sql", "ipynb", "vue"]

struct FilterDef {
    let title: String
    let symbol: String
    let exts: [String]?
    let foldersOnly: Bool
}

let filterDefs: [FilterDef] = [
    FilterDef(title: "全部", symbol: "square.grid.2x2", exts: nil, foldersOnly: false),
    FilterDef(title: "文档", symbol: "doc.text", exts: presetDocExts, foldersOnly: false),
    FilterDef(title: "图片", symbol: "photo", exts: presetPicExts, foldersOnly: false),
    FilterDef(title: "音频", symbol: "music.note", exts: presetAudioExts, foldersOnly: false),
    FilterDef(title: "视频", symbol: "film", exts: presetVideoExts, foldersOnly: false),
    FilterDef(title: "压缩包", symbol: "archivebox", exts: presetZipExts, foldersOnly: false),
    FilterDef(title: "程序", symbol: "hammer", exts: presetExeExts, foldersOnly: false),
    FilterDef(title: "代码", symbol: "chevron.left.forwardslash.chevron.right", exts: presetCodeExts, foldersOnly: false),
    FilterDef(title: "文件夹", symbol: "folder", exts: nil, foldersOnly: true)
]

// MARK: - Search options & query AST

struct SearchOptions {
    var matchCase = false
    var wholeWord = false
    var matchPath = false
    var regex = false
    var wildcardWholeName = true
}

indirect enum Node {
    case term(String)
    case fn(name: String, arg: String)
    case and([Node])
    case or([Node])
    case not(Node)
}

enum Token {
    case word(String)
    case quoted(String)
    case or
    case lparen
    case rparen
    case bang
}

func isIdentColon(_ w: String) -> Bool {
    guard w.hasSuffix(":"), w.count >= 2 else { return false }
    for ch in w.dropLast() {
        if !(ch.isLetter || ch.isNumber || ch == "_") { return false }
    }
    return true
}

func lexQuery(_ s: String) -> [Token] {
    var toks: [Token] = []
    let chars = Array(s)
    var i = 0
    let n = chars.count
    func isSpace(_ c: Character) -> Bool { c == " " || c == "\t" || c == "\u{3000}" }
    func isStop(_ c: Character) -> Bool {
        isSpace(c) || c == "(" || c == ")" || c == "<" || c == ">" || c == "|"
    }

    while i < n {
        let c = chars[i]
        if isSpace(c) { i += 1; continue }
        if c == "(" || c == "<" { toks.append(.lparen); i += 1; continue }
        if c == ")" || c == ">" { toks.append(.rparen); i += 1; continue }
        if c == "|" { toks.append(.or); i += 1; continue }
        if c == "!" { toks.append(.bang); i += 1; continue }
        if c == "\"" {
            var j = i + 1
            var str = ""
            while j < n && chars[j] != "\"" { str.append(chars[j]); j += 1 }
            toks.append(.quoted(str))
            i = j < n ? j + 1 : n
            continue
        }
        // word
        var w = ""
        var done = false
        while i < n && !done {
            let ch = chars[i]
            if isStop(ch) { break }
            w.append(ch)
            i += 1
            if w.hasSuffix(":") && isIdentColon(w) {
                // function argument: allow leading comparison operators, stop at group closers;
                // a quoted argument (e.g. parent:"/Users/My Folder") is read as a whole.
                var arg = ""
                while i < n && (chars[i] == ">" || chars[i] == "<" || chars[i] == "=") {
                    arg.append(chars[i]); i += 1
                }
                if i < n && chars[i] == "\"" {
                    i += 1
                    while i < n && chars[i] != "\"" { arg.append(chars[i]); i += 1 }
                    if i < n { i += 1 }
                } else {
                    while i < n {
                        let ac = chars[i]
                        if isSpace(ac) || ac == "|" || ac == ")" || ac == ">" || ac == "<" || ac == "(" { break }
                        arg.append(ac); i += 1
                    }
                }
                w += arg
                done = true
            }
        }
        if !w.isEmpty { toks.append(.word(w)) }
    }
    return toks
}

let functionNames: Set<String> = [
    "ext", "size", "dm", "dc", "len", "startwith", "endwith", "parent", "infolder", "nosubfolders",
    "dupe", "namepartdupe", "sizedupe", "count", "content", "file", "files", "folder", "folders",
    "doc", "pic", "audio", "video", "zip", "exe"
]

let modifierNames: Set<String> = [
    "case", "nocase", "path", "nopath", "regex", "noregex", "wfn", "wholefilename",
    "nowfn", "nowholefilename", "wholeword", "ww", "nowholeword", "noww"
]

struct QueryParser {
    var toks: [Token]
    var pos = 0
    var options: SearchOptions

    mutating func parse() -> Node? { parseOr() }

    func peek() -> Token? { pos < toks.count ? toks[pos] : nil }

    mutating func finish(_ items: [Node]) -> Node? {
        if items.isEmpty { return nil }
        return items.count == 1 ? items[0] : .and(items)
    }

    mutating func parseOr() -> Node? {
        var items: [Node] = []
        if let n = parseAnd() { items.append(n) }
        while case .or? = peek() {
            pos += 1
            if let n = parseAnd() { items.append(n) }
        }
        if items.isEmpty { return nil }
        return items.count == 1 ? items[0] : .or(items)
    }

    mutating func parseAnd() -> Node? {
        var items: [Node] = []
        while let t = peek() {
            switch t {
            case .or, .rparen:
                return finish(items)
            case .lparen:
                pos += 1
                if let n = parseOr() { items.append(n) }
                if case .rparen? = peek() { pos += 1 }
            case .bang:
                pos += 1
                if let n = parseUnary() { items.append(.not(n)) }
            default:
                if let n = parseUnary() { items.append(n) }
            }
        }
        return finish(items)
    }

    mutating func parseUnary() -> Node? {
        guard let t = peek() else { return nil }
        switch t {
        case .bang:
            pos += 1
            if let n = parseUnary() { return .not(n) }
            return nil
        case .lparen:
            pos += 1
            let n = parseOr()
            if case .rparen? = peek() { pos += 1 }
            return n
        case .quoted(let s):
            pos += 1
            return s.isEmpty ? nil : .term(s)
        case .word(let w):
            pos += 1
            return parseWord(w)
        default:
            return nil
        }
    }

    mutating func parseWord(_ w: String) -> Node? {
        if let colon = w.firstIndex(of: ":") {
            let name = String(w[..<colon]).lowercased()
            let arg = String(w[w.index(after: colon)...])
            func rest() -> Node? {
                let t = arg.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { return nil }
                // Allow chained modifiers/functions without a space: case:startwith:Rep
                if let c = t.firstIndex(of: ":") {
                    let inner = String(t[..<c]).lowercased()
                    if functionNames.contains(inner) || modifierNames.contains(inner) {
                        return parseWord(t)
                    }
                }
                return .term(t)
            }
            switch name {
            case "case": options.matchCase = true; return rest()
            case "nocase": options.matchCase = false; return rest()
            case "path": options.matchPath = true; return rest()
            case "nopath": options.matchPath = false; return rest()
            case "regex": options.regex = true; return rest()
            case "noregex": options.regex = false; return rest()
            case "wfn", "wholefilename": options.wildcardWholeName = true; return rest()
            case "nowfn", "nowholefilename": options.wildcardWholeName = false; return rest()
            case "wholeword", "ww": options.wholeWord = true; return rest()
            case "nowholeword", "noww": options.wholeWord = false; return rest()
            case "wildcards", "ascii", "utf8", "noascii", "diacritics", "nodiacritics", "nowildcards":
                return rest()
            default:
                if functionNames.contains(name) { return .fn(name: name, arg: arg) }
                return .term(w)
            }
        }
        return .term(w)
    }
}

// MARK: - SQL compilation

enum Bind {
    case s(String)
    case i(Int64)
}

struct SQLBuild {
    var binds: [Bind] = []
    var limit: Int = 5000
    var unsupported: [String] = []
    var wordFilters: [String] = []
    var contentFilters: [String] = []
}

func escapeLike(_ s: String) -> String {
    var out = ""
    for ch in s {
        if ch == "\\" || ch == "%" || ch == "_" { out.append("\\") }
        out.append(ch)
    }
    return out
}

func wildcardPattern(_ t: String) -> String {
    var out = ""
    for ch in t {
        switch ch {
        case "*": out.append("%")
        case "?": out.append("_")
        case "\\", "%", "_": out.append("\\"); out.append(ch)
        default: out.append(ch)
        }
    }
    return out
}

func extCond(_ exts: [String], into b: inout SQLBuild) -> String {
    if exts.isEmpty { return "1=1" }
    var ph: [String] = []
    for e in exts { ph.append("?"); b.binds.append(.s(e)) }
    return "ext_lc IN (" + ph.joined(separator: ",") + ")"
}

func parseUnitValue(_ s: String) -> Double? {
    var str = s.trimmingCharacters(in: .whitespaces)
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

func splitOp(_ s: String) -> (op: String, rest: String) {
    for p in [">=", "<=", ">", "<", "="] {
        if s.hasPrefix(p) { return (p, String(s.dropFirst(p.count))) }
    }
    return ("=", s)
}

func sizeConstant(_ s: String, into b: inout SQLBuild) -> String? {
    func range(_ lo: Int64, _ hi: Int64) -> String {
        b.binds.append(.i(lo)); b.binds.append(.i(hi))
        return "(isdir = 0 AND size > ? AND size <= ?)"
    }
    switch s {
    case "empty": return "(isdir = 0 AND size = 0)"
    case "tiny": return range(0, 10 * 1024)
    case "small": return range(10 * 1024, 100 * 1024)
    case "medium": return range(100 * 1024, 1024 * 1024)
    case "large": return range(1024 * 1024, 16 * 1024 * 1024)
    case "huge": return range(16 * 1024 * 1024, 128 * 1024 * 1024)
    case "gigantic":
        b.binds.append(.i(128 * 1024 * 1024))
        return "(isdir = 0 AND size > ?)"
    default: return nil
    }
}

// MARK: Date parsing

func parseDatePoint(_ raw: String) -> (Int64, Int64)? {
    let s = raw.trimmingCharacters(in: .whitespaces)
    let parts = s.split(whereSeparator: { $0 == "-" || $0 == "/" }).map(String.init)
    guard let y = parts.first.flatMap({ Int($0) }), y >= 1000, y < 3000 else { return nil }
    var comps = DateComponents()
    comps.year = y
    var granularity = 0
    if parts.count >= 2, let m = Int(parts[1]), (1...12).contains(m) { comps.month = m; granularity = 1 }
    if parts.count >= 3, let d = Int(parts[2]), (1...31).contains(d) { comps.day = d; granularity = 2 }
    let cal = Calendar.current
    guard let start = cal.date(from: comps) else { return nil }
    // Reject rolled-over dates such as 2026-02-31.
    let check = cal.dateComponents([.year, .month, .day], from: start)
    if let y2 = check.year, y2 != comps.year { return nil }
    if let m = comps.month, let m2 = check.month, m2 != m { return nil }
    if let d = comps.day, let d2 = check.day, d2 != d { return nil }
    let end: Date?
    switch granularity {
    case 0: end = cal.date(byAdding: .year, value: 1, to: start)
    case 1: end = cal.date(byAdding: .month, value: 1, to: start)
    default: end = cal.date(byAdding: .day, value: 1, to: start)
    }
    guard let e = end else { return nil }
    return (Int64(start.timeIntervalSince1970), Int64(e.timeIntervalSince1970))
}

func parseDateArg(_ raw: String) -> (Int64, Int64)? {
    let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty else { return nil }
    let cal = Calendar.current
    let now = Date()
    func dayStart(_ d: Date) -> Int64 { Int64(cal.startOfDay(for: d).timeIntervalSince1970) }
    switch s {
    case "today":
        let st = dayStart(now)
        let next = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
        return (st, dayStart(next))
    case "yesterday":
        let startD = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now)) ?? now
        return (dayStart(startD), dayStart(now))
    case "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear", "lastyear":
        let cw = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        let weekStart = cal.date(from: cw) ?? now
        let cm = cal.dateComponents([.year, .month], from: now)
        let monthStart = cal.date(from: cm) ?? now
        let cy = cal.dateComponents([.year], from: now)
        let yearStart = cal.date(from: cy) ?? now
        switch s {
        case "thisweek":
            let e = cal.date(byAdding: .day, value: 7, to: cal.startOfDay(for: weekStart)) ?? weekStart
            return (dayStart(weekStart), dayStart(e))
        case "lastweek":
            let p = cal.date(byAdding: .day, value: -7, to: cal.startOfDay(for: weekStart)) ?? weekStart
            return (dayStart(p), dayStart(weekStart))
        case "thismonth":
            let e = cal.date(byAdding: .month, value: 1, to: monthStart) ?? monthStart
            return (dayStart(monthStart), dayStart(e))
        case "lastmonth":
            let p = cal.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
            return (dayStart(p), dayStart(monthStart))
        case "thisyear":
            let e = cal.date(byAdding: .year, value: 1, to: yearStart) ?? yearStart
            return (dayStart(yearStart), dayStart(e))
        default:
            let p = cal.date(byAdding: .year, value: -1, to: yearStart) ?? yearStart
            return (dayStart(p), dayStart(yearStart))
        }
    default:
        break
    }
    if let r = s.range(of: "..") {
        let a = String(s[..<r.lowerBound]), c = String(s[r.upperBound...])
        guard let pa = parseDatePoint(a), let pc = parseDatePoint(c) else { return nil }
        return (pa.0, pc.1)
    }
    return parseDatePoint(s)
}

func normalizePathArg(_ arg: String) -> String {
    var p = arg
    if p.hasPrefix("~") { p = NSHomeDirectory() + p.dropFirst() }
    p = p.replacingOccurrences(of: "\\", with: "/")
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p.lowercased()
}

func compileTerm(_ t: String, options: SearchOptions, into b: inout SQLBuild) -> String {
    let hasWildcard = t.contains("*") || t.contains("?")
    if options.matchCase {
        let col = options.matchPath ? "path" : "name"
        b.binds.append(.s(t))
        if hasWildcard { return "\(col) GLOB ?" }
        return "instr(\(col), ?) > 0"
    }
    let lower = t.lowercased()
    if hasWildcard {
        let pat = wildcardPattern(lower)
        b.binds.append(.s(options.wildcardWholeName ? pat : "%" + pat + "%"))
        if options.wildcardWholeName {
            return "name_lc LIKE ? ESCAPE '\\'"
        }
        let col = options.matchPath ? "path_lc" : "name_lc"
        return "(\(col) LIKE ? ESCAPE '\\')"
    }
    b.binds.append(.s("%" + escapeLike(lower) + "%"))
    let col = options.matchPath ? "path_lc" : "name_lc"
    if options.wholeWord { b.wordFilters.append(lower) }
    return "(\(col) LIKE ? ESCAPE '\\')"
}

func compileFunction(_ name: String, _ arg: String, options: SearchOptions, into b: inout SQLBuild) -> String {
    switch name {
    case "ext":
        let exts = arg.lowercased().split(separator: ";").map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }.filter { !$0.isEmpty }
        return extCond(exts, into: &b)
    case "doc": return extCond(presetDocExts, into: &b)
    case "pic": return extCond(presetPicExts, into: &b)
    case "audio": return extCond(presetAudioExts, into: &b)
    case "video": return extCond(presetVideoExts, into: &b)
    case "zip": return extCond(presetZipExts, into: &b)
    case "exe": return extCond(presetExeExts, into: &b)
    case "file", "files": return "isdir = 0"
    case "folder", "folders": return "isdir = 1"
    case "size":
        let s = arg.lowercased()
        if let c = sizeConstant(s, into: &b) { return c }
        if let r = s.range(of: "..") {
            if let lo = parseUnitValue(String(s[..<r.lowerBound])), let hi = parseUnitValue(String(s[r.upperBound...])) {
                b.binds.append(.i(Int64(lo))); b.binds.append(.i(Int64(hi)))
                return "(isdir = 0 AND size >= ? AND size <= ?)"
            }
        }
        let (op, rest) = splitOp(s)
        if let v = parseUnitValue(rest) {
            b.binds.append(.i(Int64(v)))
            return "(isdir = 0 AND size \(op) ?)"
        }
        b.unsupported.append("size:\(arg)")
        return "1=1"
    case "dm", "dc":
        let col = name == "dm" ? "mtime" : "ctime"
        if let rng = parseDateArg(arg) {
            b.binds.append(.i(rng.0)); b.binds.append(.i(rng.1))
            return "(\(col) >= ? AND \(col) < ?)"
        }
        b.unsupported.append("\(name):\(arg)")
        return "1=1"
    case "len":
        let (op, rest) = splitOp(arg)
        if let v = Int(rest) {
            b.binds.append(.i(Int64(v)))
            return "length(name) \(op) ?"
        }
        b.unsupported.append("len:\(arg)")
        return "1=1"
    case "startwith":
        b.binds.append(.s(escapeLike(arg.lowercased()) + "%"))
        return "name_lc LIKE ? ESCAPE '\\'"
    case "endwith":
        b.binds.append(.s("%" + escapeLike(arg.lowercased())))
        return "name_lc LIKE ? ESCAPE '\\'"
    case "parent", "infolder":
        let p = normalizePathArg(arg)
        b.binds.append(.s(escapeLike(p) + "/%"))
        return "path_lc LIKE ? ESCAPE '\\'"
    case "nosubfolders":
        let p = normalizePathArg(arg)
        b.binds.append(.s(p))
        return "lower(dir) = ?"
    case "dupe":
        return "name_lc IN (SELECT name_lc FROM files GROUP BY name_lc HAVING COUNT(*) > 1)"
    case "namepartdupe":
        let expr = "CASE WHEN instr(name_lc, '.') > 1 THEN substr(name_lc, 1, instr(name_lc, '.') - 1) ELSE name_lc END"
        return "(\(expr)) IN (SELECT e FROM (SELECT \(expr) AS e FROM files) GROUP BY e HAVING COUNT(*) > 1)"
    case "sizedupe":
        return "(isdir = 0 AND size > 0 AND size IN (SELECT size FROM files WHERE isdir = 0 AND size > 0 GROUP BY size HAVING COUNT(*) > 1))"
    case "count":
        if let n = Int(arg), n > 0 { b.limit = min(n, 5000) }
        return "1=1"
    case "content":
        b.contentFilters.append(arg)
        return "1=1"
    default:
        b.unsupported.append("\(name):")
        return "1=1"
    }
}

func compileNode(_ node: Node, options: SearchOptions, into b: inout SQLBuild) -> String {
    switch node {
    case .and(let kids):
        let parts = kids.map { compileNode($0, options: options, into: &b) }.filter { $0 != "1=1" }
        if parts.isEmpty { return "1=1" }
        return "(" + parts.joined(separator: " AND ") + ")"
    case .or(let kids):
        let parts = kids.map { compileNode($0, options: options, into: &b) }.filter { $0 != "1=1" }
        if parts.isEmpty { return "1=1" }
        return "(" + parts.joined(separator: " OR ") + ")"
    case .not(let k):
        return "NOT (" + compileNode(k, options: options, into: &b) + ")"
    case .term(let t):
        return compileTerm(t, options: options, into: &b)
    case .fn(let name, let arg):
        return compileFunction(name, arg, options: options, into: &b)
    }
}

// MARK: - Post filters

func isWordScalar(_ u: Unicode.Scalar) -> Bool {
    if u == "_" { return true }
    if u.value < 128 {
        return (u.value >= 48 && u.value <= 57) || (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122)
    }
    if u.value >= 0x00C0 && u.value <= 0x024F { return true }
    return false
}

func containsWholeWord(_ haystackLower: String, _ needle: String) -> Bool {
    if needle.isEmpty { return false }
    let h = Array(haystackLower.unicodeScalars)
    let nd = Array(needle.unicodeScalars)
    if nd.count > h.count { return false }
    var i = 0
    while i + nd.count <= h.count {
        var match = true
        for k in 0..<nd.count where h[i + k] != nd[k] { match = false; break }
        if match {
            let leftOK = i == 0 || !isWordScalar(h[i - 1])
            let rightOK = i + nd.count == h.count || !isWordScalar(h[i + nd.count])
            if leftOK && rightOK { return true }
        }
        i += 1
    }
    return false
}

func fileContains(path: String, needle: String) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
    if (attrs[.type] as? FileAttributeType) == .typeDirectory { return false }
    if let size = attrs[.size] as? Int64, size > 16 * 1024 * 1024 { return false }
    guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { return false }
    let lower = needle.lowercased()
    if let s = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
        ?? String(data: data, encoding: .isoLatin1) {
        return s.lowercased().contains(lower)
    }
    return false
}

// MARK: - Regexp SQL function

var gRegexCache: [String: NSRegularExpression] = [:]

func regexpFunc(ctx: OpaquePointer?, argc: Int32, argv: UnsafeMutablePointer<OpaquePointer?>?) {
    guard let ctx = ctx, let argv = argv, argc == 2 else {
        if let ctx = ctx { sqlite3_result_int(ctx, 0) }
        return
    }
    guard let patP = sqlite3_value_text(argv[0]), let textP = sqlite3_value_text(argv[1]) else {
        sqlite3_result_int(ctx, 0)
        return
    }
    let pattern = String(cString: patP)
    let text = String(cString: textP)
    var re = gRegexCache[pattern]
    if re == nil {
        if let compiled = try? NSRegularExpression(pattern: pattern) {
            gRegexCache[pattern] = compiled
            re = compiled
        }
    }
    guard let regex = re else {
        sqlite3_result_error(ctx, "invalid regex", -1)
        return
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    sqlite3_result_int(ctx, regex.firstMatch(in: text, options: [], range: range) != nil ? 1 : 0)
}

// MARK: - Search outcome

struct SearchOutcome {
    var items: [FileItem] = []
    var truncated = false
    var error: String? = nil
    var unsupported: [String] = []
}

final class CancelToken {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}


// MARK: - Index exclusion rules (shared by scanner, sync and FSEvents filter)

let excludedLibraryDirs: Set<String> = [
    "Containers", "Group Containers", "Daemon Containers", "ContainerManager", "Caches",
    "Mail", "Safari", "Messages", "Cookies", "IdentityServices", "HomeKit", "Sharing",
    "Suggestions", "Shortcuts", "Metadata", "Photos", "Weather", "Biome", "Accounts",
    "AppleMediaServices", "Autosave Information", "Trial", "DuetExpertCenter",
    "IntelligencePlatform", "StatusKit", "DoNotDisturb", "CoreFollowUp",
    "PersonalizationPortrait", "Assistant", "Calendars", "Application Scripts",
    "CloudStorage", "Mobile Documents", "com.apple.aiml.instrumentation"
]

let excludedAppSupportSubpaths: [String] = [
    "AddressBook", "CallHistoryDB", "CallHistoryTransactions", "CloudDocs",
    "DifferentialPrivacy", "FaceTime", "FileProvider", "Knowledge",
    "com.apple.sharedfilelist", "com.apple.avfoundation", "com.apple.TCC",
    "com.apple.PubSub", "MobileSync", "Google/Chrome", "Microsoft Edge"
]

let excludedNames: Set<String> = [
    ".Trash", ".Spotlight-V100", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100",
    ".MobileBackups", ".PKInstallSandboxManager", "Network Trash Folder", "TheVolumeSettingsFolder"
]

let bundleExts: Set<String> = [
    "app", "framework", "bundle", "xcodeproj", "xcworkspace", "photoslibrary",
    "kext", "appex", "plugin", "qlgenerator", "prefpane", "mdimporter", "xcassets"
]

func isExcludedLibraryPath(_ full: String) -> Bool {
    let home = NSHomeDirectory()
    let libPrefix = home + "/Library/"
    guard full.hasPrefix(libPrefix) else { return false }
    let rel = String(full.dropFirst(libPrefix.count))
    let first = rel.split(separator: "/").first.map(String.init) ?? rel
    if excludedLibraryDirs.contains(first) { return true }
    if rel.hasPrefix("Application Support/") {
        let sub = String(rel.dropFirst("Application Support/".count))
        for p in excludedAppSupportSubpaths {
            if sub == p || sub.hasPrefix(p + "/") { return true }
        }
    }
    return false
}

/// macOS 上 ~/Library、~/.* 应用状态目录（浏览器/编辑器/聊天工具常驻写入）
/// 以及 SQLite 临时文件变化非常频繁，实时监听时忽略它们（索引本身仍包含）。
func isWatcherNoise(_ path: String) -> Bool {
    let home = NSHomeDirectory()
    let homeLib = home + "/Library"
    if path == homeLib || path.hasPrefix(homeLib + "/") { return true }
    let lower = path.lowercased()
    if lower.hasSuffix(".db-wal") || lower.hasSuffix(".db-shm") || lower.hasSuffix(".db-journal")
        || lower.hasSuffix(".tmp") || lower.hasSuffix(".pending") { return true }
    if lower.contains(".photoslibrary") { return true }
    if path.hasPrefix(home + "/") {
        let rel = String(path.dropFirst(home.count + 1))
        if let first = rel.split(separator: "/").first, first.hasPrefix(".") { return true }
    }
    return false
}

/// Paths that must never trigger an index update from FSEvents
/// (our own index files, protected/excluded library folders, hidden system dirs).
func isExcludedFromIndex(_ path: String) -> Bool {
    let appDir = appSupportDir()
    if path == appDir || path.hasPrefix(appDir + "/") { return true }
    if path.split(separator: "/").contains(where: { excludedNames.contains(String($0)) }) { return true }
    if isExcludedLibraryPath(path) { return true }
    return false
}

final class FileWatcher {
    var onEvents: (([String], Bool, FSEventStreamEventId) -> Void)?
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "velafind.fsevents")
    private(set) var lastEventID: FSEventStreamEventId = 0

    func start(roots: [String], since: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)) {
        stop()
        guard !roots.isEmpty else { return }
        lastEventID = since == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) ? 0 : since
        let cfPaths = roots as CFArray
        var ctx = FSEventStreamContext(version: 0,
                                       info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, eventIds in
            guard let info = info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(eventPaths, to: NSArray.self)
            var ps: [String] = []
            var full = false
            var maxID = watcher.lastEventID
            for i in 0..<numEvents {
                if let s = arr[i] as? String { ps.append(s) }
                if eventIds[i] > maxID { maxID = eventIds[i] }
                let f = eventFlags[i]
                if f & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 ||
                   f & UInt32(kFSEventStreamEventFlagRootChanged) != 0 ||
                   f & UInt32(kFSEventStreamEventFlagEventIdsWrapped) != 0 ||
                   f & UInt32(kFSEventStreamEventFlagKernelDropped) != 0 ||
                   f & UInt32(kFSEventStreamEventFlagUserDropped) != 0 {
                    full = true
                }
            }
            if maxID != watcher.lastEventID {
                watcher.lastEventID = maxID
            }
            if ProcessInfo.processInfo.environment["VELAFIND_TRACE"] != nil {
                NSLog("ff-watch: callback n=%d full=%d", numEvents, full ? 1 : 0)
            }
            watcher.onEvents?(ps, full, maxID)
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(kCFAllocatorDefault, cb, &ctx, cfPaths,
                                          since, 0.35, flags) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
    }

    deinit { stop() }
}

// MARK: - Roots

func defaultRoots() -> [String] {
    var roots = [NSHomeDirectory()]
    if FileManager.default.fileExists(atPath: "/Applications") { roots.append("/Applications") }
    for p in ["/opt", "/usr/local", "/Library"] {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { roots.append(p) }
    }
    return roots
}

func loadRoots() -> [String] {
    if let saved = UserDefaults.standard.array(forKey: "roots") as? [String], !saved.isEmpty {
        return saved
    }
    return defaultRoots()
}

// MARK: - Table view subclass

final class ResultTableView: NSTableView {
    var onEnter: (() -> Void)?
    var onSpace: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onEnter?()
            return
        }
        if event.keyCode == 49 {
            onSpace?()
            return
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        let r = row(at: p)
        if r >= 0 && !selectedRowIndexes.contains(r) {
            selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        }
        return super.menu(for: event)
    }
}

// MARK: - Sidebar controller

final class SidebarController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    var onSelect: ((Int) -> Void)?
    var selectedIndex = 0

    override init() {
        super.init()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("filter"))
        col.width = 140
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 30
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filterDefs.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("sidebarCell")
        var cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView
        if cell == nil {
            let c = NSTableCellView()
            c.identifier = id
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.font = NSFont.systemFont(ofSize: 13)
            tf.lineBreakMode = .byTruncatingTail
            c.addSubview(iv); c.addSubview(tf)
            c.imageView = iv; c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor)
            ])
            cell = c
        }
        guard let c = cell else { return nil }
        let d = filterDefs[row]
        c.textField?.stringValue = d.title
        c.imageView?.image = NSImage(systemSymbolName: d.symbol, accessibilityDescription: nil)
        c.imageView?.contentTintColor = .controlAccentColor
        return c
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let r = table.selectedRow
        if r >= 0 {
            selectedIndex = r
            onSelect?(r)
        }
    }

    func select(index: Int) {
        guard index >= 0, index < filterDefs.count else { return }
        selectedIndex = index
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSSearchFieldDelegate, NSTableViewDataSource,
                         NSTableViewDelegate, NSMenuItemValidation, NSMenuDelegate, NSWindowDelegate,
                         QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var window: NSWindow!
    var searchField: NSSearchField!
    var tableView: ResultTableView!
    var statusLeft: NSTextField!
    var statusRight: NSTextField!
    var sidebarEffect: NSVisualEffectView!
    var sidebar: SidebarController!
    var sidebarWidth: NSLayoutConstraint!
    var showSidebar = true

    var results: [FileItem] = []
    var outcome = SearchOutcome()
    let searchQueue = DispatchQueue(label: "velafind.search")
    let indexQueue = DispatchQueue(label: "velafind.index", qos: .utility)
    var reader: Database?
    var searchGen = 0
    var pendingSearch: DispatchWorkItem?
    var pendingCancel: CancelToken?
    var totalCount = 0
    var isIndexing = false
    var indexedCount = 0
    var lastQuery = ""
    var searchTimeMS = 0.0
    var lastBuildAt: Date?
    var lastUpdateAt: Date?
    var lastProgressDraw = Date.distantPast

    // search options
    var optCase = false
    var optWholeWord = false
    var optPath = false
    var optRegex = false
    var selectedFilter = 0

    // history
    var history: [String] = []
    var historyIndex = -1

    // bookmarks
    var bookmarks: [[String: Any]] = []

    // live updates (FSEvents)
    let watcher = FileWatcher()
    var pendingChanges = Set<String>()
    var changesScheduled = false
    var pendingFullRebuild = false
    // Events up to appliedEventID are reflected in the snapshot metadata on disk.
    var appliedEventID: FSEventStreamEventId = 0
    // Newest event id delivered by FSEvents (may still be pending application).
    var pendingEventID: FSEventStreamEventId = 0
    var syncInFlight = 0
    // True when the snapshot on disk was built for a different root set.
    var rootsRebuildNeeded = false

    static let folderIcon = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
    static let fileIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadPrefs()
        buildMenu()
        buildWindow()

        if let db = try? Database(path: dbPath(), readOnly: false) {
            db.ensureSchema()
            let configuredRoots = loadRoots()
            db.setIndexRoots(configuredRoots)
            let configuredRootsKey = configuredRoots.joined(separator: "\u{1F}")
            searchQueue.sync {
                self.reader = db
                self.totalCount = db.count()
                if let s = db.meta("lastBuild"), let ts = TimeInterval(s) {
                    self.lastBuildAt = Date(timeIntervalSince1970: ts)
                }
                if db.meta("indexRootsKey") != configuredRootsKey {
                    self.rootsRebuildNeeded = true
                }
                if let s = db.meta("fseventAppliedId"), let v = Int64(s), v > 0 {
                    self.appliedEventID = UInt64(bitPattern: v)
                } else if let legacy = UserDefaults.standard.object(forKey: "fseventLastId") as? Int64, legacy > 0 {
                    self.appliedEventID = UInt64(bitPattern: legacy)
                }
                self.pendingEventID = self.appliedEventID
                if let s = db.meta("lastUpdate"), let ts = TimeInterval(s) {
                    self.lastUpdateAt = Date(timeIntervalSince1970: ts)
                } else if let attrs = try? FileManager.default.attributesOfItem(atPath: dbPath()),
                          let m = attrs[.modificationDate] as? Date {
                    self.lastUpdateAt = m
                } else {
                    self.lastUpdateAt = self.lastBuildAt
                }
            }
        }

        updateStatus()
        window.makeKeyAndOrderFront(nil)
        if !cliArgs.contains("--snapshot") { NSApp.activate(ignoringOtherApps: true) }
        window.makeFirstResponder(searchField)

        // Initial listing: VelaFind shows the whole index with an empty search
        scheduleSearch("", commitHistory: false)

        let snapshotMode = cliArgs.contains("--snapshot")
        if !snapshotMode {
            watcher.onEvents = { [weak self] paths, full, eventID in
                // Filter on the FSEvents callback queue: replay after launch can
                // deliver thousands of events, most of them in excluded folders.
                let filtered = paths.filter {
                    !$0.isEmpty && !isExcludedFromIndex($0) && !isWatcherNoise($0) && !$0.hasSuffix("/index.db")
                }
                DispatchQueue.main.async { self?.handleFSEvents(paths: filtered, full: full, eventID: eventID) }
            }
            startWatcher()

            if rootsRebuildNeeded {
                startIndex()
            } else {
                startAutoIndexIfNeeded()
            }
        }

        if let i = cliArgs.firstIndex(of: "--snapshot"), i + 2 < cliArgs.count {
            let q = cliArgs[i + 1]
            let out = cliArgs[i + 2]
            searchField.stringValue = q
            scheduleSearch(q, commitHistory: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.saveSnapshot(to: out)
                exit(0)
            }
        }
    }

    func saveSnapshot(to path: String) {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        let t0 = CFAbsoluteTimeGetCurrent()
        watcher.stop()
        let t1 = CFAbsoluteTimeGetCurrent()
        let n = pendingChanges.count
        let canApply = !isIndexing && !pendingFullRebuild
        if canApply && !pendingChanges.isEmpty {
            if ProcessInfo.processInfo.environment["VELAFIND_TRACE"] != nil {
                NSLog("ff-watch: terminate paths=%@", Array(pendingChanges).joined(separator: " | "))
            }
            _ = reader?.syncChanges(paths: Array(pendingChanges))
            pendingChanges.removeAll()
        }
        if canApply && pendingEventID > appliedEventID {
            // Pending changes are applied (possibly none were indexed paths): persist
            // the applied cursor together with the snapshot below.
            appliedEventID = pendingEventID
            reader?.setMeta("fseventAppliedId", "\(Int64(bitPattern: pendingEventID))")
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        reader?.save()
        let t3 = CFAbsoluteTimeGetCurrent()
        if ProcessInfo.processInfo.environment["VELAFIND_TRACE"] != nil {
            NSLog("ff-watch: terminate stop=%.3f sync(%d)=%.3f save=%.3f", t1 - t0, n, t2 - t1, t3 - t2)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // FSEvents keeps the index current; a 12h full rebuild is only a fallback.
        if !isIndexing, let d = lastBuildAt, totalCount > 0, Date().timeIntervalSince(d) > 12 * 3600 {
            startIndex()
        }
    }

    func loadPrefs() {
        let d = UserDefaults.standard
        if d.object(forKey: "optCase") != nil { optCase = d.bool(forKey: "optCase") }
        if d.object(forKey: "optWholeWord") != nil { optWholeWord = d.bool(forKey: "optWholeWord") }
        if d.object(forKey: "optPath") != nil { optPath = d.bool(forKey: "optPath") }
        optRegex = d.bool(forKey: "optRegex")
        if d.object(forKey: "showSidebar") != nil { showSidebar = d.bool(forKey: "showSidebar") }
        bookmarks = d.array(forKey: "bookmarks") as? [[String: Any]] ?? []
    }

    func saveOptionPrefs() {
        let d = UserDefaults.standard
        d.set(optCase, forKey: "optCase")
        d.set(optWholeWord, forKey: "optWholeWord")
        d.set(optPath, forKey: "optPath")
        d.set(optRegex, forKey: "optRegex")
    }

    func currentOptions() -> SearchOptions {
        SearchOptions(matchCase: optCase, wholeWord: optWholeWord, matchPath: optPath, regex: optRegex, wildcardWholeName: true)
    }

    // MARK: Menus

    func buildMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 VelaFind", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 VelaFind", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 VelaFind", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // File
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "打开选中项", action: #selector(openSelected), keyEquivalent: "o").target = self
        let reveal = fileMenu.addItem(withTitle: "在访达中显示", action: #selector(revealSelected), keyEquivalent: "r")
        reveal.keyEquivalentModifierMask = [.command, .shift]; reveal.target = self
        let ql = fileMenu.addItem(withTitle: "快速查看", action: #selector(togglePreview), keyEquivalent: "y")
        ql.target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "重命名…", action: #selector(renameSelected), keyEquivalent: "").target = self
        let dup = fileMenu.addItem(withTitle: "复制副本", action: #selector(duplicateSelected), keyEquivalent: "d")
        dup.target = self
        fileMenu.addItem(withTitle: "复制到…", action: #selector(copyToSelected), keyEquivalent: "").target = self
        let trash = fileMenu.addItem(withTitle: "移到废纸篓", action: #selector(deleteSelected), keyEquivalent: "\u{8}")
        trash.keyEquivalentModifierMask = [.command]; trash.target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "导出结果…", action: #selector(exportAction), keyEquivalent: "e").target = self
        fileMenu.addItem(.separator())
        let rebuild = fileMenu.addItem(withTitle: "重建索引", action: #selector(rebuildAction), keyEquivalent: "b")
        rebuild.keyEquivalentModifierMask = [.command, .shift]; rebuild.target = self
        fileMenu.addItem(withTitle: "添加搜索文件夹…", action: #selector(addFolderAction), keyEquivalent: "").target = self
        fileMenu.addItem(withTitle: "重置为默认文件夹", action: #selector(resetFoldersAction), keyEquivalent: "").target = self
        fileItem.submenu = fileMenu

        // Edit
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let cp = editMenu.addItem(withTitle: "拷贝完整路径", action: #selector(copyPath), keyEquivalent: "c")
        cp.keyEquivalentModifierMask = [.command, .shift]; cp.target = self
        editMenu.addItem(withTitle: "拷贝文件名", action: #selector(copyName), keyEquivalent: "").target = self
        editMenu.addItem(withTitle: "拷贝所在文件夹路径", action: #selector(copyDir), keyEquivalent: "").target = self
        editItem.submenu = editMenu

        // View
        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "视图")
        let side = viewMenu.addItem(withTitle: "筛选栏", action: #selector(toggleSidebar), keyEquivalent: "s")
        side.keyEquivalentModifierMask = [.command, .option]; side.target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "聚焦搜索框", action: #selector(focusSearch), keyEquivalent: "f").target = self
        viewItem.submenu = viewMenu

        // Search
        let searchItem = NSMenuItem()
        mainMenu.addItem(searchItem)
        let searchMenu = NSMenu(title: "搜索")
        searchMenu.addItem(withTitle: "匹配大小写", action: #selector(toggleCase), keyEquivalent: "").target = self
        searchMenu.addItem(withTitle: "匹配全字", action: #selector(toggleWholeWord), keyEquivalent: "").target = self
        searchMenu.addItem(withTitle: "匹配路径", action: #selector(togglePath), keyEquivalent: "").target = self
        searchMenu.addItem(withTitle: "启用正则表达式", action: #selector(toggleRegex), keyEquivalent: "").target = self
        searchMenu.addItem(.separator())
        for (i, f) in filterDefs.enumerated() {
            let mi = searchMenu.addItem(withTitle: "筛选器：\(f.title)", action: #selector(selectFilterAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = i
        }
        searchMenu.addItem(.separator())
        let back = searchMenu.addItem(withTitle: "后退", action: #selector(historyBack), keyEquivalent: "[")
        back.target = self
        let fwd = searchMenu.addItem(withTitle: "前进", action: #selector(historyForward), keyEquivalent: "]")
        fwd.target = self
        searchItem.submenu = searchMenu

        // Bookmarks
        let bmItem = NSMenuItem()
        mainMenu.addItem(bmItem)
        let bmMenu = NSMenu(title: "书签")
        bmMenu.delegate = self
        bmItem.submenu = bmMenu

        // Window
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        // Help
        let helpItem = NSMenuItem()
        mainMenu.addItem(helpItem)
        let helpMenu = NSMenu(title: "帮助")
        helpMenu.addItem(withTitle: "搜索语法速查", action: #selector(showHelp), keyEquivalent: "?").target = self
        helpItem.submenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    // Bookmark menu is rebuilt each time it opens
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for (i, bm) in bookmarks.enumerated() {
            let name = bm["name"] as? String ?? "书签"
            let mi = menu.addItem(withTitle: name, action: #selector(applyBookmarkAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = i
        }
        if !bookmarks.isEmpty { menu.addItem(.separator()) }
        let add = menu.addItem(withTitle: "添加当前搜索为书签…", action: #selector(addBookmarkAction), keyEquivalent: "")
        add.target = self
        let clear = menu.addItem(withTitle: "清空书签", action: #selector(clearBookmarksAction), keyEquivalent: "")
        clear.target = self
        clear.isEnabled = !bookmarks.isEmpty
    }

    // MARK: Window & views

    func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 1120, height: 680)
        window = NSWindow(contentRect: rect,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "VelaFind"
        window.isRestorable = false
        window.minSize = NSSize(width: 760, height: 400)
        window.center()
        window.setFrameAutosaveName("VelaFindMainWindow")
        window.delegate = self

        let content = NSView()
        window.contentView = content

        // Sidebar
        sidebarEffect = NSVisualEffectView()
        sidebarEffect.translatesAutoresizingMaskIntoConstraints = false
        sidebarEffect.material = .sidebar
        sidebarEffect.blendingMode = .behindWindow
        sidebarEffect.state = .followsWindowActiveState
        content.addSubview(sidebarEffect)

        let sideTitle = NSTextField(labelWithString: "筛选器")
        sideTitle.translatesAutoresizingMaskIntoConstraints = false
        sideTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        sideTitle.textColor = .secondaryLabelColor
        sidebarEffect.addSubview(sideTitle)

        sidebar = SidebarController()
        sidebar.onSelect = { [weak self] idx in
            guard let self = self else { return }
            if self.selectedFilter != idx {
                self.selectedFilter = idx
                self.scheduleSearch(self.searchField.stringValue, commitHistory: false)
            }
        }
        let sideScroll = NSScrollView()
        sideScroll.translatesAutoresizingMaskIntoConstraints = false
        sideScroll.drawsBackground = false
        sideScroll.hasVerticalScroller = true
        sideScroll.autohidesScrollers = true
        sideScroll.borderType = .noBorder
        sideScroll.documentView = sidebar.table
        sidebarEffect.addSubview(sideScroll)

        // Right side
        let right = NSView()
        right.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(right)

        searchField = NSSearchField()
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.font = NSFont.systemFont(ofSize: 17)
        searchField.placeholderString = "搜索文件名或路径  ·  * ? \"词组\" | ! <分组>  ext: size: dm:  →"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.focusRingType = .none
        right.addSubview(searchField)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        tableView = ResultTableView()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 22
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.onEnter = { [weak self] in self?.openSelected() }
        tableView.onSpace = { [weak self] in self?.togglePreview() }
        tableView.headerView = NSTableHeaderView()
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)

        func addColumn(_ id: String, _ title: String, _ width: CGFloat, _ sortKey: String) {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = 50
            col.sortDescriptorPrototype = NSSortDescriptor(key: sortKey, ascending: true)
            tableView.addTableColumn(col)
        }
        addColumn("name", "名称", 280, "name")
        addColumn("dir", "所在文件夹", 345, "dir")
        addColumn("size", "大小", 78, "size")
        addColumn("mtime", "修改时间", 124, "mtime")

        scroll.documentView = tableView
        right.addSubview(scroll)

        let ctx = NSMenu()
        ctx.addItem(withTitle: "打开", action: #selector(openSelected), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "在访达中显示", action: #selector(revealSelected), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "快速查看", action: #selector(togglePreview), keyEquivalent: "").target = self
        ctx.addItem(.separator())
        ctx.addItem(withTitle: "重命名…", action: #selector(renameSelected), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "复制副本", action: #selector(duplicateSelected), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "复制到…", action: #selector(copyToSelected), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "移到废纸篓", action: #selector(deleteSelected), keyEquivalent: "").target = self
        ctx.addItem(.separator())
        ctx.addItem(withTitle: "拷贝完整路径", action: #selector(copyPath), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "拷贝文件名", action: #selector(copyName), keyEquivalent: "").target = self
        ctx.addItem(withTitle: "拷贝所在文件夹路径", action: #selector(copyDir), keyEquivalent: "").target = self
        tableView.menu = ctx

        statusLeft = NSTextField(labelWithString: "")
        statusLeft.translatesAutoresizingMaskIntoConstraints = false
        statusLeft.font = NSFont.systemFont(ofSize: 11)
        statusLeft.textColor = .secondaryLabelColor
        statusLeft.lineBreakMode = .byTruncatingTail
        statusLeft.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        right.addSubview(statusLeft)

        statusRight = NSTextField(labelWithString: "")
        statusRight.translatesAutoresizingMaskIntoConstraints = false
        statusRight.font = NSFont.systemFont(ofSize: 11)
        statusRight.textColor = .controlAccentColor
        statusRight.alignment = .right
        statusRight.lineBreakMode = .byTruncatingTail
        statusRight.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusRight.setContentHuggingPriority(.required, for: .horizontal)
        statusLeft.setContentHuggingPriority(.defaultLow, for: .horizontal)
        right.addSubview(statusRight)

        sidebarWidth = sidebarEffect.widthAnchor.constraint(equalToConstant: showSidebar ? 150 : 0)
        sidebarEffect.isHidden = !showSidebar

        NSLayoutConstraint.activate([
            sidebarEffect.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebarEffect.topAnchor.constraint(equalTo: content.topAnchor),
            sidebarEffect.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarWidth,

            sideTitle.topAnchor.constraint(equalTo: sidebarEffect.topAnchor, constant: 34),
            sideTitle.leadingAnchor.constraint(equalTo: sidebarEffect.leadingAnchor, constant: 16),

            sideScroll.topAnchor.constraint(equalTo: sideTitle.bottomAnchor, constant: 6),
            sideScroll.leadingAnchor.constraint(equalTo: sidebarEffect.leadingAnchor, constant: 0),
            sideScroll.trailingAnchor.constraint(equalTo: sidebarEffect.trailingAnchor, constant: 0),
            sideScroll.bottomAnchor.constraint(equalTo: sidebarEffect.bottomAnchor, constant: 0),

            right.leadingAnchor.constraint(equalTo: sidebarEffect.trailingAnchor),
            right.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            right.topAnchor.constraint(equalTo: content.topAnchor),
            right.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            searchField.topAnchor.constraint(equalTo: right.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -12),
            searchField.heightAnchor.constraint(equalToConstant: 26),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 0),
            scroll.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: 0),
            scroll.bottomAnchor.constraint(equalTo: statusLeft.topAnchor, constant: -4),

            statusLeft.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 12),
            statusLeft.bottomAnchor.constraint(equalTo: right.bottomAnchor, constant: -6),

            statusRight.leadingAnchor.constraint(equalTo: statusLeft.trailingAnchor, constant: 12),
            statusRight.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -12),
            statusRight.bottomAnchor.constraint(equalTo: right.bottomAnchor, constant: -6),
            statusRight.widthAnchor.constraint(lessThanOrEqualTo: right.widthAnchor, multiplier: 0.7)
        ])

        sidebar.select(index: 0)
        tableView.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
    }

    // MARK: Status

    func updateSubtitle() {
        var parts: [String] = []
        if isIndexing {
            parts.append("正在索引…")
        } else {
            if let u = lastUpdateAt {
                parts.append("实时同步中 · 索引更新于 " + dateFormatter.string(from: u))
            } else if let d = lastBuildAt {
                parts.append("完整重建于 " + dateFormatter.string(from: d))
            }
            if let b = lastBuildAt, let u = lastUpdateAt, abs(b.timeIntervalSince(u)) > 60 {
                parts.append("完整重建 " + dateFormatter.string(from: b))
            }
        }
        window.subtitle = parts.joined(separator: " · ")
    }

    func updateStatus() {
        var left: [String] = []
        if isIndexing {
            left.append("正在索引… " + formatCount(indexedCount) + " 项")
        } else {
            left.append(formatCount(totalCount) + " 个对象")
        }
        if let err = outcome.error {
            left.append("错误：" + err)
        } else if lastQuery.isEmpty && selectedFilter == 0 {
            if outcome.truncated {
                left.append("显示前 " + formatCount(results.count) + " 个")
            }
            left.append(String(format: "%.0f ms", searchTimeMS))
        } else {
            let countText = outcome.truncated ? formatCount(results.count) + "+" : formatCount(results.count)
            left.append("匹配 " + countText + " 项")
            left.append(String(format: "%.0f ms", searchTimeMS))
        }
        if !outcome.unsupported.isEmpty {
            left.append("忽略: " + outcome.unsupported.joined(separator: ","))
        }
        statusLeft.stringValue = left.joined(separator: "   ·   ")

        var rightParts: [String] = []
        let sel = tableView.selectedRowIndexes
        if !sel.isEmpty {
            var totalSize: Int64 = 0
            var fileCount = 0
            for i in sel where i < results.count {
                let it = results[i]
                if !it.isDir { totalSize += it.size; fileCount += 1 }
            }
            rightParts.append("已选 \(sel.count) 项" + (fileCount > 0 ? " · " + sizeFormatter.string(fromByteCount: totalSize) : ""))
        }
        if selectedFilter != 0, selectedFilter < filterDefs.count {
            rightParts.append("筛选: " + filterDefs[selectedFilter].title)
        }
        if optCase { rightParts.append("匹配大小写") }
        if optWholeWord { rightParts.append("匹配全字") }
        if optPath { rightParts.append("匹配路径") }
        if optRegex { rightParts.append("正则") }
        statusRight.stringValue = rightParts.joined(separator: " · ")
        updateSubtitle()
    }

    // MARK: Searching

    func controlTextDidChange(_ obj: Notification) {
        scheduleSearch(searchField.stringValue, commitHistory: true)
    }

    func scheduleSearch(_ raw: String, commitHistory: Bool, preserveSelection: Bool = false) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        lastQuery = q
        pendingSearch?.cancel()
        pendingCancel?.cancel()
        searchGen += 1
        let gen = searchGen
        let token = CancelToken()
        pendingCancel = token

        let opts = currentOptions()
        let fdef = filterDefs[min(max(selectedFilter, 0), filterDefs.count - 1)]
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !token.isCancelled else { return }
            let t0 = Date()
            let out = self.reader?.search(q, options: opts, filterExts: fdef.exts, foldersOnly: fdef.foldersOnly)
                ?? SearchOutcome()
            let ms = Date().timeIntervalSince(t0) * 1000
            DispatchQueue.main.async {
                if token.isCancelled || gen != self.searchGen { return }
                self.outcome = out
                self.results = out.items
                self.searchTimeMS = ms
                self.applySort(selectFirst: !preserveSelection)
                if commitHistory {
                    self.commitHistory(q)
                }
                self.updateStatus()
            }
        }
        pendingSearch = work
        if q.isEmpty {
            work.perform()   // empty query is the cheap "list everything" path
        } else {
            searchQueue.asyncAfter(deadline: .now() + 0.04, execute: work)
        }
    }

    func commitHistory(_ q: String) {
        if q.isEmpty { return }
        if historyIndex >= 0, historyIndex < history.count {
            let cur = history[historyIndex]
            if cur == q { return }
            if q.hasPrefix(cur) && !cur.isEmpty {
                history[historyIndex] = q
                return
            }
        }
        if historyIndex + 1 < history.count {
            history.removeSubrange((historyIndex + 1)...)
        }
        history.append(q)
        if history.count > 200 { history.removeFirst(history.count - 200) }
        historyIndex = history.count - 1
    }

    func historyGo(_ delta: Int) {
        let ni = historyIndex + delta
        guard ni >= 0, ni < history.count else { return }
        historyIndex = ni
        let q = history[ni]
        searchField.stringValue = q
        window.makeFirstResponder(searchField)
        scheduleSearch(q, commitHistory: false)
    }

    @objc func historyBack() { historyGo(-1) }
    @objc func historyForward() { historyGo(1) }

    func applySort(selectFirst: Bool) {
        if let sd = tableView.sortDescriptors.first {
            let asc = sd.ascending
            let key = sd.key ?? "name"
            results.sort { a, b in
                let r: ComparisonResult
                switch key {
                case "size":
                    r = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
                case "mtime":
                    r = a.mtime == b.mtime ? .orderedSame : (a.mtime < b.mtime ? .orderedAscending : .orderedDescending)
                case "dir":
                    r = a.dir.localizedStandardCompare(b.dir)
                default:
                    r = a.name.localizedStandardCompare(b.name)
                }
                let before: Bool
                if r == .orderedSame {
                    before = a.name.localizedStandardCompare(b.name) == .orderedAscending
                } else {
                    before = r == .orderedAscending
                }
                return asc ? before : !before
            }
        }
        tableView.reloadData()
        if selectFirst {
            if results.isEmpty {
                tableView.deselectAll(nil)
            } else {
                tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
        } else if let last = tableView.selectedRowIndexes.last, last >= results.count {
            tableView.deselectAll(nil)
        }
    }

    // MARK: Live updates

    func startWatcher() {
        let roots = loadRoots().filter { FileManager.default.fileExists(atPath: $0) }
        let rootsKey = roots.joined(separator: "\u{1F}")
        let d = UserDefaults.standard
        let savedRoots = d.string(forKey: "fseventRoots")
        let rootsChanged = savedRoots != rootsKey || rootsRebuildNeeded
        var since = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        if rootsChanged {
            // A rebuild is starting for a new root set; old event ids are irrelevant.
            appliedEventID = 0
            pendingEventID = 0
            reader?.setMeta("fseventAppliedId", "0")
        } else if pendingEventID > 0 {
            // In-process restart: pendingChanges already covers everything up to here.
            since = pendingEventID
        } else if appliedEventID > 0 {
            since = appliedEventID
        }
        d.set(rootsKey, forKey: "fseventRoots")
        watcher.start(roots: roots, since: since)
    }

    func handleFSEvents(paths: [String], full: Bool, eventID: FSEventStreamEventId) {
        if eventID > pendingEventID { pendingEventID = eventID }
        if full { pendingFullRebuild = true }
        var added = 0
        for p in paths where !p.isEmpty {
            if isExcludedFromIndex(p) || isWatcherNoise(p) { continue }
            if p.hasSuffix("/index.db") { continue }
            pendingChanges.insert(p)
            added += 1
        }
        if added == 0 && !full && !pendingFullRebuild && pendingChanges.isEmpty {
            // Only excluded/noise paths: the cursor can advance when nothing else is
            // in flight. Not persisted immediately; the next snapshot save carries it.
            if !isIndexing && syncInFlight == 0 && pendingEventID > appliedEventID {
                appliedEventID = pendingEventID
                reader?.setMeta("fseventAppliedId", "\(Int64(bitPattern: pendingEventID))")
            }
            return
        }
        if pendingChanges.count > 2000 {
            pendingFullRebuild = true
            pendingChanges.removeAll()
        }
        if changesScheduled { return }
        changesScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.flushChanges()
        }
    }

    func flushChanges() {
        changesScheduled = false
        if ProcessInfo.processInfo.environment["VELAFIND_TRACE"] != nil {
            NSLog("ff-watch: flush pending=%d full=%d indexing=%d", pendingChanges.count, pendingFullRebuild ? 1 : 0, isIndexing ? 1 : 0)
        }
        if isIndexing {
            // keep buffered; replayed when the rebuild finishes
            schedulePendingFlush()
            return
        }
        if pendingFullRebuild {
            pendingFullRebuild = false
            pendingChanges.removeAll()
            startIndex()
            return
        }
        let paths = Array(pendingChanges)
        pendingChanges.removeAll()
        let watermark = pendingEventID
        if paths.isEmpty { return }
        if ProcessInfo.processInfo.environment["VELAFIND_TRACE"] != nil {
            NSLog("ff-watch: flush paths=%@", paths.joined(separator: " | "))
        }
        syncIndexPaths(paths, watermark: watermark)
    }

    func markEventsApplied(_ watermark: FSEventStreamEventId) {
        guard watermark > appliedEventID else { return }
        guard pendingChanges.isEmpty, syncInFlight == 0, !pendingFullRebuild, !isIndexing else { return }
        appliedEventID = watermark
        reader?.setMeta("fseventAppliedId", "\(Int64(bitPattern: watermark))")
    }

    func schedulePendingFlush() {
        if changesScheduled { return }
        changesScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            self.changesScheduled = false
            self.flushChanges()
        }
    }

    /// Applies paths to the in-memory index off the main thread,
    /// then refreshes the current result list while keeping the selection position.
    func syncIndexPaths(_ paths: [String], watermark: FSEventStreamEventId? = nil) {
        if paths.isEmpty { return }
        let store = reader
        syncInFlight += 1
        indexQueue.async { [weak self] in
            _ = store?.syncChanges(paths: paths)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.syncInFlight = max(0, self.syncInFlight - 1)
                if let wm = watermark {
                    // Events newer than wm are either still pending (don't advance past
                    // them) or were filtered as noise while this sync was running.
                    let canAdvance = !self.isIndexing && !self.pendingFullRebuild
                    let target: FSEventStreamEventId
                    if canAdvance && self.pendingChanges.isEmpty && self.syncInFlight == 0 {
                        target = max(wm, self.pendingEventID)
                    } else {
                        target = wm
                    }
                    if canAdvance && target > self.appliedEventID {
                        self.appliedEventID = target
                        store?.setMeta("fseventAppliedId", "\(Int64(bitPattern: target))")
                    }
                }
                if self.isIndexing { return }
                self.totalCount = store?.count() ?? self.totalCount
                self.lastUpdateAt = Date()
                self.scheduleSearch(self.lastQuery, commitHistory: false, preserveSelection: true)
                self.updateStatus()
            }
        }
    }

    // MARK: Indexing

    func startAutoIndexIfNeeded() {
        if let d = lastBuildAt, totalCount > 0, Date().timeIntervalSince(d) < 12 * 3600 {
            return
        }
        startIndex()
    }

    func startIndex() {
        guard !isIndexing else { return }
        isIndexing = true
        indexedCount = 0
        lastProgressDraw = Date.distantPast
        updateStatus()

        let roots = loadRoots()
        // Watch new roots right away so changes happening during the rebuild are buffered.
        startWatcher()
        let store = reader
        indexQueue.async { [weak self] in
            guard let self = self else { return }
            guard let store = store else {
                DispatchQueue.main.async { self.isIndexing = false; self.updateStatus() }
                return
            }
            store.ensureSchema()
            let t0 = Date()
            let count = store.rebuild(roots: roots) { n in
                DispatchQueue.main.async { self.indexProgress(n) }
            }
            let nowStamp = "\(Int(Date().timeIntervalSince1970))"
            store.setMeta("indexRootsKey", roots.joined(separator: "\u{1F}"))
            store.setMeta("lastBuild", nowStamp)
            store.setMeta("lastUpdate", nowStamp)
            store.save()
            let elapsed = Date().timeIntervalSince(t0)
            DispatchQueue.main.async {
                self.isIndexing = false
                self.rootsRebuildNeeded = false
                self.totalCount = count
                self.lastBuildAt = Date()
                self.lastUpdateAt = self.lastBuildAt
                if self.lastQuery.isEmpty {
                    self.scheduleSearch("", commitHistory: false)
                } else {
                    self.scheduleSearch(self.lastQuery, commitHistory: false)
                }
                self.updateStatus()
                // apply events buffered while the rebuild was running
                if !self.pendingChanges.isEmpty || self.pendingFullRebuild {
                    self.changesScheduled = false
                    self.flushChanges()
                } else if self.pendingEventID > self.appliedEventID {
                    self.appliedEventID = self.pendingEventID
                    store.setMeta("fseventAppliedId", "\(Int64(bitPattern: self.pendingEventID))")
                    store.save()
                }
                NSLog("VelaFind index rebuilt: \(count) items in \(String(format: "%.1f", elapsed))s")
            }
        }
    }

    func indexProgress(_ n: Int) {
        indexedCount = n
        if Date().timeIntervalSince(lastProgressDraw) > 0.12 {
            lastProgressDraw = Date()
            updateStatus()
        }
    }

    // MARK: Selection helpers

    func selectedRowsOrClick() -> [Int] {
        let sel = tableView.selectedRowIndexes
        if !sel.isEmpty { return Array(sel) }
        let cr = tableView.clickedRow
        if cr >= 0 { return [cr] }
        return []
    }

    func selectedItemsForAction() -> [FileItem] {
        var rows = selectedRowsOrClick()
        if rows.isEmpty && !results.isEmpty { rows = [0] }
        return rows.filter { $0 >= 0 && $0 < results.count }.map { results[$0] }
    }

    // MARK: Actions

    @objc func focusSearch() {
        window.makeFirstResponder(searchField)
    }

    @objc func toggleSidebar() {
        showSidebar.toggle()
        sidebarEffect.isHidden = !showSidebar
        sidebarWidth.constant = showSidebar ? 150 : 0
        UserDefaults.standard.set(showSidebar, forKey: "showSidebar")
    }

    @objc func toggleCase() {
        optCase.toggle(); saveOptionPrefs()
        scheduleSearch(searchField.stringValue, commitHistory: false)
    }

    @objc func toggleWholeWord() {
        optWholeWord.toggle(); saveOptionPrefs()
        scheduleSearch(searchField.stringValue, commitHistory: false)
    }

    @objc func togglePath() {
        optPath.toggle(); saveOptionPrefs()
        scheduleSearch(searchField.stringValue, commitHistory: false)
    }

    @objc func toggleRegex() {
        optRegex.toggle(); saveOptionPrefs()
        scheduleSearch(searchField.stringValue, commitHistory: false)
    }

    @objc func selectFilterAction(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0, idx < filterDefs.count else { return }
        sidebar.select(index: idx)   // triggers onSelect -> search
    }

    @objc func tableDoubleClicked() {
        let r = tableView.clickedRow
        guard r >= 0, r < results.count else { return }
        openItem(results[r])
    }

    @objc func openSelected() {
        var rows = Array(tableView.selectedRowIndexes)
        if rows.isEmpty && !results.isEmpty { rows = [0] }
        for r in rows where r >= 0 && r < results.count {
            openItem(results[r])
        }
    }

    func openItem(_ item: FileItem) {
        let path = fullPath(item)
        if !FileManager.default.fileExists(atPath: path) {
            NSSound.beep()
            statusLeft.stringValue = "文件不存在：\(path)（索引可能已过期，按 ⌘⇧B 重建索引）"
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc func revealSelected() {
        let items = selectedItemsForAction()
        guard !items.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(items.map { URL(fileURLWithPath: fullPath($0)) })
    }

    func copyToPasteboard(_ strings: [String]) {
        guard !strings.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(strings.joined(separator: "\n"), forType: .string)
    }

    @objc func copyPath() {
        copyToPasteboard(selectedItemsForAction().map { fullPath($0) })
    }

    @objc func copyName() {
        copyToPasteboard(selectedItemsForAction().map { $0.name })
    }

    @objc func copyDir() {
        copyToPasteboard(selectedItemsForAction().map { $0.dir })
    }

    @objc func rebuildAction() {
        if isIndexing { return }
        startIndex()
    }

    @objc func addFolderAction() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "选择要加入索引的文件夹"
        panel.prompt = "添加并索引"
        if panel.runModal() == .OK {
            var roots = loadRoots()
            for url in panel.urls where !roots.contains(url.path) {
                roots.append(url.path)
            }
            UserDefaults.standard.set(roots, forKey: "roots")
            startIndex()
        }
    }

    @objc func resetFoldersAction() {
        UserDefaults.standard.removeObject(forKey: "roots")
        startIndex()
    }

    // MARK: File operations (rename / copy / delete)

    func showError(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: "好")
        a.runModal()
    }

    @objc func renameSelected() {
        let rows = selectedRowsOrClick()
        guard let r = rows.first, r >= 0, r < results.count else { NSSound.beep(); return }
        let item = results[r]
        let oldPath = fullPath(item)

        let alert = NSAlert()
        alert.messageText = "重命名"
        alert.informativeText = item.dir
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.stringValue = item.name
        alert.accessoryView = field
        alert.addButton(withTitle: "重命名")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        field.selectText(nil)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if newName.isEmpty || newName == item.name { return }
        if newName.contains("/") || newName == "." || newName == ".." {
            showError("名称无效", "文件名不能包含 “/”。")
            return
        }
        let newPath = item.dir == "/" ? "/" + newName : item.dir + "/" + newName
        // On case-insensitive APFS, "foo" -> "Foo" also reports that the path exists;
        // that is the same item and must be allowed.
        let caseOnlyRename = newPath.lowercased() == oldPath.lowercased()
        if FileManager.default.fileExists(atPath: newPath) && !caseOnlyRename {
            showError("无法重命名", "该位置已存在名为 “\(newName)” 的项目。")
            return
        }
        do {
            try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)
            statusLeft.stringValue = "已重命名为 \(newName)"
            syncIndexPaths([oldPath, newPath])
        } catch {
            showError("重命名失败", error.localizedDescription)
        }
    }

    func uniqueCopyName(for item: FileItem, in dir: String) -> String {
        let ext = item.isDir ? "" : (item.name as NSString).pathExtension
        let stem = ext.isEmpty ? item.name : (item.name as NSString).deletingPathExtension
        var candidate = ext.isEmpty ? "\(stem) 副本" : "\(stem) 副本.\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: dir + "/" + candidate) {
            candidate = ext.isEmpty ? "\(stem) 副本 \(n)" : "\(stem) 副本 \(n).\(ext)"
            n += 1
        }
        return candidate
    }

    /// 在同目录创建副本（相当于 Finder 的“复制”），文件本身的内容会被复制。
    @objc func duplicateSelected() {
        let rows = selectedRowsOrClick()
        guard !rows.isEmpty else { NSSound.beep(); return }
        let items = rows.filter { $0 >= 0 && $0 < results.count }.map { results[$0] }
        var changed: [String] = []
        for item in items {
            let src = fullPath(item)
            let copyName = uniqueCopyName(for: item, in: item.dir)
            let dst = item.dir == "/" ? "/" + copyName : item.dir + "/" + copyName
            do {
                try FileManager.default.copyItem(atPath: src, toPath: dst)
                changed.append(dst)
            } catch {
                showError("复制失败：\(item.name)", error.localizedDescription)
            }
        }
        if !changed.isEmpty {
            statusLeft.stringValue = "已创建 \(changed.count) 个副本"
            syncIndexPaths(changed)
        }
    }

    /// 复制到指定文件夹…
    @objc func copyToSelected() {
        let rows = selectedRowsOrClick()
        guard !rows.isEmpty else { NSSound.beep(); return }
        let items = rows.filter { $0 >= 0 && $0 < results.count }.map { results[$0] }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "选择复制到的目标文件夹"
        panel.prompt = "复制到这里"
        guard panel.runModal() == .OK, let dest = panel.url?.path else { return }
        var changed: [String] = []
        var conflicted: [String] = []
        for item in items {
            let src = fullPath(item)
            var dstName = item.name
            if FileManager.default.fileExists(atPath: dest + "/" + dstName) {
                // avoid silent overwrite: make a unique copy name
                let ext = item.isDir ? "" : (item.name as NSString).pathExtension
                let stem = ext.isEmpty ? item.name : (item.name as NSString).deletingPathExtension
                var n = 2
                repeat {
                    dstName = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
                    n += 1
                } while FileManager.default.fileExists(atPath: dest + "/" + dstName)
                conflicted.append(item.name)
            }
            let dst = dest == "/" ? "/" + dstName : dest + "/" + dstName
            do {
                try FileManager.default.copyItem(atPath: src, toPath: dst)
                changed.append(dst)
            } catch {
                showError("复制失败：\(item.name)", error.localizedDescription)
            }
        }
        if !changed.isEmpty {
            statusLeft.stringValue = "已复制 \(changed.count) 项到 \(dest)" + (conflicted.isEmpty ? "" : "（有同名项，已自动重命名）")
            syncIndexPaths(changed)
        }
    }

    /// 删除 = 移到废纸篓（macOS 上可恢复，相当于 Windows 回收站）。
    @objc func deleteSelected() {
        let rows = selectedRowsOrClick()
        guard !rows.isEmpty else { NSSound.beep(); return }
        let items = rows.filter { $0 >= 0 && $0 < results.count }.map { results[$0] }
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? "将“\(items[0].name)”移到废纸篓？" : "将 \(items.count) 个项目移到废纸篓？"
        alert.informativeText = "项目会进入废纸篓，之后仍可在访达中恢复。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var changed: [String] = []
        var failed: [String] = []
        for item in items {
            let p = fullPath(item)
            var trashURL: NSURL?
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: &trashURL)
                changed.append(p)
            } catch {
                failed.append("\(item.name)：\(error.localizedDescription)")
            }
        }
        if !changed.isEmpty {
            statusLeft.stringValue = "已将 \(changed.count) 项移到废纸篓"
            syncIndexPaths(changed)
        }
        if !failed.isEmpty {
            showError("部分项目未能删除", failed.joined(separator: "\n"))
        }
    }

    // MARK: Export

    @objc func exportAction() {
        guard !results.isEmpty else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.title = "导出搜索结果"
        panel.nameFieldStringValue = "VelaFind 导出.csv"
        panel.allowedFileTypes = ["csv", "txt"]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let isCSV = url.pathExtension.lowercased() != "txt"
        var text = ""
        if isCSV {
            text += "名称,完整路径,所在文件夹,大小(字节),修改时间,类型\r\n"
            for it in results {
                let cols = [it.name, fullPath(it), it.dir, "\(it.size)", dateString(it.mtime), it.isDir ? "文件夹" : "文件"]
                text += cols.map { csvQuote($0) }.joined(separator: ",") + "\r\n"
            }
        } else {
            for it in results {
                text += fullPath(it) + "\r\n"
            }
        }
        var data = Data()
        if isCSV { data.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
        data.append(text.data(using: .utf8) ?? Data())
        do {
            try data.write(to: url)
            statusLeft.stringValue = "已导出 \(formatCount(results.count)) 项 → \(url.path)"
        } catch {
            let alert = NSAlert()
            alert.messageText = "导出失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func csvQuote(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    // MARK: Bookmarks

    @objc func addBookmarkAction() {
        let alert = NSAlert()
        alert.messageText = "添加书签"
        alert.informativeText = "保存当前搜索、筛选器、搜索选项和排序方式"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = lastQuery.isEmpty ? filterDefs[selectedFilter].title : lastQuery
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            let sd = tableView.sortDescriptors.first
            let bm: [String: Any] = [
                "name": name,
                "query": lastQuery,
                "filter": selectedFilter,
                "case": optCase,
                "ww": optWholeWord,
                "path": optPath,
                "regex": optRegex,
                "sortKey": sd?.key ?? "name",
                "sortAsc": sd?.ascending ?? true
            ]
            bookmarks.append(bm)
            UserDefaults.standard.set(bookmarks, forKey: "bookmarks")
            statusLeft.stringValue = "已添加书签：\(name)"
        }
    }

    @objc func applyBookmarkAction(_ sender: NSMenuItem) {
        let i = sender.tag
        guard i >= 0, i < bookmarks.count else { return }
        let bm = bookmarks[i]
        optCase = bm["case"] as? Bool ?? false
        optWholeWord = bm["ww"] as? Bool ?? false
        optPath = bm["path"] as? Bool ?? false
        optRegex = bm["regex"] as? Bool ?? false
        saveOptionPrefs()
        selectedFilter = bm["filter"] as? Int ?? 0
        sidebar.select(index: selectedFilter)
        if let sd = tableView.sortDescriptors.first {
            let newAsc = bm["sortAsc"] as? Bool ?? true
            if sd.key != bm["sortKey"] as? String || sd.ascending != newAsc {
                tableView.sortDescriptors = [NSSortDescriptor(key: bm["sortKey"] as? String ?? "name", ascending: newAsc)]
            }
        }
        let q = bm["query"] as? String ?? ""
        searchField.stringValue = q
        window.makeFirstResponder(searchField)
        scheduleSearch(q, commitHistory: false)
    }

    @objc func clearBookmarksAction() {
        bookmarks.removeAll()
        UserDefaults.standard.removeObject(forKey: "bookmarks")
        statusLeft.stringValue = "已清空书签"
    }

    // MARK: Quick Look

    @objc func togglePreview() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else {
            if selectedRowsOrClick().isEmpty { NSSound.beep(); return }
            panel.dataSource = self
            panel.delegate = self
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        return selectedRowsOrClick().isEmpty ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let rows = selectedRowsOrClick()
        guard let r = rows.first, r >= 0, r < results.count else { return nil }
        return URL(fileURLWithPath: fullPath(results[r])) as NSURL
    }

    // MARK: Help

    @objc func showHelp() {
        let alert = NSAlert()
        alert.messageText = "VelaFind 搜索语法速查"
        alert.informativeText = """
        空格 = 与      | = 或      ! = 非      < > 或 ( ) = 分组      " " = 词组
        * = 任意字符    ? = 单个字符（通配符匹配整个文件名）
        ext:pdf;docx   size:>10mb   size:1mb..100mb   dm:today   dc:thisyear
        dm:2026-01-01..2026-12-31   len:>20   startwith:报告   endwith:.pdf
        parent:~/Documents   file:   folder:   dupe:   sizedupe:   count:100
        content:关键词   doc:   pic:   audio:   video:   zip:   exe:
        修饰符：case:  nocase:  path:  nopath:  ww:  wfn:  regex:  noregex:
        正则：regex:^IMG_\\d+\\.jpg$   或使用「搜索 → 启用正则表达式」
        """
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openSelected), #selector(revealSelected), #selector(copyPath),
             #selector(copyName), #selector(copyDir), #selector(togglePreview),
             #selector(renameSelected), #selector(duplicateSelected), #selector(copyToSelected),
             #selector(deleteSelected):
            return !results.isEmpty && !tableView.selectedRowIndexes.isEmpty
        case #selector(rebuildAction):
            return !isIndexing
        case #selector(historyBack):
            return historyIndex > 0
        case #selector(historyForward):
            return historyIndex + 1 < history.count
        case #selector(toggleCase):
            menuItem.state = optCase ? .on : .off; return true
        case #selector(toggleWholeWord):
            menuItem.state = optWholeWord ? .on : .off; return true
        case #selector(togglePath):
            menuItem.state = optPath ? .on : .off; return true
        case #selector(toggleRegex):
            menuItem.state = optRegex ? .on : .off; return true
        case #selector(toggleSidebar):
            menuItem.state = showSidebar ? .on : .off; return true
        case #selector(selectFilterAction(_:)):
            menuItem.state = (menuItem.tag == selectedFilter) ? .on : .off; return true
        default:
            return true
        }
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, row >= 0, row < results.count else { return nil }
        let item = results[row]
        let colId = column.identifier.rawValue
        let cellId = NSUserInterfaceItemIdentifier("cell-" + colId)

        var cell = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTableCellView
        if cell == nil {
            cell = makeResultCell(columnId: colId, cellId: cellId)
        }
        guard let c = cell else { return nil }

        switch colId {
        case "name":
            c.textField?.stringValue = item.name
            c.imageView?.image = item.isDir ? AppDelegate.folderIcon : AppDelegate.fileIcon
            c.imageView?.contentTintColor = item.isDir ? .controlAccentColor : .tertiaryLabelColor
        case "dir":
            c.textField?.stringValue = item.dir
        case "size":
            c.textField?.stringValue = sizeString(item.size, isDir: item.isDir)
        case "mtime":
            c.textField?.stringValue = dateString(item.mtime)
        default:
            break
        }
        return c
    }

    func makeResultCell(columnId: String, cellId: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = cellId

        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.font = NSFont.systemFont(ofSize: 13)
        tf.cell?.usesSingleLineMode = true
        cell.addSubview(tf)
        cell.textField = tf

        var leading: CGFloat = 6
        if columnId == "name" {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyDown
            cell.addSubview(iv)
            cell.imageView = iv
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16)
            ])
            leading = 25
        }

        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: leading),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        if columnId == "size" {
            tf.alignment = .right
            tf.textColor = .secondaryLabelColor
        } else if columnId == "dir" || columnId == "mtime" {
            tf.textColor = .secondaryLabelColor
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        applySort(selectFirst: false)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateStatus()
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row >= 0, row < results.count else { return nil }
        let item = results[row]
        let url = URL(fileURLWithPath: fullPath(item), isDirectory: item.isDir)
        let pb = NSPasteboardItem()
        pb.setString(url.absoluteString, forType: .fileURL)
        return pb
    }
}

// MARK: - CLI entry points

let cliArgs = CommandLine.arguments

if cliArgs.contains("--index-cli") {
    let extraRoots = Array(cliArgs.drop(while: { $0 != "--index-cli" }).dropFirst())
    let roots = extraRoots.isEmpty ? loadRoots() : extraRoots
    let db = try! Database(path: dbPath(), readOnly: false)
    db.ensureSchema()
    let t0 = Date()
    let n = db.rebuild(roots: roots) { c in
        if c % 100000 == 0 {
            FileHandle.standardError.write("scanned \(c)\n".data(using: .utf8)!)
        }
    }
    let stamp = "\(Int(Date().timeIntervalSince1970))"
    db.setMeta("indexRootsKey", roots.joined(separator: "\u{1F}"))
    db.setMeta("lastBuild", stamp)
    db.setMeta("lastUpdate", stamp)
    db.save()
    db.close()
    print("indexed=\(n) elapsed=\(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    exit(0)
}

if let i = cliArgs.firstIndex(of: "--search"), i + 1 < cliArgs.count {
    let q = cliArgs[i + 1]
    guard let db = try? Database(path: dbPath(), readOnly: true) else {
        print("cannot open db")
        exit(1)
    }
    let t0 = Date()
    let out = db.search(q, options: SearchOptions(), filterExts: nil, foldersOnly: false)
    let ms = Date().timeIntervalSince(t0) * 1000
    for r in out.items.prefix(12) {
        print(fullPath(r))
    }
    print("count=\(out.items.count)\(out.truncated ? "+" : "") time=\(String(format: "%.1f", ms))ms total=\(db.count()) error=\(out.error ?? "-") unsupported=\(out.unsupported)")
    exit(0)
}

if cliArgs.contains("--sync-cli") {
    let paths = Array(cliArgs.drop(while: { $0 != "--sync-cli" }).dropFirst())
    guard let db = try? Database(path: dbPath(), readOnly: false) else {
        print("cannot open db")
        exit(1)
    }
    db.setIndexRoots(loadRoots())
    let n = db.syncChanges(paths: paths)
    print("synced=\(n) total=\(db.count())")
    db.close()
    exit(0)
}

// MARK: - App entry point

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.regular)
app.run()