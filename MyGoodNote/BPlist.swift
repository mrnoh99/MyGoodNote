import Foundation

/// 바이너리 plist(bplist00)의 값. Foundation의 PropertyListSerialization은 NSKeyedArchiver의 UID(객체 참조 번호)를
/// 숫자로 내주지 않아, GoodNotes 4 문서의 .record · .annotation 파일을 읽으려고 직접 파서를 둡니다.
indirect enum BValue {
    case null
    case bool(Bool)
    case int(Int)
    case real(Double)
    case date(Double)
    case data(Data)
    case string(String)
    case uid(Int)
    case array([BValue])
    case dict([String: BValue])
}

enum BPlist {
    static func parse(_ d: Data) -> BValue? {
        let b = [UInt8](d)
        guard b.count > 40, Array(b[0..<8]) == Array("bplist00".utf8) else { return nil }
        let t = b.count - 32
        let offSize = Int(b[t + 6]), refSize = Int(b[t + 7])
        guard offSize > 0, offSize <= 8, refSize > 0, refSize <= 8 else { return nil }

        func be(_ at: Int, _ n: Int) -> Int? {
            guard at >= 0, n >= 0, at + n <= b.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<n { v = (v << 8) | UInt64(b[at + i]) }
            return Int(truncatingIfNeeded: v)
        }
        guard let num = be(t + 8, 8), let top = be(t + 16, 8), let tableOff = be(t + 24, 8), num > 0, top < num else { return nil }
        var offsets: [Int] = []
        offsets.reserveCapacity(num)
        for i in 0..<num {
            guard let o = be(tableOff + i * offSize, offSize), o < t else { return nil }
            offsets.append(o)
        }

        /// 길이: 낮은 4비트, 15이면 뒤따르는 정수 객체
        func count(_ pos: Int, _ info: Int) -> (n: Int, next: Int)? {
            if info != 0xF { return (info, pos + 1) }
            guard pos + 1 < b.count else { return nil }
            let m = b[pos + 1]
            guard m >> 4 == 0x1 else { return nil }
            let size = 1 << Int(m & 0xF)
            guard let n = be(pos + 2, size), n >= 0 else { return nil }
            return (n, pos + 2 + size)
        }

        func object(_ index: Int, _ depth: Int) -> BValue? {
            guard depth < 64, index >= 0, index < num else { return nil }
            let pos = offsets[index]
            let marker = b[pos]
            let kind = marker >> 4, info = Int(marker & 0xF)
            switch kind {
            case 0x0:
                switch info { case 0x8: return .bool(false); case 0x9: return .bool(true); default: return .null }
            case 0x1:
                guard let v = be(pos + 1, 1 << info) else { return nil }
                return .int(v)
            case 0x2:
                let size = 1 << info
                guard pos + 1 + size <= b.count else { return nil }
                var u: UInt64 = 0
                for i in 0..<size { u = (u << 8) | UInt64(b[pos + 1 + i]) }
                if size == 4 { return .real(Double(Float(bitPattern: UInt32(truncatingIfNeeded: u)))) }
                if size == 8 { return .real(Double(bitPattern: u)) }
                return nil
            case 0x3:
                guard pos + 9 <= b.count else { return nil }
                var u: UInt64 = 0
                for i in 0..<8 { u = (u << 8) | UInt64(b[pos + 1 + i]) }
                return .date(Double(bitPattern: u))
            case 0x4:
                guard let (n, s) = count(pos, info), s + n <= b.count else { return nil }
                return .data(Data(b[s..<(s + n)]))
            case 0x5:
                guard let (n, s) = count(pos, info), s + n <= b.count else { return nil }
                return .string(String(decoding: b[s..<(s + n)], as: UTF8.self))
            case 0x6:
                guard let (n, s) = count(pos, info), s + 2 * n <= b.count else { return nil }
                return .string(String(data: Data(b[s..<(s + 2 * n)]), encoding: .utf16BigEndian) ?? "")
            case 0x8:
                guard let v = be(pos + 1, info + 1) else { return nil }
                return .uid(v)
            case 0xA:
                guard let (n, s) = count(pos, info), s + n * refSize <= b.count else { return nil }
                var out: [BValue] = []
                out.reserveCapacity(n)
                for i in 0..<n {
                    guard let r = be(s + i * refSize, refSize), let v = object(r, depth + 1) else { return nil }
                    out.append(v)
                }
                return .array(out)
            case 0xD:
                guard let (n, s) = count(pos, info), s + 2 * n * refSize <= b.count else { return nil }
                var out: [String: BValue] = [:]
                for i in 0..<n {
                    guard let kr = be(s + i * refSize, refSize), let vr = be(s + (n + i) * refSize, refSize),
                          case .string(let key)? = object(kr, depth + 1), let v = object(vr, depth + 1) else { return nil }
                    out[key] = v
                }
                return .dict(out)
            default:
                return nil
            }
        }
        return object(top, 0)
    }
}

/// NSKeyedArchiver로 저장된 파일: $objects 배열 속 객체들이 UID로 서로를 가리킵니다
struct KeyedArchive {
    let objects: [BValue]
    let root: BValue

    init?(_ data: Data) {
        guard case .dict(let top)? = BPlist.parse(data),
              case .array(let objs)? = top["$objects"],
              case .dict(let t)? = top["$top"],
              case .uid(let r)? = t["root"], r < objs.count else { return nil }
        objects = objs
        root = objs[r]
    }

    /// UID이면 가리키는 객체를, 아니면 값 그대로
    func resolve(_ v: BValue?) -> BValue? {
        guard let v else { return nil }
        if case .uid(let i) = v { return i < objects.count ? objects[i] : nil }
        return v
    }

    func field(_ obj: BValue?, _ key: String) -> BValue? {
        guard case .dict(let d)? = obj else { return nil }
        return resolve(d[key])
    }

    func className(_ obj: BValue?) -> String? {
        guard case .dict(let d)? = obj, let cls = resolve(d["$class"]), case .string(let n)? = field(cls, "$classname") else { return nil }
        return n
    }

    /// NSArray / NSSet / NSMutableArray 의 원소들(NS.objects)
    func items(_ obj: BValue?) -> [BValue] {
        guard case .array(let a)? = field(obj, "NS.objects") else { return [] }
        return a.compactMap { resolve($0) }
    }

    static func int(_ v: BValue?) -> Int? { if case .int(let i)? = v { return i }; return nil }
    static func real(_ v: BValue?) -> Double? {
        switch v { case .real(let r)?: return r; case .int(let i)?: return Double(i); default: return nil }
    }
    static func string(_ v: BValue?) -> String? { if case .string(let s)? = v { return s }; return nil }
}
