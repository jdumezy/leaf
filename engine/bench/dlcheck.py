#!/usr/bin/env python3
"""Compare a version-0 page display list with the glyphs painted by a classic-xref PDF."""
import argparse
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict, deque, namedtuple
from itertools import islice
import json
import math
from pathlib import Path
import re
import struct
import sys
import unicodedata
import zlib

class Reader:
    def __init__(self, path):
        self.path, self.data, self.pos = path, Path(path).read_bytes(), 0

    def take(self, size):
        start = self.pos
        self.pos += size
        if self.pos > len(self.data):
            raise ValueError(f"{self.path}: truncated at byte {start} (need {size} bytes)")
        return self.data[start:self.pos]

    def read(self, fmt):
        return struct.unpack("<" + fmt, self.take(struct.calcsize("<" + fmt)))

    def string(self):
        return self.take(self.read("H")[0]).decode("utf-8")

    def header(self, magic):
        if self.take(4) != magic or self.read("H")[0] != 0:
            raise ValueError(f"{self.path}: expected {magic.decode()} version 0")

    def finish(self):
        if self.pos != len(self.data):
            raise ValueError(f"{self.path}: trailing data at byte {self.pos}")

def read_fonts(path):
    reader = Reader(path)
    reader.header(b"LDF0")
    fonts = {}
    for _ in range(reader.read("H")[0]):
        font, fmt, _, size = reader.read("HBHf")
        reader.string()
        if fmt not in (0, 1, 2) or font in fonts or not math.isfinite(size):
            raise ValueError(f"{path}: invalid or duplicate font {font}")
        fonts[font] = size
        if fmt == 2:
            for _ in range(256):
                reader.string()
    for _ in range(reader.read("H")[0]):
        reader.string()
    reader.finish()
    return fonts

def read_dl(path):
    reader = Reader(path)
    reader.header(b"LDL0")
    flags, _, _, nlines = reader.read("HffI")
    lines = reader.take(nlines * struct.calcsize("<4fQH3I"))
    runs, rules, links, offsets = [], [], [], []
    nops, = reader.read("I")
    for line in struct.iter_unpack("<4fQH3I", lines):
        if line[-2] + line[-1] > nops:
            raise ValueError(f"{path}: LINE references ops outside the op sequence")
    for ordinal in range(nops):
        tag, = reader.read("B")
        if tag == 1:
            font, _, count, offset = reader.read("HIHI")
            runs.append((font, offset, [reader.read("Hff") for _ in range(count)]))
        elif tag == 2:
            x, y, w, h, _ = reader.read("4fI")
            rules.append(rect((x, y, x + w, y + h)))
        elif tag == 3:
            offsets.append(reader.read("IH6f")[0])
        elif tag == 4:
            *box, kind = reader.read("4fB")
            links.append(rect(box))
            if kind == 0:
                reader.read("Hf")
            elif kind in (1, 2):
                offsets.append(reader.read("I")[0])
            else:
                raise ValueError(f"{path}: invalid LINK kind {kind} at op {ordinal}")
        elif tag == 5:
            raise ValueError(f"{path}: warning: stopped at unsupported PDFOPS (op {ordinal})")
        else:
            raise ValueError(f"{path}: unknown tag {tag} at op {ordinal}")
    pool = reader.take(reader.read("I")[0])
    reader.finish()

    def string(offset):
        end = pool.find(b"\0", offset)
        if end < 0:
            raise ValueError(f"{path}: invalid or unterminated string at pool offset {offset}")
        return pool[offset:end].decode("utf-8")

    for offset in offsets:
        string(offset)
    return [(font, string(offset), glyphs) for font, offset, glyphs in runs], rules, links, flags

