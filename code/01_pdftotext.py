"""
pdftotext.py
---------------
converts all PDFs in plan_pdfs/ to:
  1. tab-separated text files in plan_txts_raw/, one row per page
     (page\ttext) — primary input for cleaningtxt.py. Text is in READING
     ORDER (pdftotext without -layout), so two-column pages come out one
     column after the other instead of interleaved line by line.
  2. per-page parquet files in plan_txts_raw_pages/ (page, raw_text, source)
     with newlines and multi-space column gaps PRESERVED (pdftotext -layout).
     This mirrors kings step1's raw-pages artifact and is consumed by the
     disambiguation step's extract_front_matter_acronyms() path, which needs
     the original "ACR    Long Form" front-matter table layout.

Output format (TSV, matches pdftotext.R):
    page\ttext

Extraction engine:
    Uses the system `pdftotext` CLI (poppler), the same underlying library
    as pdftools::pdf_text() in R.

Per-page OCR:
    A page is OCR'd (pdftoppm at OCR_DPI + tesseract CLI) when either
      * its text layer is empty (< EMPTY_PAGE_CHARS characters), and a cheap
        low-resolution render says it looks like scanned text: not blank,
        nearly colourless, mostly white, and with the alternating inked/blank
        rows that lines of text make. Maps, photos, covers and colour charts
        fail this check and are never OCR'd; or
      * its text layer is garbled (fewer than GARBLED_RATIO of its words are
        dictionary words — usually a font with no Unicode map).
    OCR output with fewer than MIN_WORD_RATIO dictionary words is discarded:
    on a sample these were lab reports, data tables and line charts that got
    past the image check, while scanned prose scored well above it. Gate thresholds were tuned on
    a hand-labelled sample of 80 empty pages: all 31 scanned-text pages
    passed, 18 of 20 figures/maps were skipped.

    The `source` column of the raw-pages parquet records what happened:
      text          text layer used as-is
      text_garbled  text layer looked garbled, OCR was no better; kept as-is
      ocr           empty text layer, page OCR'd
      ocr_garbled   garbled text layer replaced by OCR
      ocr_rejected  OCR output was junk; page left empty
      ocr_failed    rendering or tesseract failed; page left empty
      blank         empty text layer, blank page
      figure        empty text layer, image check says figure/map/photo
      no_ocr        empty text layer, scanned-looking, OCR off (OCR=0 or no tesseract)

Requirements:
    poppler (provides pdftotext and pdftoppm CLIs):
        macOS:   brew install poppler
        Ubuntu:  apt install poppler-utils
    tesseract (optional, for OCR):
        macOS:   brew install tesseract
        Ubuntu:  apt install tesseract-ocr
    A word list at WORDS_PATH (optional; without it garbled-text detection
    and OCR quality checks are off). Ships with macOS; on Ubuntu install
    the `wamerican` package.
    pip install numpy pillow pyarrow

Usage:
    python3 code/01_pdftotext.py
    (run from the project root, i.e. the folder containing tijuanabox/)
    OCR=0 python3 code/01_pdftotext.py     # text layer only, no OCR
"""

import os
import re
import io
import csv
import time
import shutil
import subprocess
import tempfile
import traceback
from concurrent.futures import ProcessPoolExecutor, wait, FIRST_COMPLETED

import numpy as np
import pyarrow as pa
import pyarrow.parquet as pq
from PIL import Image

# Env-overridable; shares CLOBBER/TESTING/TESTING_N with the R steps' _config.R.
def _env_bool(name, default=False):
    v = os.environ.get(name)
    return default if not v else v.lower() in ("1", "true", "t", "yes", "y")

def _env_int(name, default):
    v = os.environ.get(name)
    try:
        return int(v) if v else default
    except ValueError:
        return default

CLOBBER     = _env_bool("CLOBBER")      # CLOBBER=1 to overwrite existing outputs
TESTING     = _env_bool("TESTING")      # TESTING=1 restricts to first TESTING_N Region_Years
TESTING_N   = _env_int("TESTING_N", 5)
OCR         = _env_bool("OCR", True)    # OCR=0 to skip OCR entirely
OCR_WORKERS = _env_int("OCR_WORKERS", max(1, (os.cpu_count() or 2) - 2))

