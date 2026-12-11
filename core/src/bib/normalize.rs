use std::borrow::Cow;

// Keep display capitalization, while making both TeX and Unicode spellings of
// accented Latin names searchable with the same spelling.
pub(super) fn clean(raw: &str) -> Cow<'_, str> {
    let raw = raw.trim();
    if raw
        .bytes()
        .all(|b| matches!(b, b' '..=b'~') && !matches!(b, b'{' | b'}' | b'\\' | b'~'))
    {
        return Cow::Borrowed(raw);
    }
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars().peekable();
    let mut space = false;
    while let Some(c) = chars.next() {
        match c {
            '{' | '}' | '\u{0300}'..='\u{036f}' => continue,
            '~' => {
                space = true;
                continue;
            }
            c if c.is_whitespace() => {
                space = true;
                continue;
            }
            '\\' => {
                let Some(next) = chars.next() else {
                    push(&mut out, &mut space, "\\");
                    break;
                };
                if matches!(
                    next,
                    '\'' | '"'
                        | '`'
                        | '^'
                        | '~'
                        | '='
                        | '.'
                        | 'u'
                        | 'v'
                        | 'H'
                        | 'c'
                        | 'k'
                        | 'b'
                        | 'd'
                        | 'r'
                        | 't'
                ) && (!next.is_ascii_alphabetic()
                    || chars.peek().is_none_or(|c| !c.is_ascii_alphabetic()))
                {
                    while chars.next_if(|c| c.is_whitespace()).is_some() {}
                    continue;
                }
                if next.is_ascii_alphabetic() {
                    let mut command = String::new();
                    command.push(next);
                    while let Some(c) = chars.next_if(char::is_ascii_alphabetic) {
                        command.push(c);
                    }
                    let replacement = match command.as_str() {
                        "i" => "i",
                        "j" => "j",
                        "l" => "l",
                        "L" => "L",
                        "o" => "o",
                        "O" => "O",
                        "ss" => "ss",
                        "ae" => "ae",
                        "AE" => "AE",
                        "oe" => "oe",
                        "OE" => "OE",
                        "aa" => "a",
                        "AA" => "A",
                        "ij" => "ij",
                        "IJ" => "IJ",
                        "dh" => "d",
                        "DH" => "D",
                        "texttt" | "textsf" | "textbf" | "textit" | "textsc" | "textrm"
                        | "textnormal" | "emph" | "rm" | "it" | "bf" | "sc" | "sf" | "tt"
                        | "protect" | "relax" => "",
                        "textendash" => "\u{2013}",
                        "textemdash" => "\u{2014}",
                        "textquoteright" => "'",
                        "textquoteleft" => "`",
                        // A command applied to a braced argument (\text{LWE},
                        // \mathsf{AC}, \url{...}, \textcommabelow{t}): keep the
                        // argument only. Gluing the name to it once braces are
                        // removed ("\textLWE") would hide the word from search.
                        _ if chars.clone().find(|c| !c.is_whitespace()) == Some('{') => "",
                        _ => {
                            push(&mut out, &mut space, "\\");
                            out.push_str(&command);
                            continue;
                        }
                    };
                    if !replacement.is_empty() {
                        push(&mut out, &mut space, replacement);
                    }
                    while chars.next_if(|c| c.is_whitespace()).is_some() {}
                } else {
                    push(&mut out, &mut space, next.encode_utf8(&mut [0; 4]));
                }
            }
            c => {
                let mut utf8 = [0; 4];
                push(
                    &mut out,
                    &mut space,
                    fold(c).unwrap_or_else(|| c.encode_utf8(&mut utf8)),
                );
            }
        }
    }
    Cow::Owned(out)
}

fn push(out: &mut String, space: &mut bool, text: &str) {
    if *space && !out.is_empty() {
        out.push(' ');
    }
    *space = false;
    out.push_str(text);
}

