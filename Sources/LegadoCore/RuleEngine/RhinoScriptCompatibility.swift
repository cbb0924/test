import Foundation

/// 兼容旧版 Rhino 可解析、但 JavaScriptCore 拒绝的书源 JavaScript 写法。
enum RhinoScriptCompatibility {
    /// Rhino 允许箭头函数省略数组解构参数的括号（如 `.map([a,b] => ...)`），
    /// 标准 JavaScript 要求写成 `.map(([a,b]) => ...)`。这里只在 `[...]` 后紧跟
    /// `=>` 时补括号，同时跳过字符串、正则、注释和模板字面量中的相同文本。
    static func normalize(_ script: String) -> String {
        guard script.contains("=>"), script.contains("[") else { return script }
        return normalizeCharacters(Array(script))
    }

    /// `jsLib` 既可能是普通共享脚本，也可能是 `{ "库名": "脚本地址" }` 形式的 JSON 配置。
    /// 内置可识别的脚本库（CryptoJS）直接注入离线实现，避免依赖运行时下载。
    static func prepareLibrary(_ library: String) -> String {
        let trimmed = library.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let data = trimmed.data(using: .utf8),
           let raw = try? JSONSerialization.jsonObject(with: data),
           let object = raw as? [String: String] {
            var scripts: [String] = []
            var injectedCryptoJS = false
            for key in object.keys.sorted() {
                let value = object[key] ?? ""
                let name = key.lowercased()
                let location = value.lowercased()
                let wantsCryptoJS = name.contains("crypto")
                    || location.contains("crypto-js")
                    || location.contains("crypto.js")
                if wantsCryptoJS, !injectedCryptoJS, !EmbeddedCryptoJS.source.isEmpty {
                    scripts.append(EmbeddedCryptoJS.source)
                    injectedCryptoJS = true
                }
            }
            return scripts.joined(separator: "\n;\n")
        }
        return normalize(trimmed)
    }

    private static let regexAllowedKeywords: Set<String> = [
        "return", "typeof", "case", "in", "of", "new", "delete",
        "void", "instanceof", "do", "else", "yield", "await", "throw"
    ]

    private static func normalizeCharacters(_ chars: [Character]) -> String {
        var out: [Character] = []
        out.reserveCapacity(chars.count + 16)
        let count = chars.count
        var index = 0
        var regexAllowed = true

        while index < count {
            let char = chars[index]
            if char == "\"" || char == "'" {
                copyQuoted(chars, index: &index, into: &out)
                regexAllowed = false
                continue
            }
            if char == "`" {
                copyTemplate(chars, index: &index, into: &out)
                regexAllowed = false
                continue
            }
            if char == "/", index + 1 < count, chars[index + 1] == "/" {
                while index < count, chars[index] != "\n" {
                    out.append(chars[index])
                    index += 1
                }
                continue
            }
            if char == "/", index + 1 < count, chars[index + 1] == "*" {
                out.append("/")
                out.append("*")
                index += 2
                while index < count {
                    if chars[index] == "*", index + 1 < count, chars[index + 1] == "/" {
                        out.append("*")
                        out.append("/")
                        index += 2
                        break
                    }
                    out.append(chars[index])
                    index += 1
                }
                continue
            }
            if char == "/", regexAllowed {
                copyRegex(chars, index: &index, into: &out)
                regexAllowed = false
                continue
            }
            if char == "[" {
                if let end = matchingBracketEnd(chars, from: index), followsArrow(chars, from: end) {
                    out.append("(")
                    out.append(contentsOf: chars[index..<end])
                    out.append(")")
                    index = end
                    regexAllowed = false
                    continue
                }
                out.append(char)
                index += 1
                regexAllowed = false
                continue
            }
            if char.isWhitespace {
                out.append(char)
                index += 1
                continue
            }
            if char.isLetter || char == "_" || char == "$" {
                let start = index
                index += 1
                while index < count {
                    let next = chars[index]
                    if next.isLetter || next.isNumber || next == "_" || next == "$" {
                        index += 1
                    } else {
                        break
                    }
                }
                let word = String(chars[start..<index])
                out.append(contentsOf: word)
                regexAllowed = regexAllowedKeywords.contains(word)
                continue
            }
            if char.isNumber {
                let start = index
                index += 1
                while index < count {
                    let next = chars[index]
                    if next.isNumber || next.isLetter || next == "_" || next == "." {
                        index += 1
                    } else {
                        break
                    }
                }
                out.append(contentsOf: chars[start..<index])
                regexAllowed = false
                continue
            }
            switch char {
            case "(":
                out.append(char)
                index += 1
                regexAllowed = true
            case ")":
                out.append(char)
                index += 1
                regexAllowed = false
            case "{":
                out.append(char)
                index += 1
                regexAllowed = true
            case "}":
                out.append(char)
                index += 1
                regexAllowed = false
            case ",", ";", ":":
                out.append(char)
                index += 1
                regexAllowed = true
            case ".":
                out.append(char)
                index += 1
                regexAllowed = false
            case "+", "-":
                if index + 1 < count, chars[index + 1] == char {
                    out.append(char)
                    out.append(char)
                    index += 2
                    regexAllowed = false
                } else {
                    out.append(char)
                    index += 1
                    regexAllowed = true
                }
            case "*", "%", "&", "|", "^", "!", "~", "=", "<", ">", "?":
                out.append(char)
                index += 1
                regexAllowed = true
            default:
                out.append(char)
                index += 1
                regexAllowed = false
            }
        }
        return String(out)
    }