# PDF names and operator keywords are str, while PDF strings are bytes.
Ref = namedtuple("Ref", "number generation")
Stream = namedtuple("Stream", "attrs data")
SPACE = rb"[\x00\t\n\f\r ]"
GAP = rb"(?:" + SPACE + rb"|%[^\r\n]*)"
SKIP = re.compile(GAP + rb"*")
TOKEN = re.compile(rb"<<|>>|/[^\x00\t\n\f\r ()<>\[\]{}/%]*|[^\x00\t\n\f\r ()<>\[\]{}/%]+|.", re.S)
NUMBER = re.compile(rb"[+-]?(?:\d+(?:\.\d*)?|\.\d+)\Z")
REFERENCE = re.compile(GAP + rb"+(\d+)" + GAP + rb"+R(?=$|" + SPACE + rb"|[<>\[\](){}/%])")
LITERAL = re.compile(rb"\\([0-7]{1,3}|\r\n|.)|[()]|\r\n?", re.S)
INLINE_END = re.compile(SPACE + rb"EI(?=$|" + SPACE + rb"|[<>\[\](){}/%])")
ESCAPES = dict(zip(b"nrtbf", b"\n\r\t\b\f"))

class PDFTokens:
    def __init__(self, data, pos=0, refs=False):
        self.data, self.pos, self.refs = data, pos, refs

    def literal(self):
        depth, parts, start = 1, [], self.pos
        for match in LITERAL.finditer(self.data, start):
            parts.append(self.data[start:match.start()])
            start = match.end()
            token, escaped = match[0], match[1]
            if escaped:
                if escaped[:1] in b"01234567":
                    parts.append(bytes([int(escaped, 8) & 255]))
                elif escaped[:1] not in b"\r\n":
                    parts.append(bytes([ESCAPES.get(escaped[0], escaped[0])]))
            elif token == b"(":
                depth += 1
                parts.append(token)
            elif token == b")":
                depth -= 1
                if depth == 0:
                    self.pos = start
                    return b"".join(parts)
                parts.append(token)
            else:
                parts.append(b"\n")
        raise ValueError("unterminated PDF literal string")

    def token(self):
        match = TOKEN.match(self.data, SKIP.match(self.data, self.pos).end())
        if match is None:
            raise EOFError("unexpected end of PDF tokens")
        self.pos, token = match.end(), match[0]
        if token == b"(":
            return self.literal()
        if token == b"<":
            end = self.data.find(b">", self.pos)
            if end < 0:
                raise ValueError("unterminated PDF hex string")
            digits = re.sub(SPACE, b"", self.data[self.pos:end])
            self.pos = end + 1
            return bytes.fromhex((digits + b"0" * (len(digits) % 2)).decode("ascii"))
        if NUMBER.fullmatch(token):
            return float(token) if b"." in token else int(token)
        if token.startswith(b"/"):
            token = re.sub(rb"#([0-9a-fA-F]{2})", lambda m: bytes([int(m[1], 16)]), token)
        return token.decode("latin-1")

    def value(self, token):
        if token == "[":
            items = []
            while (token := self.token()) != "]":
                items.append(self.value(token))
            return items
        if token == "<<":
            attrs = {}
            while (key := self.token()) != ">>":
                if not isinstance(key, str) or not key.startswith("/"):
                    raise ValueError(f"invalid PDF dictionary key {key!r}")
                attrs[key] = self.value(self.token())
            return attrs
        if self.refs and type(token) is int:
            match = REFERENCE.match(self.data, self.pos)
            if match:
                self.pos = match.end()
                return Ref(token, int(match[1]))
        return {"true": True, "false": False, "null": None}.get(token, token)

    def operands(self):
        args = []
        while SKIP.match(self.data, self.pos).end() < len(self.data):
            token = self.token()
            if token == "BI":
                while self.token() != "ID":
                    pass
                match = INLINE_END.search(self.data, self.pos)
                if match is None:
                    raise ValueError("unterminated PDF inline image")
                self.pos = match.end()
            elif isinstance(token, str) and token not in ("[", "<<") and not token.startswith("/"):
                yield token, args
                args = []
            else:
                args.append(self.value(token))

