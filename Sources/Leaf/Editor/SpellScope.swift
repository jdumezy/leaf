import Foundation

/// Decides whether a word in plain text should be spell checked: not inside the
/// options `[...]` of a command, nor inside an argument of a non-prose command
/// such as `\usepackage{...}`, `\label{...}`, `\cite{...}` or `\newcommand{...}{...}`.
enum SpellScope {
    private static let nonProse: Set<String> = [
        "documentclass", "usepackage", "RequirePackage", "LoadClass", "PassOptionsToPackage",
        "label", "ref", "eqref", "pageref", "autoref", "cref", "Cref", "nameref", "vref",
        "nocite", "bibliography", "bibliographystyle", "addbibresource",
        "input", "include", "includeonly", "subfile", "includegraphics", "graphicspath",
        "newcommand", "renewcommand", "providecommand", "DeclareMathOperator", "DeclareRobustCommand",
        "newenvironment", "renewenvironment", "newtheorem", "theoremstyle", "def", "let",
        "url", "href", "hypersetup", "email",
        "setlength", "addtolength", "setcounter", "addtocounter", "stepcounter", "value",
        "usetikzlibrary", "tikzset", "pgfplotsset", "usepgfplotslibrary", "tikzstyle",
        "definecolor", "color", "textcolor", "colorbox", "pagecolor", "rowcolor", "cellcolor",
        "begin", "end", "verb", "lstinline", "mintinline", "inputminted", "lstinputlisting",
        "texttt", "path", "inst", "author", "authorrunning", "institute", "affiliation", "address", "orcidID", "usetheme", "usecolortheme", "usefonttheme",
        "setbeamertemplate", "setbeamercolor", "setbeamerfont", "pagestyle", "thispagestyle",
        "numberwithin", "newacronym", "newglossaryentry", "gls", "Gls", "acrshort", "acrlong", "ac",
        "selectlanguage", "foreignlanguage", "hspace", "vspace", "rule", "resizebox", "scalebox",
    ]

    /// Most characters scanned backwards when looking for enclosing groups.
    private static let window = 2000

    static func shouldCheck(_ text: NSString, at location: Int) -> Bool {
        let floor = max(0, location - window)
        var i = location - 1
        var depthBrace = 0, depthBracket = 0
        while i >= floor {
            let c = text.character(at: i)
            switch c {
            case 0x7D /* } */: if !isEscaped(text, i) { depthBrace += 1 }
            case 0x5D /* ] */: if !isEscaped(text, i) { depthBracket += 1 }
            case 0x5B /* [ */:
                if !isEscaped(text, i) {
                    if depthBracket > 0 { depthBracket -= 1 }
                    else if commandBefore(text, i, floor: floor) != nil { return false }
                }
            case 0x7B /* { */:
                if !isEscaped(text, i) {
                    if depthBrace > 0 { depthBrace -= 1 }
                    else if let name = commandBefore(text, i, floor: floor),
                            nonProse.contains(name) || name.hasSuffix("cite") || name.hasPrefix("cite")
                                || name.hasSuffix("ref") {
                        return false
                    }
                    // A prose command or a bare group: keep looking outwards.
                }
            case 0x0A /* newline */:
                // Two newlines in a row end a paragraph: no argument spans that in practice.
                if i > floor, text.character(at: i - 1) == 0x0A, depthBrace == 0 { return true }
            default: break
            }
            i -= 1
        }
        return true
    }

    private static func isEscaped(_ text: NSString, _ index: Int) -> Bool {
        var n = 0, j = index - 1
        while j >= 0, text.character(at: j) == 0x5C { n += 1; j -= 1 }
        return n % 2 == 1
    }

    /// The command that owns the group opening at `open`, skipping earlier argument groups:
    /// for `\newcommand{\x}[1]{` it returns "newcommand".
    private static func commandBefore(_ text: NSString, _ open: Int, floor: Int) -> String? {
        var j = open - 1
        while j >= floor {
            let c = text.character(at: j)
            if c == 0x20 || c == 0x09 || c == 0x2A /* * */ { j -= 1; continue }
            if c == 0x7D || c == 0x5D {
                // Skip a balanced earlier argument.
                let close = c, openChar: unichar = c == 0x7D ? 0x7B : 0x5B
                var depth = 0
                while j >= floor {
                    let d = text.character(at: j)
                    if d == close, !isEscaped(text, j) { depth += 1 }
                    else if d == openChar, !isEscaped(text, j) { depth -= 1; if depth == 0 { break } }
                    j -= 1
                }
                j -= 1
                continue
            }
            break
        }
        // Read a command name ending at j.
        let end = j + 1
        while j >= floor, isLetter(text.character(at: j)) { j -= 1 }
        guard j >= floor, end > j + 1, text.character(at: j) == 0x5C else { return nil }
        return text.substring(with: NSRange(location: j + 1, length: end - j - 1))
    }

    private static func isLetter(_ c: unichar) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x40
    }
}