    private static func copyQuoted(_ chars: [Character], index: inout Int, into out: inout [Character]) {
        let quote = chars[index]
        out.append(quote)
        index += 1
        while index < chars.count {
            let char = chars[index]
            out.append(char)
            index += 1
            if char == "\\", index < chars.count {
                out.append(chars[index])
                index += 1
                continue
            }
            if char == quote { break }
        }
    }

    private static func copyTemplate(_ chars: [Character], index: inout Int, into out: inout [Character]) {
        out.append(chars[index])
        index += 1
        let count = chars.count
        while index < count {
            let char = chars[index]
            if char == "\\", index + 1 < count {
                out.append(char)
                out.append(chars[index + 1])
                index += 2
                continue
            }
            if char == "`" {
                out.append(char)
                index += 1
                return
            }
            if char == "$", index + 1 < count, chars[index + 1] == "{" {
                out.append("$")
                out.append("{")
                index += 2
                var depth = 1
                while index < count, depth > 0 {
                    let inner = chars[index]
                    if inner == "\"" || inner == "'" {
                        copyQuoted(chars, index: &index, into: &out)
                        continue
                    }
                    if inner == "`" {
                        copyTemplate(chars, index: &index, into: &out)
                        continue
                    }
                    if inner == "{" { depth += 1 }
                    else if inner == "}" { depth -= 1 }
                    out.append(inner)
                    index += 1
                }
                continue
            }
            out.append(char)
            index += 1
        }
    }

    private static func copyRegex(_ chars: [Character], index: inout Int, into out: inout [Character]) {
        let count = chars.count
        out.append(chars[index])
        index += 1
        var inCharacterClass = false
        while index < count {
            let char = chars[index]
            if char == "\\", index + 1 < count {
                out.append(char)
                out.append(chars[index + 1])
                index += 2
                continue
            }
            out.append(char)
            index += 1
            if char == "[" { inCharacterClass = true }
            else if char == "]" { inCharacterClass = false }
            else if char == "/", !inCharacterClass { break }
            else if char == "\n" { break }
        }
        while index < count, chars[index].isLetter {
            out.append(chars[index])
            index += 1
        }
    }

    private static func matchingBracketEnd(_ chars: [Character], from start: Int) -> Int? {
        var depth = 0
        var index = start
        while index < chars.count {
            let char = chars[index]
            if char == "\"" || char == "'" {
                let quote = char
                index += 1
                while index < chars.count {
                    if chars[index] == "\\", index + 1 < chars.count {
                        index += 2
                        continue
                    }
                    if chars[index] == quote {
                        index += 1
                        break
                    }
                    index += 1
                }
                continue
            }
            if char == "[" { depth += 1 }
            else if char == "]" {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return nil
    }

    private static func followsArrow(_ chars: [Character], from start: Int) -> Bool {
        var index = start
        while index < chars.count, chars[index].isWhitespace { index += 1 }
        return index + 1 < chars.count && chars[index] == "=" && chars[index + 1] == ">"
    }
}