class PDF:
    def __init__(self, path):
        self.data, self.offsets, self.objects = Path(path).read_bytes(), {}, {}
        match = re.search(rb"startxref\s+(\d+)\s+%%EOF\s*$", self.data)
        if not match:
            raise ValueError("PDF has no final startxref")
        offset, seen, trailer = int(match[1]), set(), {}
        while offset is not None:
            if offset in seen or offset >= len(self.data):
                raise ValueError(f"invalid or repeated PDF xref offset {offset}")
            seen.add(offset)
            tokens = PDFTokens(self.data, offset, refs=True)
            if tokens.token() != "xref":
                raise ValueError(f"expected a classic xref table at {offset} (xref streams unsupported)")
            while (first := tokens.token()) != "trailer":
                for number in range(first, first + tokens.token()):
                    pos, gen, flag = (tokens.token() for _ in range(3))
                    self.offsets.setdefault(number, (gen, pos) if flag == "n" else None)
            section = tokens.value(tokens.token())
            if "/XRefStm" in section:
                raise ValueError("hybrid xref streams and object streams are unsupported")
            for key, value in section.items():
                trailer.setdefault(key, value)
            offset = section.get("/Prev")
        if "/Encrypt" in trailer:
            raise ValueError("encrypted PDFs are unsupported")
        self.root = self.get(trailer["/Root"])

    def get(self, value):
        if not isinstance(value, Ref):
            return value
        if value not in self.objects:
            entry = self.offsets.get(value.number)
            if entry is None or entry[0] != value.generation:
                raise ValueError(f"no PDF xref entry for {value.number} {value.generation} R")
            tokens = PDFTokens(self.data, entry[1], refs=True)
            header = tuple(tokens.token() for _ in range(3))
            if header != (*value, "obj"):
                raise ValueError(f"incorrect PDF object header at byte {entry[1]}")
            obj = tokens.value(tokens.token())
            if isinstance(obj, dict) and obj.get("/Type") in ("/ObjStm", "/XRef"):
                raise ValueError(f"unsupported PDF stream type {obj['/Type']}")
            end = tokens.token()
            if end == "stream" and isinstance(obj, dict):
                newline = re.compile(rb"[ \t]*(?:\r\n|\n|\r)").match(self.data, tokens.pos)
                length = self.get(obj["/Length"])
                if newline is None or type(length) is not int or length < 0:
                    raise ValueError("invalid PDF stream header or length")
                start = newline.end()
                tokens.pos = start + length
                if tokens.pos > len(self.data) or tokens.token() != "endstream":
                    raise ValueError("PDF stream length does not reach endstream")
                obj, end = Stream(obj, self.data[start:start + length]), tokens.token()
            if end != "endobj":
                raise ValueError(f"missing endobj for PDF object {value.number}")
            self.objects[value] = obj
        return self.objects[value]

    def decode(self, stream):
        data = stream.data
        filters = self.get(stream.attrs.get("/Filter", []))
        params = self.get(stream.attrs.get("/DecodeParms"))
        for name in filters if isinstance(filters, list) else [filters]:
            if self.get(name) not in ("/FlateDecode", "/Fl"):
                raise ValueError(f"unsupported PDF stream filter {name}")
            data = zlib.decompress(data)
        for param in params if isinstance(params, list) else [params]:
            if (self.get(param) or {}).get("/Predictor", 1) != 1:
                raise ValueError("unsupported PDF stream predictor")
        return data

    def pages(self, node=None, resources=None):
        node = self.get(self.root["/Pages"] if node is None else node)
        resources = self.get(node.get("/Resources", resources))
        if node["/Type"] == "/Page":
            yield node, resources or {}
        else:
            for child in self.get(node["/Kids"]):
                yield from self.pages(child, resources)

