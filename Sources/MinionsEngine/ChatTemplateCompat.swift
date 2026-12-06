import Foundation

/// Rewrites of model chat templates that Jinja2 accepts but swift-jinja (the template engine
/// under MLX) rejects, so a model whose template trips one still loads (D-132). Pure text: the
/// rendered prompt is the same as Jinja2's.
public enum ChatTemplateCompat {
    /// The fixed template, or `nil` when it needs no change.
    ///
    /// swift-jinja lexes `call` as the `{% call %}` keyword everywhere, while Jinja2 only treats
    /// it so at the start of a statement; Qwen4's template uses `call` as a loop variable. Every
    /// `call` used as a variable in a `{% %}` or `{{ }}` tag becomes `call_`. Text, comments,
    /// strings, attributes (`x.call`) and `{% call %}` blocks are left alone.
    public static func fixed(_ template: String) -> String? {
        let dropped = droppingTojsonArguments(template)
        guard let renamed = renamingCall(dropped ?? template) else { return dropped }
        return renamed
    }

    /// D-138: swift-jinja's `tojson` accepts only `indent` and `ensure_ascii`; Inkling 2's template
    /// passes `sort_keys` and `separators` (key order and spacing only), so those calls become a
    /// plain `tojson`.
    static func droppingTojsonArguments(_ template: String) -> String? {
        let quoted = #"(?:"[^"]*"|'[^']*')"#
        let argument =
            #"(?:sort_keys\s*=\s*(?:true|false|True|False)|separators\s*=\s*\(\s*"#
            + quoted + #"\s*,\s*"# + quoted + #"\s*\))"#
        let pattern = #"tojson\(\s*"# + argument + #"(?:\s*,\s*"# + argument + #")*\s*\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(template.startIndex..., in: template)
        guard regex.firstMatch(in: template, range: range) != nil else { return nil }
        return regex.stringByReplacingMatches(in: template, range: range, withTemplate: "tojson")
    }

    static func renamingCall(_ template: String) -> String? {
        let chars = Array(template)
        var out = ""
        out.reserveCapacity(chars.count + 16)
        var changed = false
        var i = 0
        while i < chars.count {
            guard chars[i] == "{", i + 1 < chars.count, "%{#".contains(chars[i + 1]) else {
                out.append(chars[i])
                i += 1
                continue
            }
            let open = chars[i + 1]
            let close: Character = open == "{" ? "}" : open
            // The tag runs to its closing `%}`, `}}` or `#}` outside strings.
            var j = i + 2
            var quote: Character?
            while j + 1 < chars.count {
                let c = chars[j]
                if let q = quote {
                    if c == "\\" {
                        j += 2
                        continue
                    }
                    if c == q { quote = nil }
                } else if open != "#", c == "'" || c == "\"" {
                    quote = c
                } else if c == close, chars[j + 1] == "}" {
                    break
                }
                j += 1
            }
            let end = min(j + 2, chars.count)
            let tag = String(chars[i..<end])
            if open == "#" {
                out += tag
            } else {
                let fixedTag = renameCall(in: chars, from: i + 2, to: j, statement: open == "%")
                if let fixedTag {
                    out += "{" + String(open) + fixedTag + String(chars[j..<end])
                    changed = true
                } else {
                    out += tag
                }
            }
            i = end
        }
        return changed ? out : nil
    }

    /// The tag's inside with `call` variables renamed, or `nil` if there were none.
    private static func renameCall(
        in chars: [Character],
        from start: Int,
        to end: Int,
        statement: Bool
    ) -> String? {
        var out = ""
        var changed = false
        var firstWord = true
        var k = start
        while k < end {
            let c = chars[k]
            if c == "'" || c == "\"" {
                var m = k + 1
                while m < end, chars[m] != c { m += chars[m] == "\\" ? 2 : 1 }
                let stop = min(m + 1, end)
                out += String(chars[k..<stop])
                k = stop
                firstWord = false
                continue
            }
            if c.isLetter || c == "_" {
                var m = k
                while m < end, chars[m].isLetter || chars[m].isNumber || chars[m] == "_" { m += 1 }
                let word = String(chars[k..<m])
                let afterDot = k > start && chars[k - 1] == "."
                if word == "call", !afterDot, !(statement && firstWord) {
                    out += "call_"
                    changed = true
                } else {
                    out += word
                }
                firstWord = false
                k = m
                continue
            }
            if !(c.isWhitespace || c == "-" || c == "+") { firstWord = false }
            out.append(c)
            k += 1
        }
        return changed ? out : nil
    }
}