fn fold(c: char) -> Option<&'static str> {
    Some(match c {
        'À' | 'Á' | 'Â' | 'Ã' | 'Ä' | 'Å' | 'Ā' | 'Ă' | 'Ą' | 'Ǎ' | 'Ǟ' | 'Ǡ' | 'Ǻ' | 'Ȁ' | 'Ȃ'
        | 'Ȧ' | 'Ḁ' | 'Ạ' | 'Ả' | 'Ấ' | 'Ầ' | 'Ẩ' | 'Ẫ' | 'Ậ' | 'Ắ' | 'Ằ' | 'Ẳ' | 'Ẵ' | 'Ặ' => {
            "A"
        }
        'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'ā' | 'ă' | 'ą' | 'ǎ' | 'ǟ' | 'ǡ' | 'ǻ' | 'ȁ' | 'ȃ'
        | 'ȧ' | 'ḁ' | 'ạ' | 'ả' | 'ấ' | 'ầ' | 'ẩ' | 'ẫ' | 'ậ' | 'ắ' | 'ằ' | 'ẳ' | 'ẵ' | 'ặ' => {
            "a"
        }
        'Æ' | 'Ǣ' | 'Ǽ' => "AE",
        'æ' | 'ǣ' | 'ǽ' => "ae",
        'Ç' | 'Ć' | 'Ĉ' | 'Ċ' | 'Č' | 'Ḉ' => "C",
        'ç' | 'ć' | 'ĉ' | 'ċ' | 'č' | 'ḉ' => "c",
        'Ð' | 'Ď' | 'Đ' | 'Ḋ' | 'Ḍ' | 'Ḏ' | 'Ḑ' | 'Ḓ' => "D",
        'ð' | 'ď' | 'đ' | 'ḋ' | 'ḍ' | 'ḏ' | 'ḑ' | 'ḓ' => "d",
        'È' | 'É' | 'Ê' | 'Ë' | 'Ē' | 'Ĕ' | 'Ė' | 'Ę' | 'Ě' | 'Ȅ' | 'Ȇ' | 'Ȩ' | 'Ḕ' | 'Ḗ' | 'Ḙ'
        | 'Ḛ' | 'Ḝ' | 'Ẹ' | 'Ẻ' | 'Ẽ' | 'Ế' | 'Ề' | 'Ể' | 'Ễ' | 'Ệ' => "E",
        'è' | 'é' | 'ê' | 'ë' | 'ē' | 'ĕ' | 'ė' | 'ę' | 'ě' | 'ȅ' | 'ȇ' | 'ȩ' | 'ḕ' | 'ḗ' | 'ḙ'
        | 'ḛ' | 'ḝ' | 'ẹ' | 'ẻ' | 'ẽ' | 'ế' | 'ề' | 'ể' | 'ễ' | 'ệ' => "e",
        'Ĝ' | 'Ğ' | 'Ġ' | 'Ģ' | 'Ǧ' | 'Ǵ' | 'Ḡ' => "G",
        'ĝ' | 'ğ' | 'ġ' | 'ģ' | 'ǧ' | 'ǵ' | 'ḡ' => "g",
        'Ĥ' | 'Ħ' | 'Ȟ' | 'Ḣ' | 'Ḥ' | 'Ḧ' | 'Ḩ' | 'Ḫ' => "H",
        'ĥ' | 'ħ' | 'ȟ' | 'ḣ' | 'ḥ' | 'ḧ' | 'ḩ' | 'ḫ' | 'ẖ' => "h",
        'Ì' | 'Í' | 'Î' | 'Ï' | 'Ĩ' | 'Ī' | 'Ĭ' | 'Į' | 'İ' | 'Ǐ' | 'Ȉ' | 'Ȋ' | 'Ḭ' | 'Ḯ' | 'Ỉ'
        | 'Ị' => "I",
        'ì' | 'í' | 'î' | 'ï' | 'ĩ' | 'ī' | 'ĭ' | 'į' | 'ı' | 'ǐ' | 'ȉ' | 'ȋ' | 'ḭ' | 'ḯ' | 'ỉ'
        | 'ị' => "i",
        'Ĳ' => "IJ",
        'ĳ' => "ij",
        'Ĵ' => "J",
        'ĵ' | 'ǰ' => "j",
        'Ķ' | 'Ǩ' | 'Ḱ' | 'Ḳ' | 'Ḵ' => "K",
        'ķ' | 'ǩ' | 'ḱ' | 'ḳ' | 'ḵ' => "k",
        'Ĺ' | 'Ļ' | 'Ľ' | 'Ŀ' | 'Ł' | 'Ḷ' | 'Ḹ' | 'Ḻ' | 'Ḽ' => "L",
        'ĺ' | 'ļ' | 'ľ' | 'ŀ' | 'ł' | 'ḷ' | 'ḹ' | 'ḻ' | 'ḽ' => "l",
        'Ñ' | 'Ń' | 'Ņ' | 'Ň' | 'Ǹ' | 'Ṅ' | 'Ṇ' | 'Ṉ' | 'Ṋ' => "N",
        'ñ' | 'ń' | 'ņ' | 'ň' | 'ǹ' | 'ṅ' | 'ṇ' | 'ṉ' | 'ṋ' => "n",
        'Ò' | 'Ó' | 'Ô' | 'Õ' | 'Ö' | 'Ø' | 'Ō' | 'Ŏ' | 'Ő' | 'Ǒ' | 'Ơ' | 'Ǫ' | 'Ǭ' | 'Ȍ' | 'Ȏ'
        | 'Ȫ' | 'Ȭ' | 'Ȯ' | 'Ȱ' | 'Ṍ' | 'Ṏ' | 'Ṑ' | 'Ṓ' | 'Ọ' | 'Ỏ' | 'Ố' | 'Ồ' | 'Ổ' | 'Ỗ'
        | 'Ộ' | 'Ớ' | 'Ờ' | 'Ở' | 'Ỡ' | 'Ợ' => "O",
        'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'ō' | 'ŏ' | 'ő' | 'ǒ' | 'ơ' | 'ǫ' | 'ǭ' | 'ȍ' | 'ȏ'
        | 'ȫ' | 'ȭ' | 'ȯ' | 'ȱ' | 'ṍ' | 'ṏ' | 'ṑ' | 'ṓ' | 'ọ' | 'ỏ' | 'ố' | 'ồ' | 'ổ' | 'ỗ'
        | 'ộ' | 'ớ' | 'ờ' | 'ở' | 'ỡ' | 'ợ' => "o",
        'Œ' => "OE",
        'œ' => "oe",
        'Ŕ' | 'Ŗ' | 'Ř' | 'Ȑ' | 'Ȓ' | 'Ṙ' | 'Ṛ' | 'Ṝ' | 'Ṟ' => "R",
        'ŕ' | 'ŗ' | 'ř' | 'ȑ' | 'ȓ' | 'ṙ' | 'ṛ' | 'ṝ' | 'ṟ' => "r",
        'Ś' | 'Ŝ' | 'Ş' | 'Š' | 'Ș' | 'Ṡ' | 'Ṣ' | 'Ṥ' | 'Ṧ' | 'Ṩ' => "S",
        'ś' | 'ŝ' | 'ş' | 'š' | 'ș' | 'ſ' | 'ṡ' | 'ṣ' | 'ṥ' | 'ṧ' | 'ṩ' => "s",
        'ẞ' => "SS",
        'ß' => "ss",
        'Ţ' | 'Ť' | 'Ŧ' | 'Ț' | 'Ṫ' | 'Ṭ' | 'Ṯ' | 'Ṱ' => "T",
        'ţ' | 'ť' | 'ŧ' | 'ț' | 'ṫ' | 'ṭ' | 'ṯ' | 'ṱ' | 'ẗ' => "t",
        'Þ' => "TH",
        'þ' => "th",
        'Ù' | 'Ú' | 'Û' | 'Ü' | 'Ũ' | 'Ū' | 'Ŭ' | 'Ů' | 'Ű' | 'Ų' | 'Ǔ' | 'Ư' | 'Ǖ' | 'Ǘ' | 'Ǚ'
        | 'Ǜ' | 'Ȕ' | 'Ȗ' | 'Ṳ' | 'Ṵ' | 'Ṷ' | 'Ṹ' | 'Ṻ' | 'Ụ' | 'Ủ' | 'Ứ' | 'Ừ' | 'Ử' | 'Ữ'
        | 'Ự' => "U",
        'ù' | 'ú' | 'û' | 'ü' | 'ũ' | 'ū' | 'ŭ' | 'ů' | 'ű' | 'ų' | 'ǔ' | 'ư' | 'ǖ' | 'ǘ' | 'ǚ'
        | 'ǜ' | 'ȕ' | 'ȗ' | 'ṳ' | 'ṵ' | 'ṷ' | 'ṹ' | 'ṻ' | 'ụ' | 'ủ' | 'ứ' | 'ừ' | 'ử' | 'ữ'
        | 'ự' => "u",
        'Ŵ' | 'Ẁ' | 'Ẃ' | 'Ẅ' | 'Ẇ' | 'Ẉ' => "W",
        'ŵ' | 'ẁ' | 'ẃ' | 'ẅ' | 'ẇ' | 'ẉ' | 'ẘ' => "w",
        'Ý' | 'Ŷ' | 'Ÿ' | 'Ȳ' | 'Ẏ' | 'Ỳ' | 'Ỵ' | 'Ỷ' | 'Ỹ' => "Y",
        'ý' | 'ÿ' | 'ŷ' | 'ȳ' | 'ẏ' | 'ẙ' | 'ỳ' | 'ỵ' | 'ỷ' | 'ỹ' => "y",
        'Ź' | 'Ż' | 'Ž' | 'Ẑ' | 'Ẓ' | 'Ẕ' => "Z",
        'ź' | 'ż' | 'ž' | 'ẑ' | 'ẓ' | 'ẕ' => "z",
        'Ḃ' | 'Ḅ' | 'Ḇ' => "B",
        'Ḟ' => "F",
        'Ḿ' | 'Ṁ' | 'Ṃ' => "M",
        'Ṕ' | 'Ṗ' => "P",
        'Ṽ' | 'Ṿ' => "V",
        'Ẋ' | 'Ẍ' => "X",
        'ḃ' | 'ḅ' | 'ḇ' => "b",
        'ḟ' => "f",
        'ḿ' | 'ṁ' | 'ṃ' => "m",
        'ṕ' | 'ṗ' => "p",
        'ṽ' | 'ṿ' => "v",
        'ẋ' | 'ẍ' => "x",
        _ => return None,
    })
}

pub(super) fn words(out: &mut String, text: &str) {
    let start = out.len();
    let mut separated = true;
    if text.is_ascii() {
        for b in text.bytes() {
            if b.is_ascii_alphanumeric() {
                out.push(b.to_ascii_lowercase() as char);
                separated = false;
            } else if !separated {
                out.push(' ');
                separated = true;
            }
        }
    } else {
        for c in text.chars() {
            if c.is_alphanumeric() {
                out.extend(c.to_lowercase());
                separated = false;
            } else if !separated {
                out.push(' ');
                separated = true;
            }
        }
    }
    if out.len() > start && separated {
        out.pop();
    }
}