def cmap(data):
    mapping = {}
    for op, args in PDFTokens(data).operands():
        if op == "endbfchar":
            for src, dst in zip(args[::2], args[1::2]):
                mapping[int.from_bytes(src, "big")] = dst.decode("utf-16-be")
        elif op == "endbfrange":
            for start, stop, dst in zip(args[::3], args[1::3], args[2::3]):
                first, last = int.from_bytes(start, "big"), int.from_bytes(stop, "big")
                if isinstance(dst, bytes):
                    base, size = int.from_bytes(dst, "big"), len(dst)
                    dst = ((base + i).to_bytes(size, "big") for i in range(last - first + 1))
                for code, text in zip(range(first, last + 1), dst):
                    mapping[code] = text.decode("utf-16-be")
    return mapping

# Simple TeX fonts often omit ToUnicode. Recover common names from their encodings.
GLYPH_NAMES = dict(zip(
    ("space exclam quotedbl numbersign dollar percent ampersand quotesingle parenleft "
     "parenright asterisk plus comma hyphen period slash colon semicolon less equal "
     "greater question at bracketleft backslash bracketright asciicircum underscore "
     "grave braceleft bar braceright asciitilde zero one two three four five six seven eight nine "
     "quoteleft quoteright quotedblleft quotedblright endash emdash ellipsis bullet "
     "fi fl ff ffi ffl minus multiply divide dotlessi dotlessj germandbls AE ae OE oe "
     "oslash Oslash sterling copyright registered section paragraph fraction "
     "periodcentered asteriskmath lessequal greaterequal approxequal arrowright arrowboth "
     "arrowdblright element floorleft floorright ceilingleft ceilingright prime negationslash "
     "parenleftbig parenrightbig summationtext summationdisplay lscript check").split(),
    " !\"#$%&'()*+,-./:;<=>?@[\\]^_\x60{|}~0123456789"
    "‘’“”–—…•ﬁﬂﬀﬃﬄ−×÷ıȷßÆæŒœøØ£©®§¶⁄·∗≤≥≈→↔⇒∈⌊⌋⌈⌉′̸()∑∑ℓ✓",
))
ACCENTS = dict(zip(
    "acute grave circumflex tilde dieresis macron breve dotaccent ring hungarumlaut caron cedilla ogonek".split(),
    "\u0301\u0300\u0302\u0303\u0308\u0304\u0306\u0307\u030a\u030b\u030c\u0327\u0328",
))

def glyph_unicode(name):
    name = name.split(".", 1)[0]
    if len(name) == 1:
        return name
    if name in GLYPH_NAMES:
        return GLYPH_NAMES[name]
    if re.fullmatch(r"uni(?:[0-9A-Fa-f]{4})+", name):
        return bytes.fromhex(name[3:]).decode("utf-16-be")
    if re.fullmatch(r"u[0-9A-Fa-f]{4,6}", name):
        return chr(int(name[1:], 16))
    if "_" in name:
        return "".join(map(glyph_unicode, name.split("_")))
    if name[1:] in ACCENTS and name[0].isascii() and name[0].isalpha():
        return unicodedata.normalize("NFC", name[0] + ACCENTS[name[1:]])
    case = "CAPITAL" if name[:1].isupper() else "SMALL"
    letter = "LAMDA" if name.lower() == "lambda" else name.upper()
    try:
        return unicodedata.lookup(f"GREEK {case} LETTER {letter}")
    except KeyError:
        return "\ufffd"

def simple_encoding(pdf, font, descriptor):
    encoding = pdf.get(font.get("/Encoding"))
    attrs = encoding if isinstance(encoding, dict) else {}
    base = pdf.get(attrs.get("/BaseEncoding", encoding))
    if base in ("/WinAnsiEncoding", "/MacRomanEncoding"):
        codec = "cp1252" if base == "/WinAnsiEncoding" else "mac_roman"
        mapping = {i: bytes([i]).decode(codec, errors="replace") for i in range(32, 256)}
    else:
        mapping = {i: chr(i) for i in range(32, 127)}
        if base is None or isinstance(base, dict):
            program = pdf.get(descriptor.get("/FontFile"))
            if program:
                clear = pdf.decode(program).split(b"eexec", 1)[0]
                for code, name in re.findall(rb"\bdup\s+(\d+)\s+/([^\s]+)\s+put\b", clear):
                    mapping[int(code)] = glyph_unicode(name.decode("ascii"))
    for item in pdf.get(attrs.get("/Differences", [])):
        if isinstance(item, int):
            code = item
        else:
            mapping[code] = glyph_unicode(item[1:])
            code += 1
    return mapping

