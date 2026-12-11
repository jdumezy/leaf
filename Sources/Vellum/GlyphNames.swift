import Foundation

/// Glyph names → Unicode, for fonts without a ToUnicode map: the names TeX fonts use (Computer
/// Modern, Latin Modern, AMS, cm-super), `uniXXXX`/`uXXXX` names and `a_b` ligature names.
enum GlyphNames {
    static func unicode(_ name: String) -> String? {
        if let s = table[name] { return s }
        if name.count == 1, let c = name.unicodeScalars.first, c.isASCII, CharacterSet.letters.contains(c) { return name }
        if name.hasPrefix("uni"), name.count >= 7 {
            var scalars = String.UnicodeScalarView()
            var rest = Substring(name.dropFirst(3))
            while rest.count >= 4 {
                guard let v = UInt32(rest.prefix(4), radix: 16), let u = Unicode.Scalar(v) else { break }
                scalars.append(u)
                rest = rest.dropFirst(4)
            }
            if !scalars.isEmpty { return String(scalars) }
        }
        if name.hasPrefix("u"), (5...7).contains(name.count), let v = UInt32(name.dropFirst(), radix: 16),
           let u = Unicode.Scalar(v) {
            return String(Character(u))
        }
        if let dot = name.firstIndex(of: "."), dot != name.startIndex {
            return unicode(String(name[..<dot]))
        }
        if name.contains("_") {
            let parts = name.split(separator: "_").map { unicode(String($0)) }
            if parts.allSatisfy({ $0 != nil }) { return parts.map { $0! }.joined() }
        }
        return nil
    }

