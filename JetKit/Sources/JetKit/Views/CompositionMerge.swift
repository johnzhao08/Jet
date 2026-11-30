import Foundation

/// Reapplies what the user composed (IME) onto a text that was reloaded from outside meanwhile.
/// Never drops either side: an unambiguous edit is replayed in place; an ambiguous one keeps the
/// external text and appends the user's inserted text after it.
enum CompositionMerge {
    struct Result: Equatable {
        var text: String
        /// Where the cursor belongs: just after the user's text.
        var cursor: Int
        /// True when the edit overlapped the external change and was appended instead of replayed.
        var conflicted: Bool
    }

    static func merge(base: String, local: String, external: String) -> Result {
        if local == external { return Result(text: local, cursor: local.utf16.count, conflicted: false) }
        let b = Array(base.utf16), l = Array(local.utf16), e = Array(external.utf16)
        let (p, s) = changed(b, l)
        if b == l { return Result(text: external, cursor: e.count, conflicted: false) }
        if b == e { return Result(text: local, cursor: l.count - s, conflicted: false) }
        let replacement = Array(l[p..<(l.count - s)])
        let bEnd = b.count - s
        let (ep, es) = changed(b, e)
        let externalEnd = b.count - es
        // Touching edits are ambiguous (which one comes first?), so only a gap between them is safe.
        if bEnd < ep || p > externalEnd {
            let delta = e.count - b.count
            let start = bEnd < ep ? p : p + delta
            let end = bEnd < ep ? bEnd : bEnd + delta
            var out = e
            out.replaceSubrange(start..<end, with: replacement)
            return Result(text: String(decoding: out, as: UTF16.self), cursor: start + replacement.count, conflicted: false)
        }
        var out = e
        if !replacement.isEmpty {
            if let last = out.last, last != 10 { out.append(10) }
            out.append(contentsOf: replacement)
        }
        return Result(text: String(decoding: out, as: UTF16.self), cursor: out.count, conflicted: true)
    }

    /// The common prefix and suffix lengths (UTF-16) of two texts, aligned to extended grapheme
    /// clusters in both so a combining mark, ZWJ sequence, flag or jamo is never split.
    private static func changed(_ a: [UInt16], _ b: [UInt16]) -> (prefix: Int, suffix: Int) {
        let aBounds = boundaries(a), bBounds = boundaries(b)
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        while p > 0, !(aBounds.contains(p) && bBounds.contains(p)) { p -= 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        while s > 0, !(aBounds.contains(a.count - s) && bBounds.contains(b.count - s)) { s -= 1 }
        return (p, s)
    }

    /// UTF-16 offsets at which a grapheme cluster starts or the text ends.
    private static func boundaries(_ units: [UInt16]) -> Set<Int> {
        let text = String(decoding: units, as: UTF16.self)
        var out: Set<Int> = [units.count]
        for index in text.indices { out.insert(index.utf16Offset(in: text)) }
        return out
    }
}