Font = namedtuple("Font", "base step widths default unicode")
Glyph = namedtuple("Glyph", "resource base code size x y unicode")

def pdf_font(pdf, font):
    unicode_stream = pdf.get(font.get("/ToUnicode"))
    mapping = cmap(pdf.decode(unicode_stream)) if unicode_stream else {}
    widths = {}
    if font.get("/Subtype") == "/Type0":
        if pdf.get(font.get("/Encoding")) != "/Identity-H":
            raise ValueError(f"unsupported Type0 encoding {font.get('/Encoding')}")
        descendant = pdf.get(pdf.get(font["/DescendantFonts"])[0])
        entries = iter(pdf.get(descendant.get("/W", [])))
        for first in entries:
            end = pdf.get(next(entries))
            if isinstance(end, list):
                widths.update(enumerate(end, first))
            else:
                widths.update(dict.fromkeys(range(first, end + 1), next(entries)))
        return Font(font["/BaseFont"], 2, widths, pdf.get(descendant.get("/DW", 1000)), mapping)
    descriptor = pdf.get(font.get("/FontDescriptor")) or {}
    if not unicode_stream:
        mapping = simple_encoding(pdf, font, descriptor)
    widths = dict(enumerate(pdf.get(font.get("/Widths", [])), font.get("/FirstChar", 0)))
    return Font(font.get("/BaseFont", "?"), 1, widths, pdf.get(descriptor.get("/MissingWidth", 0)), mapping)

IDENTITY = (1, 0, 0, 1, 0, 0)

def compose(outer, inner):
    """Apply inner, then outer, to points in PDF matrix notation."""
    a, b, c, d, e, f = outer
    g, h, i, j, k, l = inner
    return (a*g + c*h, b*g + d*h, a*i + c*j, b*i + d*j, a*k + c*l + e, b*k + d*l + f)

def translate(matrix, x, y):
    return compose(matrix, (1, 0, 0, 1, x, y))

def rect(box):
    x, y, u, v = box
    return min(x, u), min(y, v), max(x, u), max(y, v)