    private static let table: [String: String] = {
        var t: [String: String] = [:]
        for (i, n) in Encodings.asciiNames.enumerated() { t[n] = String(Character(Unicode.Scalar(UInt8(32 + i)))) }
        t["quotesingle"] = "'"; t["grave"] = "`"
        let pairs: [(String, String)] = [
            ("quoteright", "’"), ("quoteleft", "‘"), ("quotedblleft", "“"), ("quotedblright", "”"),
            ("quotesinglbase", "‚"), ("quotedblbase", "„"), ("guillemotleft", "«"), ("guillemotright", "»"),
            ("guilsinglleft", "‹"), ("guilsinglright", "›"), ("endash", "–"), ("emdash", "—"),
            ("hyphen", "-"), ("sfthyphen", "-"), ("minus", "−"), ("ellipsis", "…"), ("bullet", "•"),
            ("dagger", "†"), ("daggerdbl", "‡"), ("section", "§"), ("paragraph", "¶"), ("periodcentered", "·"),
            ("exclamdown", "¡"), ("questiondown", "¿"), ("cent", "¢"), ("sterling", "£"), ("yen", "¥"),
            ("Euro", "€"), ("euro", "€"), ("currency", "¤"), ("florin", "ƒ"), ("perthousand", "‰"),
            ("copyright", "©"), ("registered", "®"), ("trademark", "™"), ("degree", "°"),
            ("ordfeminine", "ª"), ("ordmasculine", "º"), ("fraction", "⁄"), ("brokenbar", "¦"),
            ("ff", "ff"), ("fi", "fi"), ("fl", "fl"), ("ffi", "ffi"), ("ffl", "ffl"), ("ft", "ft"), ("st", "st"),
            ("dotlessi", "ı"), ("dotlessj", "ȷ"), ("germandbls", "ß"), ("AE", "Æ"), ("ae", "æ"), ("OE", "Œ"),
            ("oe", "œ"), ("Oslash", "Ø"), ("oslash", "ø"), ("Lslash", "Ł"), ("lslash", "ł"), ("Eth", "Ð"),
            ("eth", "ð"), ("Thorn", "Þ"), ("thorn", "þ"), ("Eng", "Ŋ"), ("eng", "ŋ"), ("visiblespace", "␣"),
            ("acute", "´"), ("circumflex", "ˆ"), ("tilde", "˜"), ("macron", "¯"), ("breve", "˘"),
            ("dotaccent", "˙"), ("dieresis", "¨"), ("ring", "˚"), ("cedilla", "¸"), ("hungarumlaut", "˝"),
            ("ogonek", "˛"), ("caron", "ˇ"), ("perpendicular", "⊥"),
            // Greek
            ("Alpha", "Α"), ("Beta", "Β"), ("Gamma", "Γ"), ("Delta", "Δ"), ("Epsilon", "Ε"), ("Zeta", "Ζ"),
            ("Eta", "Η"), ("Theta", "Θ"), ("Iota", "Ι"), ("Kappa", "Κ"), ("Lambda", "Λ"), ("Mu", "Μ"),
            ("Nu", "Ν"), ("Xi", "Ξ"), ("Omicron", "Ο"), ("Pi", "Π"), ("Rho", "Ρ"), ("Sigma", "Σ"), ("Tau", "Τ"),
            ("Upsilon", "Υ"), ("Upsilon1", "ϒ"), ("Phi", "Φ"), ("Chi", "Χ"), ("Psi", "Ψ"), ("Omega", "Ω"),
            ("alpha", "α"), ("beta", "β"), ("gamma", "γ"), ("delta", "δ"), ("epsilon", "ϵ"), ("epsilon1", "ε"),
            ("zeta", "ζ"), ("eta", "η"), ("theta", "θ"), ("theta1", "ϑ"), ("iota", "ι"), ("kappa", "κ"),
            ("lambda", "λ"), ("mu", "μ"), ("nu", "ν"), ("xi", "ξ"), ("omicron", "ο"), ("pi", "π"), ("pi1", "ϖ"),
            ("rho", "ρ"), ("rho1", "ϱ"), ("sigma", "σ"), ("sigma1", "ς"), ("tau", "τ"), ("upsilon", "υ"),
            ("phi", "ϕ"), ("phi1", "φ"), ("chi", "χ"), ("psi", "ψ"), ("omega", "ω"), ("omega1", "ϖ"),
            // Math (cmsy, cmmi, cmex, msam, msbm)
            ("multiply", "×"), ("divide", "÷"), ("plusminus", "±"), ("minusplus", "∓"), ("asteriskmath", "∗"),
            ("diamondmath", "⋄"), ("circleplus", "⊕"), ("circleminus", "⊖"), ("circlemultiply", "⊗"),
            ("circledivide", "⊘"), ("circledot", "⊙"), ("circlecopyrt", "◯"), ("openbullet", "◦"),
            ("equivasymptotic", "≍"), ("equivalence", "≡"), ("reflexsubset", "⊆"), ("reflexsuperset", "⊇"),
            ("lessequal", "≤"), ("greaterequal", "≥"), ("precedesequal", "⪯"), ("followsequal", "⪰"),
            ("similar", "∼"), ("approxequal", "≈"), ("propersubset", "⊂"), ("propersuperset", "⊃"),
            ("lessmuch", "≪"), ("greatermuch", "≫"), ("precedes", "≺"), ("follows", "≻"),
            ("arrowleft", "←"), ("arrowright", "→"), ("arrowup", "↑"), ("arrowdown", "↓"), ("arrowboth", "↔"),
            ("arrownortheast", "↗"), ("arrowsoutheast", "↘"), ("similarequal", "≃"), ("arrowdblleft", "⇐"),
            ("arrowdblright", "⇒"), ("arrowdblup", "⇑"), ("arrowdbldown", "⇓"), ("arrowdblboth", "⇔"),
            ("arrownorthwest", "↖"), ("arrowsouthwest", "↙"), ("proportional", "∝"), ("prime", "′"),
            ("infinity", "∞"), ("element", "∈"), ("owner", "∋"), ("triangle", "△"), ("triangleinv", "▽"),
            ("negationslash", "̸"), ("mapsto", "↦"), ("universal", "∀"), ("existential", "∃"),
            ("logicalnot", "¬"), ("emptyset", "∅"), ("Rfractur", "ℜ"), ("Ifractur", "ℑ"), ("latticetop", "⊤"),
            ("aleph", "ℵ"), ("union", "∪"), ("intersection", "∩"), ("unionmulti", "⊎"), ("logicaland", "∧"),
            ("logicalor", "∨"), ("turnstileleft", "⊢"), ("turnstileright", "⊣"), ("floorleft", "⌊"),
            ("floorright", "⌋"), ("ceilingleft", "⌈"), ("ceilingright", "⌉"), ("angbracketleft", "⟨"),
            ("angbracketright", "⟩"), ("bardbl", "‖"), ("arrowbothv", "↕"), ("arrowdblbothv", "⇕"),
            ("radical", "√"), ("coproduct", "∐"), ("nabla", "∇"), ("integral", "∫"), ("unionsq", "⊔"),
            ("intersectionsq", "⊓"), ("subsetsqequal", "⊑"), ("supersetsqequal", "⊒"), ("club", "♣"),
            ("diamond", "♢"), ("heart", "♡"), ("spade", "♠"), ("partialdiff", "∂"), ("weierstrass", "℘"),
            ("lscript", "ℓ"), ("dotlessi", "ı"), ("vector", "⃗"), ("tie", "⁀"), ("star", "⋆"),
            ("harpoonleftbt", "↽"), ("harpoonlefttp", "↼"), ("harpoonrightbt", "⇁"), ("harpoonrighttp", "⇀"),
            ("slurbelow", "⌣"), ("slurabove", "⌢"), ("flat", "♭"), ("natural", "♮"), ("sharp", "♯"),
            ("summation", "∑"), ("product", "∏"), ("contintegral", "∮"), ("summationtext", "∑"),
            ("summationdisplay", "∑"), ("producttext", "∏"), ("productdisplay", "∏"), ("integraltext", "∫"),
            ("integraldisplay", "∫"), ("uniondisplay", "⋃"), ("uniontext", "⋃"), ("intersectiondisplay", "⋂"),
            ("intersectiontext", "⋂"), ("circleplusdisplay", "⨁"), ("circletimesdisplay", "⨂"),
            ("notelement", "∉"), ("notequal", "≠"), ("therefore", "∴"), ("angle", "∠"), ("dotmath", "⋅"),
            ("checkmark", "✓"), ("maltesecross", "✠"), ("square", "□"), ("squaresolid", "■"),
            ("lessorequalslant", "⩽"), ("greaterorequalslant", "⩾"), ("defines", "≜"),
            ("parenleftbig", "("), ("parenrightbig", ")"), ("parenleftBig", "("), ("parenrightBig", ")"),
            ("parenleftbigg", "("), ("parenrightbigg", ")"), ("parenleftBigg", "("), ("parenrightBigg", ")"),
            ("bracketleftbig", "["), ("bracketrightbig", "]"), ("bracketleftBig", "["), ("bracketrightBig", "]"),
            ("bracketleftbigg", "["), ("bracketrightbigg", "]"), ("bracketleftBigg", "["), ("bracketrightBigg", "]"),
            ("braceleftbig", "{"), ("bracerightbig", "}"), ("braceleftBig", "{"), ("bracerightBig", "}"),
            ("braceleftbigg", "{"), ("bracerightbigg", "}"), ("braceleftBigg", "{"), ("bracerightBigg", "}"),
            ("slashbig", "/"), ("slashBig", "/"), ("radicalbig", "√"), ("radicalBig", "√"), ("radicalbigg", "√"),
            // Accented letters
            ("Aacute", "Á"), ("Agrave", "À"), ("Acircumflex", "Â"), ("Adieresis", "Ä"), ("Atilde", "Ã"),
            ("Aring", "Å"), ("Ccedilla", "Ç"), ("Eacute", "É"), ("Egrave", "È"), ("Ecircumflex", "Ê"),
            ("Edieresis", "Ë"), ("Iacute", "Í"), ("Igrave", "Ì"), ("Icircumflex", "Î"), ("Idieresis", "Ï"),
            ("Ntilde", "Ñ"), ("Oacute", "Ó"), ("Ograve", "Ò"), ("Ocircumflex", "Ô"), ("Odieresis", "Ö"),
            ("Otilde", "Õ"), ("Uacute", "Ú"), ("Ugrave", "Ù"), ("Ucircumflex", "Û"), ("Udieresis", "Ü"),
            ("Yacute", "Ý"), ("Ydieresis", "Ÿ"), ("Scaron", "Š"), ("Zcaron", "Ž"), ("Ccaron", "Č"),
            ("aacute", "á"), ("agrave", "à"), ("acircumflex", "â"), ("adieresis", "ä"), ("atilde", "ã"),
            ("aring", "å"), ("ccedilla", "ç"), ("eacute", "é"), ("egrave", "è"), ("ecircumflex", "ê"),
            ("edieresis", "ë"), ("iacute", "í"), ("igrave", "ì"), ("icircumflex", "î"), ("idieresis", "ï"),
            ("ntilde", "ñ"), ("oacute", "ó"), ("ograve", "ò"), ("ocircumflex", "ô"), ("odieresis", "ö"),
            ("otilde", "õ"), ("uacute", "ú"), ("ugrave", "ù"), ("ucircumflex", "û"), ("udieresis", "ü"),
            ("yacute", "ý"), ("ydieresis", "ÿ"), ("scaron", "š"), ("zcaron", "ž"), ("ccaron", "č"),
            ("ecaron", "ě"), ("rcaron", "ř"), ("nacute", "ń"), ("sacute", "ś"), ("zacute", "ź"),
            ("zdotaccent", "ż"), ("aogonek", "ą"), ("eogonek", "ę"), ("cacute", "ć"),
        ]
        for (k, v) in pairs { t[k] = v }
        return t
    }()
}