def _region_year(name):
    """Region_Year key from a filename (normalizes legacy Region_X__YYYY)."""
    m = re.search(r'Region_[^_]+_[0-9]{4}',
                  re.sub(r'(Region_[^_]+)__([0-9]{4})', r'\1_\2', name))
    return m.group(0) if m else None

# Paths — adjust if running from a different working directory
PDF_DIR       = "tijuanabox/core_data/plan_pdfs"
TXT_DIR       = "tijuanabox/core_data/plan_txts_raw"
RAW_PAGES_DIR = "tijuanabox/core_data/plan_txts_raw_pages"
WORDS_PATH    = "/usr/share/dict/words"

# Bump when the outputs' content changes, so a normal (non-CLOBBER) rerun
# rebuilds outputs written by an older version of this script.
OUTPUT_VERSION = "2"

# === OCR THRESHOLDS ===
EMPTY_PAGE_CHARS = 50     # text layer shorter than this counts as empty
GATE_SCALE       = 500    # px, longest side of the low-res render for the image check
GATE_INK         = 0.003  # min share of dark pixels; below this the page is blank
GATE_COLORED     = 0.01   # max share of saturated pixels (maps, photos, colour charts)
GATE_NONWHITE    = 0.25   # max share of non-white pixels (dark covers, photos)
GATE_ROW_TRANS   = 30     # min inked/blank row alternations (lines of text)
OCR_DPI          = 300
GARBLED_RATIO    = 0.5    # text layer with a smaller share of dictionary words is garbled
MIN_WORD_RATIO   = 0.6    # OCR output with a smaller share is junk (chart labels, tables)
MIN_WORDS        = 20     # fewer words than this is too little to judge
OCR_MARGIN       = 0.2    # OCR must beat a garbled text layer's ratio by this much
TIMEOUT          = 300    # seconds per pdftoppm / tesseract call


# ── Word scoring ─────────────────────────────────────────────────────────────