def interpret(pdf, data, resources, glyphs, rules, fonts, state=None, active=()):
    # Text state is saved by q/Q. The text matrices and current path are separate.
    state = state.copy() if state else dict(ctm=IDENTITY, Tz=100, Tc=0, Tw=0, Ts=0, TL=0)
    stack, path, line = [], [], []
    tm = lm = IDENTITY
    for op, args in PDFTokens(data).operands():
        if op == "q":
            stack.append(state.copy())
        elif op == "Q":
            state = stack.pop()
        elif op == "cm":
            state["ctm"] = compose(state["ctm"], args)
        elif op == "BT":
            tm = lm = IDENTITY
        elif op == "Tf":
            name, size = args
            ref = pdf.get(resources["/Font"])[name]
            key = ref if isinstance(ref, Ref) else id(ref)
            if key not in fonts:
                fonts[key] = pdf_font(pdf, pdf.get(ref))
            state.update(font=fonts[key], name=name, size=size)
        elif op in ("Tc", "Tw", "Ts", "TL", "Tz"):
            state[op] = args[0]
        elif op == "Tm":
            tm = lm = tuple(args)
        elif op in ("Td", "TD"):
            tm = lm = translate(lm, *args)
            if op == "TD":
                state["TL"] = -args[1]
        elif op in ("T*", "Tj", "TJ", "'", '"'):
            if op in ("T*", "'", '"'):
                tm = lm = translate(lm, 0, -state["TL"])
            if op == "T*":
                continue
            if op == '"':
                state["Tw"], state["Tc"] = args[:2]
            font, size, hscale = state["font"], state["size"], state["Tz"] / 100
            for item in args[0] if op == "TJ" else args[-1:]:
                if isinstance(item, (int, float)):
                    tm = translate(tm, -item / 1000 * size * hscale, 0)
                    continue
                if len(item) % font.step:
                    raise ValueError("incomplete PDF text character code")
                for i in range(0, len(item), font.step):
                    code = int.from_bytes(item[i:i + font.step], "big")
                    m = compose(state["ctm"], tm)
                    *_, x, y = translate(m, 0, state["Ts"])
                    effective_size = abs(size) * math.hypot(m[2], m[3])
                    glyphs.append(Glyph(state["name"], font.base, code, effective_size,
                                        x, y, font.unicode.get(code, "\ufffd")))
                    width = pdf.get(font.widths.get(code, font.default))
                    word = state["Tw"] if font.step == 1 and code == 32 else 0
                    tm = translate(tm, (width / 1000 * size + state["Tc"] + word) * hscale, 0)
        elif op == "Do":
            ref = pdf.get(resources["/XObject"])[args[0]]
            form = pdf.get(ref)
            if form.attrs.get("/Subtype") == "/Form":
                if ref in active:
                    raise ValueError("recursive PDF Form XObject")
                form_state = dict(state, ctm=compose(state["ctm"], pdf.get(form.attrs.get("/Matrix", IDENTITY))))
                form_resources = pdf.get(form.attrs.get("/Resources", resources))
                interpret(pdf, pdf.decode(form), form_resources, glyphs, rules, fonts, form_state, (*active, ref))
        elif op == "w":
            state["lw"] = args[0]
        elif op in ("m", "l"):
            # LuaTeX strokes thin rules as one line ("0 0 m w 0 l S"): keep the end points.
            if op == "m":
                line.clear()
            line.append(translate(state["ctm"], *args)[4:])
        elif op == "re":
            x, y, w, h = args
            a, b, c, d, *_ = state["ctm"]
            if (abs(b) < 1e-9 and abs(c) < 1e-9) or (abs(a) < 1e-9 and abs(d) < 1e-9):
                point = translate(state["ctm"], x, y)[4:]
                path.append(rect((*point, point[0] + a*w + c*h, point[1] + b*w + d*h)))
        elif op in ("S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "n"):
            if op not in ("S", "s", "n"):
                rules.extend(path)
            elif op == "S" and len(line) == 2:
                (x0, y0), (x1, y1) = line
                a, b, c, d, *_ = state["ctm"]
                half = state.get("lw", 1) * math.hypot(a, b) / 2
                if abs(y0 - y1) < 1e-6:
                    rules.append(rect((min(x0, x1), y0 - half, max(x0, x1), y0 + half)))
                elif abs(x0 - x1) < 1e-6:
                    rules.append(rect((x0 - half, min(y0, y1), x0 + half, max(y0, y1))))
            path.clear()
            line.clear()

def read_pdf(path, page_number=1):
    pdf = PDF(path)
    if type(page_number) is not int or page_number < 1:
        raise ValueError("PDF page number must be a positive integer")
    selected = next(islice(pdf.pages(), page_number - 1, None), None)
    if selected is None:
        raise ValueError(f"PDF has no page {page_number}")
    page, resources = selected
    contents = pdf.get(page.get("/Contents", []))
    if isinstance(contents, Stream):
        contents = [contents]
    glyphs, rules = [], []
    interpret(pdf, b"\n".join(pdf.decode(pdf.get(stream)) for stream in contents),
              resources, glyphs, rules, {})
    annots = (pdf.get(ref) for ref in pdf.get(page.get("/Annots", [])))
    links = [rect(pdf.get(a["/Rect"])) for a in annots if a.get("/Subtype") == "/Link"]
    return glyphs, rules, links

def match_glyphs(display, glyphs, tol):
    # Search by code and x-coordinate. An augmenting path can reassign an
    # earlier match when several tolerance boxes overlap.
    by_code = defaultdict(list)
    for i, g in enumerate(glyphs):
        by_code[g.code].append((g.x, i))
    for group in by_code.values():
        group.sort()
    candidates = []
    for _, code, x, y in display:
        group = by_code[code]
        lo = bisect_left(group, (x - tol, -1))
        hi = bisect_right(group, (x + tol, len(glyphs)))
        candidates.append(sorted(
            (i for _, i in group[lo:hi] if abs(glyphs[i].x - x) <= tol and abs(glyphs[i].y - y) <= tol),
            key=lambda i: math.hypot(glyphs[i].x - x, glyphs[i].y - y),
        ))
    matched, owners = {}, {}
    for start in range(len(display)):
        queue, previous, visited = deque([start]), {}, {start}
        while queue:
            source = queue.popleft()
            for target in candidates[source]:
                if target not in previous:
                    previous[target] = source
                    owner = owners.get(target)
                    if owner is None:
                        while target is not None:
                            source = previous[target]
                            owners[target] = source
                            target, matched[source] = matched.get(source), target
                        queue.clear()
                        break
                    if owner not in visited:
                        visited.add(owner)
                        queue.append(owner)
    return matched, owners

def normalize(text):
    return "".join(unicodedata.normalize("NFKC", text).split())

def describe(g):
    return f"{g.resource} {g.base} code {g.code} at ({g.x:.4f}, {g.y:.4f}) {g.unicode!r}"

def compare(label, dl, ldf, pdf, pdf_page, tol):
    fonts = read_fonts(ldf)
    runs, rules, links, flags = read_dl(dl)
    glyphs, pdf_rules, pdf_links = read_pdf(pdf, pdf_page)
    display = [(font, *glyph) for font, _, run in runs for glyph in run]
    for font, _, _ in runs:
        if font not in fonts:
            raise ValueError(f"{dl}: unknown DL font id {font}")
    matches, owners = match_glyphs(display, glyphs, tol)
    votes, details, counts = defaultdict(Counter), defaultdict(list), Counter()

    def issue(category, message):
        counts[category] += 1
        if len(details[category]) < 10:
            details[category].append(message)

    for i, j in matches.items():
        votes[display[i][0]][glyphs[j].base] += 1
    mapping = {font: vote.most_common(1)[0][0] for font, vote in votes.items()}
    for i, (font, code, x, y) in enumerate(display):
        where = f"font {font} glyph {code} at ({x:.4f}, {y:.4f})"
        if i not in matches:
            nearest = "no PDF glyphs"
            if glyphs and counts["DL unmatched"] < 10:
                g = min(glyphs, key=lambda g: math.hypot(g.x - x, g.y - y))
                nearest = f"nearest PDF {describe(g)}, {math.hypot(g.x - x, g.y - y):.4f} bp away"
            issue("DL unmatched", f"{where}, {nearest}")
            continue
        g = glyphs[matches[i]]
        if g.base != mapping[font]:
            issue("font mismatch", f"{where}, PDF {g.base}, majority {mapping[font]}")
        if abs(fonts[font] - g.size) > 0.01:
            issue("size mismatch", f"{where}, DL {fonts[font]:.4f} bp, PDF {g.size:.4f} bp")
    for j, g in enumerate(glyphs):
        if j not in owners:
            issue("PDF unmatched", describe(g))
    offset = 0
    for run_number, (font, expected, run) in enumerate(runs, 1):
        actual = "".join(glyphs[matches[i]].unicode for i in range(offset, offset + len(run)) if i in matches)
        offset += len(run)
        if normalize(expected) != normalize(actual):
            issue("text mismatch", f"run {run_number} font {font}: DL {expected!r}, PDF {actual!r}")
    for kind, boxes, pdf_boxes in (("RULE", rules, pdf_rules), ("LINK", links, pdf_links)):
        for box in boxes:
            for i, candidate in enumerate(pdf_boxes):
                if all(abs(a - b) <= 0.5 for a, b in zip(box, candidate)):
                    pdf_boxes.pop(i)
                    break
            else:
                issue(f"{kind} unmatched", " ".join(f"{p:.4f}" for p in box))

    font_list = ", ".join(f"{font}->{mapping.get(font, '?')}" for font in sorted({run[0] for run in runs}))
    print(f"page {label}: {len(matches)}/{len(display)} DL glyphs matched (position+code), "
          f"{counts['PDF unmatched']} PDF glyphs unmatched, {counts['text mismatch']} text mismatches "
          f"in {len(runs)} runs, fonts: {font_list or 'none'}")
    print(f"  RULE {len(rules) - counts['RULE unmatched']}/{len(rules)} matched, "
          f"LINK {len(links) - counts['LINK unmatched']}/{len(links)} matched, "
          f"{counts['font mismatch']} font mismatches, {counts['size mismatch']} size mismatches"
          + (", DL fallback flag set" if flags & 1 else ""))
    for category, messages in details.items():
        for message in messages:
            print(f"  {category}: {message}")
    return Counter(matched=len(matches), dl=len(display), pdf_unmatched=counts["PDF unmatched"],
                   text=counts["text mismatch"], runs=len(runs), issues=sum(counts.values()))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="*", metavar="FILE", help="PAGE.ldl FONTS.ldf PAGE.pdf")
    parser.add_argument("--pdf-page", type=int, default=1, help="1-based PDF page index (default 1)")
    parser.add_argument("--tol", type=float, default=0.02, help="position tolerance in bp (default 0.02)")
    parser.add_argument("--manifest", type=Path, help="manifest with paths relative to its directory")
    args = parser.parse_args()
    if not math.isfinite(args.tol) or args.tol < 0:
        parser.error("--tol must be finite and nonnegative")
    if (args.manifest and args.paths) or (not args.manifest and len(args.paths) != 3):
        parser.error("supply either PAGE.ldl FONTS.ldf PAGE.pdf or --manifest")
    errors = (OSError, EOFError, ValueError, KeyError, TypeError, IndexError, AttributeError,
              RecursionError, OverflowError, StopIteration, zlib.error)
    try:
        if args.manifest:
            manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
            print(f"manifest {manifest['label']}")
            pages, root = manifest["pages"], args.manifest.parent
            if not isinstance(pages, list):
                raise ValueError("manifest pages must be an array")
        else:
            pages = [dict(zip(("dl", "fonts", "pdf"), args.paths), page=args.pdf_page, pdf_page=args.pdf_page)]
            root = Path()
    except errors as error:
        print(f"manifest error: {error}", file=sys.stderr)
        return 1
    total = Counter()
    for entry in pages:
        label = "?"
        try:
            label = entry["page"]
            if entry["dl"] is None or entry["pdf"] is None:
                print(f"page {label}: skipped (DL or PDF path is null)")
                total["skipped"] += 1
                continue
            paths = [root / entry[key] for key in ("dl", "fonts", "pdf")]
            total.update(compare(label, *paths, entry.get("pdf_page", 1), args.tol))
        except errors as error:
            print(f"page {label}: {str(error) or type(error).__name__}", file=sys.stderr)
            total["failed"] += 1
    if args.manifest:
        print(f"total: {total['matched']}/{total['dl']} DL glyphs matched (position+code), "
              f"{total['pdf_unmatched']} PDF glyphs unmatched, {total['text']} text mismatches "
              f"in {total['runs']} runs, {total['skipped']} pages skipped, {total['failed']} pages failed")
    return int(bool(total["failed"] or total["issues"]))

if __name__ == "__main__":
    sys.exit(main())
