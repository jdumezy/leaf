# Compares the one-page PDFs the engine sends with the page they were cut from (the finisher's
# PDF of pages 1..n), using Poppler: raster at 96 dpi (every pixel), `pdftotext -layout` text,
# and the page's URI links. Internal links are checked by pagecheck.swift (PDFKit).
#   sprig pagecheck --out DIR --main FILE --pages N [--aux DIR] [--engine pdflatex]
#   python3 -I pagecheck.py DIR
import json, os, shutil, subprocess, sys, tempfile

POPPLER = os.path.dirname(shutil.which("pdftoppm", path=os.environ.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin")
                          or "/opt/homebrew/bin/pdftoppm")
d = sys.argv[1]
m = json.load(open(os.path.join(d, "manifest.json")))


def raster(pdf, page, tmp, name):
    prefix = os.path.join(tmp, name)
    subprocess.run([f"{POPPLER}/pdftoppm", "-r", "96", "-f", str(page), "-l", str(page), "-singlefile", pdf, prefix],
                   check=True, capture_output=True)
    return open(prefix + ".ppm", "rb").read()


def ppm_pixels(data):
    # P6\n<w> <h>\n<max>\n<bytes>
    parts = data.split(b"\n", 3)
    w, h = map(int, parts[1].split())
    return w, h, parts[3]


def text(pdf, page):
    return subprocess.run([f"{POPPLER}/pdftotext", "-layout", "-f", str(page), "-l", str(page), pdf, "-"],
                          capture_output=True).stdout


def uris(pdf, page):
    out = subprocess.run([f"{POPPLER}/pdfinfo", "-url", pdf], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines()[1:]:
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0] == str(page):
            found.append(parts[2])
    return sorted(found)


rows = []
with tempfile.TemporaryDirectory() as tmp:
    for e in sorted(m["pages"], key=lambda e: e["page"]):
        n, single, full = e["page"], e["pdf"], e["full"]
        if not full:
            rows.append((n, "no full PDF kept", e))
            continue
        a, b = raster(full, n, tmp, "a"), raster(single, e["pdf_page"], tmp, "b")
        wa, ha, pa = ppm_pixels(a)
        wb, hb, pb = ppm_pixels(b)
        if (wa, ha) != (wb, hb):
            pix = f"size {wa}x{ha} vs {wb}x{hb}"
        else:
            diff = sum(1 for i in range(0, len(pa), 3) if pa[i:i + 3] != pb[i:i + 3]) if pa != pb else 0
            pix = "identical" if diff == 0 else f"{diff} of {wa * ha} pixels differ"
        t = "identical" if text(full, n) == text(single, e["pdf_page"]) else "differs"
        u = "identical" if uris(full, n) == uris(single, e["pdf_page"]) else f"differs {uris(full, n)} vs {uris(single, e['pdf_page'])}"
        rows.append((n, f"raster {pix}; text {t}; URIs {u} ({len(uris(full, n))}); "
                        f"internal links {len(e['links'] or [])}; {e['bytes']} vs {e['full_bytes']} bytes", e))

ok = sum(1 for r in rows if "raster identical; text identical; URIs identical" in r[1])
for n, s, _ in rows:
    print(f"page {n}: {s}")
singles = sorted(e["bytes"] for e in m["pages"])
fulls = sorted(e["full_bytes"] for e in m["pages"])
med = lambda v: v[len(v) // 2] if v else 0
print(f"{m['label']}: {ok}/{len(rows)} pages identical (raster 96 dpi, text, URIs); "
      f"median one-page PDF {med(singles)} bytes vs {med(fulls)} bytes for pages 1..n")