def _load_words(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return {w.strip().lower() for w in f if w.strip()}
    except OSError:
        return None

WORDS = _load_words(WORDS_PATH)
_WORD_RE  = re.compile(r"[A-Za-z]{2,}")
_SUFFIXES = ("s", "es", "ies", "d", "ed", "ing", "ly")   # word list lacks inflections

def _known(w):
    w = w.lower()
    return w in WORDS or any(w.endswith(s) and w[:-len(s)] in WORDS for s in _SUFFIXES)

def word_score(text):
    """(number of words, share that are dictionary words). Words are runs of
    2+ letters, so letter-spaced text ("f o r t h e") scores as few words."""
    toks = _WORD_RE.findall(text)
    if not toks:
        return 0, 0.0
    return len(toks), sum(map(_known, toks)) / len(toks)


# ── Extraction ───────────────────────────────────────────────────────────────

def pdftotext_pages(pdf_path, layout):
    """
    Extract text page-by-page using pdftotext (poppler CLI).
    Pages are separated by form-feed characters (\\f) in the output.
    Returns a list of strings, one per page.
    """
    cmd = ["pdftotext"] + (["-layout"] if layout else []) + [pdf_path, "-"]
    result = subprocess.run(cmd, capture_output=True, text=True,
                            encoding="utf-8", errors="replace")
    if result.returncode != 0:
        raise RuntimeError(f"pdftotext error: {result.stderr.strip()}")
    # pdftotext ends every page with a form-feed, so the last split is empty
    pages = result.stdout.split("\f")
    if pages and pages[-1].strip() == "":
        pages = pages[:-1]
    return pages


def extract_pdf(pdf_path):
    """Text-layer extraction for one PDF, plus the list of pages to send to
    the image check / OCR. Runs in a worker process."""
    layout  = pdftotext_pages(pdf_path, layout=True)
    reading = pdftotext_pages(pdf_path, layout=False)
    if len(layout) != len(reading):
        raise RuntimeError(f"page count differs between layout ({len(layout)}) "
                           f"and reading-order ({len(reading)}) extraction")
    jobs = []      # (page, kind, text-layer word ratio)
    for i, text in enumerate(reading, 1):
        if len(text.strip()) < EMPTY_PAGE_CHARS:
            jobs.append((i, "empty", 0.0))
        elif WORDS is not None:
            n, ratio = word_score(text)
            if n >= MIN_WORDS and ratio < GARBLED_RATIO:
                jobs.append((i, "garbled", ratio))
    return layout, reading, jobs


def render(pdf_path, page, args):
    """Render one page to an RGB PIL image via pdftoppm."""
    png = subprocess.run(
        ["pdftoppm", *args, "-f", str(page), "-l", str(page), "-png", pdf_path],
        capture_output=True, timeout=TIMEOUT, check=True).stdout
    return Image.open(io.BytesIO(png)).convert("RGB")


def looks_like_text(img):
    """Image check for an empty page. Returns 'blank', 'figure' or 'text'."""
    rgb = np.asarray(img, dtype=np.float32) / 255
    lum = rgb.mean(axis=2)
    mx, mn = rgb.max(axis=2), rgb.min(axis=2)
    sat = np.where(mx > 0, (mx - mn) / np.maximum(mx, 1e-6), 0)
    ink = lum < 0.55
    if ink.mean() <= GATE_INK:
        return "blank"
    colored  = ((sat > 0.25) & (lum < 0.92)).mean()
    nonwhite = (lum < 0.85).mean()
    inked_rows = ink.mean(axis=1) > 0.01
    row_trans  = int(np.sum(inked_rows[1:] != inked_rows[:-1]))
    if colored < GATE_COLORED and nonwhite < GATE_NONWHITE and row_trans >= GATE_ROW_TRANS:
        return "text"
    return "figure"


def ocr_page(pdf_path, page):
    """OCR one page at OCR_DPI with the tesseract CLI; returns its text."""
    with tempfile.TemporaryDirectory() as d:
        png = os.path.join(d, "p.png")
        subprocess.run(["pdftoppm", "-r", str(OCR_DPI), "-gray", "-png", "-singlefile",
                        "-f", str(page), "-l", str(page), pdf_path, png[:-4]],
                       capture_output=True, timeout=TIMEOUT, check=True)
        res = subprocess.run(["tesseract", png, "-"], capture_output=True, text=True,
                             encoding="utf-8", errors="replace", timeout=TIMEOUT)
        if res.returncode != 0:
            raise RuntimeError(f"tesseract error: {res.stderr.strip()[-200:]}")
        return res.stdout


def ocr_job(pdf_path, page, kind, text_ratio, have_tesseract):
    """Image check + OCR for one page. Runs in a worker process.
    Returns (page, source, text); text is None to keep the text layer."""
    try:
        if kind == "empty":
            verdict = looks_like_text(render(pdf_path, page, ["-scale-to", str(GATE_SCALE)]))
            if verdict != "text":
                return page, verdict, None
            if not have_tesseract:
                return page, "no_ocr", None
        text = ocr_page(pdf_path, page)
    except Exception:
        return page, "ocr_failed", None
    if WORDS is None:                          # no word list: accept OCR as-is
        return page, ("ocr" if kind == "empty" else "text_garbled"), \
               (text if kind == "empty" else None)
    n, ratio = word_score(text)
    good = n >= MIN_WORDS and ratio >= MIN_WORD_RATIO
    if kind == "empty":
        return (page, "ocr", text) if good else (page, "ocr_rejected", "")
    if good and ratio >= text_ratio + OCR_MARGIN:
        return page, "ocr_garbled", text
    return page, "text_garbled", None


# ── Writing ──────────────────────────────────────────────────────────────────

def is_pdf(path):
    """Check magic bytes — reliable regardless of file extension."""
    try:
        with open(path, "rb") as f:
            return f.read(4) == b"%PDF"
    except OSError:
        return False


def write_with_retry(write_fn, path, tries=6, base_delay=3.0):
    """Run write_fn(path), retrying on cloud-filesystem I/O timeouts (Box File
    Provider can return ETIMEDOUT / Errno 60 under write load) with exponential
    backoff. Re-raises if every attempt fails so the caller's per-file handler
    logs it and moves on. Waits ~3,6,12,24,48s between the 6 attempts.
    """
    for attempt in range(1, tries + 1):
        try:
            write_fn(path)
            return
        except OSError as e:                       # TimeoutError is an OSError
            if attempt == tries:
                raise
            wait = base_delay * (2 ** (attempt - 1))
            print(f"    I/O timeout (errno {getattr(e, 'errno', '?')}) writing "
                  f"{os.path.basename(path)} — retry {attempt}/{tries - 1} in {wait:.0f}s",
                  flush=True)
            time.sleep(wait)


def write_tsv(pages, txt_path):
    """Write page list to TSV matching pdftotext.R output format."""
    def _w(p):
        with open(p, "w", newline="", encoding="utf-8") as f:
            writer = csv.writer(f, delimiter="\t")
            writer.writerow(["page", "text"])
            for i, text in enumerate(pages, 1):
                writer.writerow([i, text])
    write_with_retry(_w, txt_path)


def write_raw_pages(pages, sources, parquet_path, tag):
    """Write the raw page text to parquet, one row per page, with newlines and
    multi-space column gaps PRESERVED. Read in R via
    arrow::read_parquet(path)$raw_text -> a character vector (one element per
    page), the input shape extract_front_matter_acronyms() expects. Written
    last, so its version tag (see output_tag()) marks the PDF as fully
    converted.
    """
    def _w(p):
        table = pa.table({
            "page": list(range(1, len(pages) + 1)),
            "raw_text": list(pages),
            "source": list(sources),
        }).replace_schema_metadata({"step01_version": tag})
        pq.write_table(table, p)
    write_with_retry(_w, parquet_path)


def output_tag(have_tesseract):
    """Version tag stored in the raw-pages parquet. Includes whether OCR ran,
    so outputs written without OCR are rebuilt once OCR is available."""
    return OUTPUT_VERSION + ("" if have_tesseract else "-noocr")


def is_current(txt_path, raw_pages_path, tag):
    """True when both outputs exist and carry the expected version tag."""
    if not (os.path.exists(txt_path) and os.path.exists(raw_pages_path)):
        return False
    try:
        meta = pq.read_schema(raw_pages_path).metadata or {}
    except Exception:
        return False
    return meta.get(b"step01_version") == tag.encode()


# ── Main ─────────────────────────────────────────────────────────────────────

def main():
    for tool in ("pdftotext", "pdftoppm"):
        if not shutil.which(tool):
            raise EnvironmentError(
                f"{tool} not found. Install poppler:\n"
                "  macOS:  brew install poppler\n"
                "  Ubuntu: sudo apt install poppler-utils")
    have_tesseract = OCR and shutil.which("tesseract") is not None
    if OCR and not have_tesseract:
        print("WARNING: tesseract not found; scanned pages will be left empty "
              "(source = no_ocr). Install: brew install tesseract")
    if WORDS is None:
        print(f"WARNING: no word list at {WORDS_PATH}; garbled-text detection "
              "and OCR quality checks are off.")

    os.makedirs(TXT_DIR, exist_ok=True)
    os.makedirs(RAW_PAGES_DIR, exist_ok=True)

    # ── Orphan cleanup ───────────────────────────────────────────────────────
    # Delete any output file whose source PDF no longer exists (both the .txt
    # TSV and the .parquet raw-pages artifact).
    pdf_stems = set()
    for fname in os.listdir(PDF_DIR):
        if os.path.isfile(os.path.join(PDF_DIR, fname)):
            stem = fname[:-4] if fname.lower().endswith(".pdf") else fname
            pdf_stems.add(stem)

    deleted = 0
    for out_dir, ext in ((TXT_DIR, ".txt"), (RAW_PAGES_DIR, ".parquet")):
        for out_fname in sorted(os.listdir(out_dir)):
            if out_fname.endswith(ext) and out_fname[:-len(ext)] not in pdf_stems:
                os.remove(os.path.join(out_dir, out_fname))
                print(f"  Removed orphan: {out_fname}")
                deleted += 1
    if deleted:
        print(f"Removed {deleted} orphaned output file(s).\n")

    # ── Select files ─────────────────────────────────────────────────────────
    files = sorted(os.listdir(PDF_DIR))
    print(f"Files in plan_pdfs/: {len(files)}")

    # TESTING: restrict to the first TESTING_N Region_Years (coherent end-to-end subset).
    if TESTING:
        rys  = sorted({ry for ry in map(_region_year, files) if ry})
        keep = set(rys[:TESTING_N])
        files = [f for f in files if _region_year(f) in keep]
        print(f"TESTING mode: {len(files)} file(s) across {len(keep)} "
              f"Region_Year(s): {', '.join(sorted(keep))}")

    todo = []
    skipped = 0
    for fname in files:
        pdf_path = os.path.join(PDF_DIR, fname)
        if os.path.isdir(pdf_path):
            continue
        if not is_pdf(pdf_path):
            print(f"  Skipping non-PDF: {fname[:70]}")
            skipped += 1
            continue
        stem = fname[:-4] if fname.lower().endswith(".pdf") else fname
        txt_path       = os.path.join(TXT_DIR, stem + ".txt")
        raw_pages_path = os.path.join(RAW_PAGES_DIR, stem + ".parquet")
        if is_current(txt_path, raw_pages_path, output_tag(have_tesseract)) and not CLOBBER:
            skipped += 1
            continue
        todo.append((fname, pdf_path, txt_path, raw_pages_path))
    print(f"To convert: {len(todo)}  (OCR {'on' if have_tesseract else 'off'}, "
          f"{OCR_WORKERS} workers)")

    # ── Convert ──────────────────────────────────────────────────────────────
    # Two kinds of work share one process pool: text extraction per PDF, then
    # image check + OCR per page, so a 1,000-page scanned appendix is spread
    # over all workers. A PDF is written as soon as its last page comes back.
    converted = failed = 0
    totals = {}
    state = {}          # fname -> dict(layout, reading, sources, pending, paths)
    os.environ["OMP_THREAD_LIMIT"] = "1"   # one tesseract thread per worker
    with ProcessPoolExecutor(OCR_WORKERS) as ex:
        futures = {ex.submit(extract_pdf, t[1]): ("pdf", t) for t in todo}

        def finish(fname):
            nonlocal converted, failed
            s = state.pop(fname)
            try:
                write_tsv(s["reading"], s["txt_path"])
                write_raw_pages(s["layout"], s["sources"], s["raw_pages_path"],
                                output_tag(have_tesseract))
            except Exception as e:
                print(f"  ERROR writing {fname[:70]}: {e}")
                failed += 1
                return
            counts = {}
            for src in s["sources"]:
                counts[src] = counts.get(src, 0) + 1
                totals[src] = totals.get(src, 0) + 1
            detail = ", ".join(f"{k} {v}" for k, v in sorted(counts.items()) if k != "text")
            print(f"  {fname[:70]}: {len(s['sources'])} pages"
                  + (f" ({detail})" if detail else ""), flush=True)
            converted += 1

        while futures:
            done, _ = wait(futures, return_when=FIRST_COMPLETED)
            for fut in done:
                kind, info = futures.pop(fut)
                if kind == "pdf":
                    fname, pdf_path, txt_path, raw_pages_path = info
                    try:
                        layout, reading, jobs = fut.result()
                    except Exception as e:
                        print(f"  ERROR: {fname[:70]}: {e}")
                        failed += 1
                        continue
                    state[fname] = dict(layout=layout, reading=reading,
                                        sources=["text"] * len(reading),
                                        pending=len(jobs), txt_path=txt_path,
                                        raw_pages_path=raw_pages_path)
                    for page, job_kind, ratio in jobs:
                        if job_kind == "garbled" and not have_tesseract:
                            state[fname]["sources"][page - 1] = "text_garbled"
                            state[fname]["pending"] -= 1
                            continue
                        f2 = ex.submit(ocr_job, pdf_path, page, job_kind, ratio,
                                       have_tesseract)
                        futures[f2] = ("page", fname)
                    if state[fname]["pending"] == 0:
                        finish(fname)
                else:
                    fname = info
                    s = state[fname]
                    try:
                        page, source, text = fut.result()
                        s["sources"][page - 1] = source
                        if text is not None:
                            s["layout"][page - 1] = text
                            s["reading"][page - 1] = text
                    except Exception:
                        traceback.print_exc()
                    s["pending"] -= 1
                    if s["pending"] == 0:
                        finish(fname)

    print(f"\nDone. Converted: {converted}  Skipped (already done): {skipped}  "
          f"Failed: {failed}")
    if totals:
        print("Pages by source: " +
              ", ".join(f"{k} {v}" for k, v in sorted(totals.items(), key=lambda kv: -kv[1])))


if __name__ == "__main__":
    main()
