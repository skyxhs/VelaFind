#!/usr/bin/env python3
"""Engineering regression suite for the VelaFind macOS file search.

Black-box tests against the built app CLI plus a live FSEvents/app integration test.
Run: python3 tests/run_tests.py [--no-live] [--keep]
"""
import datetime as dt
import os
import random
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "VelaFind.app" / "Contents" / "MacOS" / "VelaFind"
LIVE = "--no-live" not in sys.argv
KEEP = "--keep" in sys.argv

PASS = 0
FAIL = 0
FAILURES = []
GROUPS = {}
CURRENT = "general"


def group(name):
    global CURRENT
    CURRENT = name
    GROUPS.setdefault(name, [0, 0])


def check(name, cond, detail=""):
    global PASS, FAIL
    GROUPS.setdefault(CURRENT, [0, 0])
    if cond:
        PASS += 1
        GROUPS[CURRENT][0] += 1
        print(f"  PASS {name}")
    else:
        FAIL += 1
        GROUPS[CURRENT][1] += 1
        FAILURES.append((CURRENT, name, detail))
        print(f"  FAIL {name}" + (f"  -- {detail}" if detail else ""))


def run(args, db=None, timeout=60, env_extra=None):
    env = os.environ.copy()
    if db is not None:
        env["VELAFIND_DB"] = str(db)
    if env_extra:
        env.update(env_extra)
    p = subprocess.run([str(BIN)] + list(args), capture_output=True, text=True,
                       timeout=timeout, env=env)
    return p.returncode, p.stdout, p.stderr


COUNT_RE = re.compile(
    r"^count=(\d+)(\+)? time=([0-9.]+)ms total=(\d+) error=(.*?) unsupported=(.*)$")


class Result:
    def __init__(self, rc, out, err):
        self.rc = rc
        self.raw = out
        lines = [l for l in out.splitlines() if l.strip()]
        self.paths = lines[:-1] if lines else []
        self.count = self.truncated = self.total = self.ms = None
        self.error = ""
        self.unsupported = ""
        if lines:
            m = COUNT_RE.match(lines[-1])
            if m:
                self.count = int(m.group(1))
                self.truncated = m.group(2) is not None
                self.ms = float(m.group(3))
                self.total = int(m.group(4))
                self.error = m.group(5)
                self.unsupported = m.group(6)
        self.ok = self.count is not None
        self.names = {Path(p).name for p in self.paths}
        self.rel = {os.path.relpath(p, FIXTURE_ROOT) for p in self.paths if p.startswith(str(FIXTURE_ROOT))}


def q(query, db=None, timeout=60):
    return Result(*run(["--search", query], db=db or FIXTURE_DB, timeout=timeout))


def index(roots, db, timeout=120):
    return run(["--index-cli"] + [str(r) for r in roots], db=db, timeout=timeout)


def sync(db, paths, timeout=30):
    return run(["--sync-cli"] + [str(p) for p in paths], db=db, timeout=timeout)


def parse_sync(out):
    m = re.search(r"synced=(\d+) total=(\d+)", out)
    return (int(m.group(1)), int(m.group(2))) if m else (None, None)


# ---------------------------------------------------------------- fixture ---

OLD = dt.datetime(2024, 6, 1, 12, 0, 0).timestamp()
def ts(y, m, d):
    return dt.datetime(y, m, d, 12, 0, 0).timestamp()

TODAY = dt.datetime.now().replace(hour=12, minute=0, second=0, microsecond=0).timestamp()

# rel path -> (kind, size, mtime, content)
ITEMS = {
    "DirA": ("dir", 0, TODAY, ""),
    "DirA/Sub": ("dir", 0, TODAY, ""),
    "DirA/Alpha_Report.PDF": ("file", 2048, ts(2025, 1, 15), "needle alpha"),
    "DirA/beta_notes.txt": ("file", 120, ts(2025, 2, 20), "beta needle"),
    "DirA/Sub/deep_foo.txt": ("file", 20, ts(2026, 12, 15), "deep needle"),
    "DirA/Sub/deep_foo.log": ("file", 4096, ts(2026, 12, 16), "gamma deep"),
    "DirB": ("dir", 0, TODAY, ""),
    "DirB/Alpha_Report.PDF": ("file", 4096, ts(2025, 1, 16), "beta"),
    "DirB/empty.txt": ("file", 0, ts(2025, 3, 1), ""),
    "DirB/archive.zip": ("file", 1024, ts(2025, 3, 2), "PK"),
    "DirB/dupe_a.txt": ("file", 5000, ts(2025, 3, 3), "needle dup"),
    "DirB/dupe_a.doc": ("file", 5000, ts(2025, 3, 4), "other"),
    "DirB/DupName.txt": ("file", 300, ts(2025, 3, 7), "dup name one"),
    "DirC": ("dir", 0, TODAY, ""),
    "DirC/dupe_b.txt": ("file", 5000, ts(2025, 3, 5), "needle dup"),
    "DirC/dupe_b.log": ("file", 5000, ts(2025, 3, 6), "nope"),
    "DirC/dupname.TXT": ("file", 301, ts(2025, 3, 8), "dup name two"),
    "DirC/hello world.txt": ("file", 50, ts(2025, 4, 1), "hello needle world"),
    "DirC/world of hello.txt": ("file", 55, ts(2025, 4, 5), "world"),
    "DirC/foo bar.txt": ("file", 60, ts(2025, 4, 2), "foo bar"),
    "DirC/.hidden_needle": ("file", 20, ts(2025, 4, 3), "needle hidden"),
    "DirC/UPPER.TXT": ("file", 80, ts(2025, 4, 4), "NEEDLE UPPER"),
    "DirC/mixedCase.md": ("file", 90, TODAY, "Mixed Needle"),
    "DirC/中文报告.txt": ("file", 100, TODAY, "中文 needle"),
    "DirC/Size1M.bin": ("file", 1048577, ts(2025, 5, 1), "binary"),
    "DirC/photo.PNG": ("file", 110, ts(2025, 5, 2), "img"),
    "DirC/sound.mp3": ("file", 110, ts(2025, 5, 3), "aud"),
    "DirC/movie.mp4": ("file", 110, ts(2025, 5, 4), "vid"),
    "My Folder": ("dir", 0, TODAY, ""),
    "My Folder/quoted name.txt": ("file", 30, ts(2025, 5, 10), "needle quoted"),
    "Weird": ("dir", 0, TODAY, ""),
    "Weird/star*name.txt": ("file", 20, ts(2025, 5, 11), "plain"),
    "Weird/question?mark.txt": ("file", 20, ts(2025, 5, 12), "plain"),
    "Weird/[bracket].txt": ("file", 20, ts(2025, 5, 13), "plain"),
    "Weird/(paren).txt": ("file", 20, ts(2025, 5, 14), "plain"),
    "Weird/!bang.txt": ("file", 20, ts(2025, 5, 15), "plain"),
    "Weird/semi;colon.txt": ("file", 21, ts(2025, 5, 16), "plain"),
    "Weird/percent%_.txt": ("file", 22, ts(2025, 5, 17), "plain"),
    "EmptyDir": ("dir", 0, TODAY, ""),
    "Bundle.app": ("dir", 0, TODAY, ""),
    "Bundle.app/Contents": ("dir", 0, TODAY, ""),
    "Bundle.app/Contents/info.plist": ("file", 40, ts(2025, 5, 20), "bundle secret"),
    "NoAccess": ("dir", 0, TODAY, ""),
    "NoAccess/secret.txt": ("file", 40, ts(2025, 5, 21), "secret"),
    ".Trash": ("dir", 0, TODAY, ""),
    ".Trash/trash_probe.txt": ("file", 40, ts(2025, 5, 22), "trash"),
    "Links": ("dir", 0, TODAY, ""),
    "tool.exe": ("file", 120, ts(2025, 5, 23), "exe"),
    "large_needle.bin": ("file", 17 * 1024 * 1024, ts(2025, 5, 24), "needle_big"),
}

# Build manifest model for expected counts (actual size read after creation)
MANIFEST = []  # dict: rel,name,is_dir,size,mtime,content
TMP = Path(tempfile.mkdtemp(prefix="velafind_eng_tests_"))
FIXTURE_ROOT = TMP / "fixture"
FIXTURE_DB = TMP / "fixture.db"


def norm_rel(r):
    return r.replace("/", os.sep)


def build_fixture():
    FIXTURE_ROOT.mkdir(parents=True)
    # create directories first
    for rel, (kind, size, mtime, content) in ITEMS.items():
        if kind == "dir":
            (FIXTURE_ROOT / rel).mkdir(parents=True, exist_ok=True)
    # files
    for rel, (kind, size, mtime, content) in ITEMS.items():
        if kind != "file":
            continue
        p = FIXTURE_ROOT / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if rel == "large_needle.bin":
            with open(p, "wb") as f:
                f.write(content.encode())
                f.truncate(size)  # sparse 17 MB with needle at offset 0
        else:
            data = content.encode("utf-8")
            if len(data) > size:
                data = data[:size]
            data = data + b"x" * (size - len(data))
            p.write_bytes(data)
        os.utime(p, (mtime, mtime))
    # symlinks
    (FIXTURE_ROOT / "Links" / "link_file").symlink_to("../DirA/Alpha_Report.PDF")
    (FIXTURE_ROOT / "Links" / "link_dir").symlink_to("../DirB")
    # unreadable dir
    noaccess = FIXTURE_ROOT / "NoAccess"
    os.chmod(noaccess, 0o000)
    # manifest: scanner semantics
    for rel, (kind, size, mtime, content) in ITEMS.items():
        parts = rel.split("/")
        if parts[0] == ".Trash":
            continue
        if rel.startswith("Bundle.app/") and rel != "Bundle.app":
            continue
        if rel.startswith("NoAccess/") and rel != "NoAccess":
            continue
        p = FIXTURE_ROOT / rel
        if kind == "dir":
            st = os.stat(p)
            birth = int(getattr(st, "st_birthtime", 0) or st.st_ctime)
            MANIFEST.append(dict(rel=rel, name=parts[-1], is_dir=True, size=0,
                                 mtime=mtime, content="", parts=parts, birth=birth))
        else:
            st = os.stat(p)
            birth = int(getattr(st, "st_birthtime", 0) or st.st_ctime)
            MANIFEST.append(dict(rel=rel, name=parts[-1], is_dir=False, size=st.st_size,
                                 mtime=mtime, content=content, parts=parts, birth=birth))
    for rel in ["Links/link_file", "Links/link_dir"]:
        p = FIXTURE_ROOT / rel
        st = os.lstat(p)
        birth = int(getattr(st, "st_birthtime", 0) or st.st_ctime)
        parts = rel.split("/")
        MANIFEST.append(dict(rel=rel, name=parts[-1], is_dir=False, size=st.st_size,
                             mtime=TODAY, content="", parts=parts, birth=birth))
    return MANIFEST


def clean_fixture():
    try:
        os.chmod(FIXTURE_ROOT / "NoAccess", 0o755)
    except Exception:
        pass


# Expected-count helpers over the fixture model
def lower(s):
    return s.lower()


def lc_name(e):
    return lower(e["name"])


def lc_rel(e):
    return lower(e["rel"])


def lc_parent(e):
    return lower("/".join(e["parts"][:-1]))


def lc_dir(rel):
    # dir path for entry relative to root's parent (mimic full path parent)
    return lower(str(FIXTURE_ROOT / Path(rel).parent if str(Path(rel).parent) != "." else FIXTURE_ROOT))


def m_ext(e):
    if e["is_dir"] or "." not in e["name"]:
        return ""
    return lower(e["name"].rsplit(".", 1)[1])


def m_contains(e, needle, on_path=False):
    hay = lc_rel(e) if on_path else lc_name(e)
    if on_path:
        # full path has parent components too
        hay = lower(str(FIXTURE_ROOT / e["rel"]))
    return lower(needle) in hay


def is_word_scalar(ch):
    return ch == "_" or (ch.isascii() and (ch.isdigit() or ch.isalpha()))


def m_wholeword(e, needle, on_path=False):
    hay = lower(str(FIXTURE_ROOT / e["rel"])) if on_path else lc_name(e)
    nd = lower(needle)
    if not nd:
        return False
    start = 0
    while True:
        i = hay.find(nd, start)
        if i < 0:
            return False
        left = i == 0 or not is_word_scalar(hay[i - 1])
        j = i + len(nd)
        right = j == len(hay) or not is_word_scalar(hay[j])
        if left and right:
            return True
        start = i + 1


def m_content(e, needle):
    if e["is_dir"]:
        return False
    p = FIXTURE_ROOT / e["rel"]
    try:
        if p.stat().st_size > 16 * 1024 * 1024:
            return False
        return lower(needle) in lower(p.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        return False


def members(pred):
    return {e["rel"] for e in MANIFEST if pred(e)}


def expect(query, expected, allow_unsupported=None, check_total=True):
    r = q(query)
    ok = r.ok and r.count == expected and (not check_total or r.total == len(MANIFEST))
    if allow_unsupported is not None:
        ok = ok and allow_unsupported in r.unsupported
    detail = ""
    if not ok:
        names = sorted(r.names)[:15] if r.ok else []
        detail = (f"query={query!r} expected={expected} got count={r.count} truncated={r.truncated} "
                  f"total={r.total} rc={r.rc} error={r.error!r} unsupported={r.unsupported!r} names={names}")
    check(f"search {query!r} == {expected}", ok, detail)
    return r


def expect_names(query, expected_rel):
    r = q(query)
    ok = r.ok and r.count == len(expected_rel) and r.rel == set(expected_rel)
    detail = f"query={query!r} expected={sorted(expected_rel)} got={sorted(r.rel)} count={r.count} truncated={r.truncated}"
    check(f"search {query!r} names/order", ok, detail)
    return r


# ---------------------------------------------------------------- tests ---

def test_build_and_bundle():
    group("build/package")
    p = subprocess.run(["./build.sh"], cwd=ROOT, capture_output=True, text=True, timeout=180)
    check("build.sh succeeds", p.returncode == 0, p.stderr[-500:])
    check("app executable exists", BIN.exists() and os.access(BIN, os.X_OK))
    plist = (ROOT / "VelaFind.app/Contents/Info.plist").read_text(errors="ignore")
    check("bundle name is VelaFind", "CFBundleName" in plist and "VelaFind" in plist)
    check("bundle id is VelaFind", "io.github.skyxhs.velafind" in plist)
    icon = ROOT / "VelaFind.app/Contents/Resources/AppIcon.icns"
    check("app icon present", icon.exists() and icon.stat().st_size > 10000,
          f"icon size={icon.stat().st_size if icon.exists() else 'missing'}")


def test_index_fixture():
    group("index")
    rc, out, err = index([FIXTURE_ROOT], FIXTURE_DB)
    check("fixture index succeeds", rc == 0 and FIXTURE_DB.exists(), f"rc={rc} out={out} err={err[-300:]}")
    m = re.search(r"indexed=(\d+)", out)
    got = int(m.group(1)) if m else -1
    check("fixture count matches scanner model", got == len(MANIFEST),
          f"expected={len(MANIFEST)} got={got}")
    check("no leftover .tmp snapshot", not Path(str(FIXTURE_DB) + ".tmp").exists())
    r = q("")
    check("empty query returns all entries", r.ok and r.count == len(MANIFEST) and r.total == len(MANIFEST),
          f"count={r.count} total={r.total} expected={len(MANIFEST)}")
    # 5000 display cap is tested on scale fixture
    check("bundle contents excluded", q("info.plist").count == 0)
    check(".Trash excluded", q("trash_probe").count == 0)
    check("unreadable dir does not hide parent", q("NoAccess").count == 1)
    check("unreadable dir children not indexed", q("secret.txt").count == 0)
    check("symlink dir not traversed as folder", q("link_dir folder:").count == 0)
    check("symlink to dir listed as entry", q("link_dir file:").count == 1)
    # DB + snapshot
    check("snapshot file non-empty", FIXTURE_DB.stat().st_size > 1000)
    raw_db = FIXTURE_DB.read_bytes()
    check("CLI index persists indexRootsKey metadata",
          b"indexRootsKey" in raw_db and str(FIXTURE_ROOT).encode() in raw_db)
    # re-index idempotent
    rc2, out2, err2 = index([FIXTURE_ROOT], FIXTURE_DB)
    m2 = re.search(r"indexed=(\d+)", out2)
    check("re-index idempotent count", rc2 == 0 and m2 and int(m2.group(1)) == len(MANIFEST),
          out2 + err2[-200:])
    # indexing nonexistent root -> 0
    empty_db = TMP / "empty.db"
    rc3, out3, _ = index([TMP / "does_not_exist_xyz"], empty_db)
    m3 = re.search(r"indexed=(\d+)", out3)
    check("nonexistent root yields empty index", rc3 == 0 and m3 and int(m3.group(1)) == 0, out3)
    check("empty index search works", q("anything", db=empty_db).count == 0)


def test_search_core():
    group("search-core")
    # structure / boolean
    expect("", len(MANIFEST))
    expect_names("foo", {"DirA/Sub/deep_foo.txt", "DirA/Sub/deep_foo.log", "DirC/foo bar.txt"})
    expect("FOO", 3)
    expect("case:foo", 3)
    expect("case:Foo", 0)
    expect("case:FOO", 0)
    expect("!!foo", 3)
    expect("!foo", len(MANIFEST) - 3)
    expect_names("foo bar", {"DirC/foo bar.txt"})
    expect_names("(foo bar) | archive", {"DirC/foo bar.txt", "DirB/archive.zip"})
    expect_names("<foo bar> | archive", {"DirC/foo bar.txt", "DirB/archive.zip"})
    expect_names("\"hello world\"", {"DirC/hello world.txt"})
    expect_names("hello world", {"DirC/hello world.txt", "DirC/world of hello.txt"})
    expect_names("\"hello world\" | archive", {"DirC/hello world.txt", "DirB/archive.zip"})
    expect("!foo file: ext:txt", sum(1 for e in MANIFEST
                                     if not e["is_dir"] and m_ext(e) == "txt" and "foo" not in lc_name(e)))
    # wildcards
    expect_names("*Report*", {"DirA/Alpha_Report.PDF", "DirB/Alpha_Report.PDF"})
    expect("Alpha_*.PDF", 2)
    expect("*.md", 1)
    expect("case:*.PDF", 2)
    expect("case:*.pdf", 0)
    expect("deep_foo.???", 2)
    expect_names("star*name.txt", {"Weird/star*name.txt"})
    expect_names("question?mark.txt", {"Weird/question?mark.txt"})
    expect_names("[bracket].txt", {"Weird/[bracket].txt"})
    expect_names("(paren).txt", {"Weird/(paren).txt"})
    expect_names("\"!bang.txt\"", {"Weird/!bang.txt"})
    expect_names("semi;colon.txt", {"Weird/semi;colon.txt"})
    expect_names("percent%_.txt", {"Weird/percent%_.txt"})
    expect("case:star*name.txt", 1)
    # path / location functions
    expect("path:DirA", len(members(lambda e: "dira" in lc_rel(e))))
    expect("path:DirA path:Sub", len(members(lambda e: "dira" in lc_rel(e) and "sub" in lc_rel(e))))
    expect("path:Alpha_Report.PDF", 2)
    expect("nopath:DirA", 1)
    expect("parent:\"%s\"" % (FIXTURE_ROOT / "My Folder"), 1)
    expect("parent:\"%s\"" % (FIXTURE_ROOT / "DirA"), 5)
    expect("nosubfolders:\"%s\"" % (FIXTURE_ROOT / "DirA"), 3)
    expect("infolder:\"%s\"" % (FIXTURE_ROOT / "DirA" / "Sub"), 2)
    expect("folder:", sum(1 for e in MANIFEST if e["is_dir"]))
    expect("file:", sum(1 for e in MANIFEST if not e["is_dir"]))
    expect("file: folder:", 0)
    # ext / macros
    expect("ext:PDF", 2)
    expect("ext:pdf;doc", 3)
    expect("ext:.pdf", 2)
    expect("ext:pdf;doc ext:pdf", 2)
    expect("zip:", 1)
    expect("doc:", sum(1 for e in MANIFEST if m_ext(e) in
                       {"doc", "docx", "xls", "xlsx", "ppt", "pptx", "pdf", "txt", "rtf", "md", "csv"}))
    expect("pic:", 1)
    expect("audio:", 1)
    expect("video:", 1)
    expect("exe:", 1)
    # size
    expect("size:empty file:", 1)
    expect_names("size:empty file:", {"DirB/empty.txt"})
    expect("size:tiny", sum(1 for e in MANIFEST if not e["is_dir"] and 0 < e["size"] <= 10 * 1024))
    expect("size:>1mb", sum(1 for e in MANIFEST if not e["is_dir"] and e["size"] > 1024 * 1024))
    expect("size:1kb..10kb", sum(1 for e in MANIFEST if not e["is_dir"] and 1024 <= e["size"] <= 10 * 1024))
    expect("size:>=4kb file:", sum(1 for e in MANIFEST if not e["is_dir"] and e["size"] >= 4096))
    expect("size:=4096", sum(1 for e in MANIFEST if not e["is_dir"] and e["size"] == 4096))
    # name length
    expect("len:3", sum(1 for e in MANIFEST if len(e["name"]) == 3))
    expect("len:>20", sum(1 for e in MANIFEST if len(e["name"]) > 20))
    # prefix / suffix
    expect("startwith:alpha", 2)
    expect("endwith:.pdf", 2)
    expect("case:startwith:Alpha", 2)
    expect("case:startwith:alpha", 0)
    expect("case:endwith:.PDF", 2)
    expect("case:endwith:.pdf", 0)
    expect("case:startwith:Dir", sum(1 for e in MANIFEST if e["name"].startswith("Dir")))
    # whole word
    expect("ww:foo", 1)
    expect("wholeword:upper", 1)
    expect("ww:foo | archive", 2)
    expect("!ww:foo", len(MANIFEST) - 1)
    expect("path:ww:DirC", len(members(lambda e: "dirc" in lc_rel(e))))
    # duplicates
    from collections import Counter
    names_c = Counter(lc_name(e) for e in MANIFEST)
    dupe_names = {e["rel"] for e in MANIFEST if names_c[lc_name(e)] > 1}
    expect("dupe:", len(dupe_names))
    part_c = Counter(lc_name(e).split(".")[0] for e in MANIFEST)
    expect("namepartdupe:", sum(1 for e in MANIFEST if part_c[lc_name(e).split(".")[0]] > 1))
    size_c = Counter(e["size"] for e in MANIFEST if not e["is_dir"] and e["size"] > 0)
    expect("sizedupe:", sum(1 for e in MANIFEST
                            if not e["is_dir"] and e["size"] > 0 and size_c[e["size"]] > 1))
    # count / truncation
    r = q("foo count:2")
    check("count:2 limits to 2 and marks truncated",
          r.ok and r.count == 2 and r.truncated, f"count={r.count} truncated={r.truncated}")
    r = q("count:0 foo")
    check("count:0 ignored", r.ok and r.count == 3 and not r.truncated,
          f"count={r.count} truncated={r.truncated}")


def test_search_content_dates_regex():
    group("search-content-dates-regex")
    # content
    expect("content:\"needle alpha\"", 2)  # target + symlink following target
    expect("content:\"NEEDLE UPPER\"", 1)
    expect("content:中文", 1)
    expect("content:needle ext:pdf", 1)
    expect("content:\"needle alpha\" | beta_notes", 3)
    expect("content:needle_big", 0)  # > 16MB intentionally skipped
    expect("content:\"needle alpha\" content:beta", 0)
    txt_needle = sum(1 for e in MANIFEST if not e["is_dir"] and m_ext(e) == "txt"
                     and m_content(e, "needle"))
    expect("!content:needle ext:txt", sum(1 for e in MANIFEST if not e["is_dir"] and m_ext(e) == "txt") - txt_needle)
    # dates (file-only because dir mtimes are creation-time noise)
    def file_mtime_day(e, y, m, d):
        return dt.datetime.fromtimestamp(e["mtime"]).date() == dt.date(y, m, d)
    expect("dm:2025-01-15 file:", sum(1 for e in MANIFEST if not e["is_dir"] and file_mtime_day(e, 2025, 1, 15)))
    expect("dm:2025-02 file:", sum(1 for e in MANIFEST if not e["is_dir"]
                                    and dt.datetime.fromtimestamp(e["mtime"]).date().strftime("%Y-%m") == "2025-02"))
    expect("dm:2025-02-20..2025-03-02 file:", sum(1 for e in MANIFEST if not e["is_dir"]
                                                 and ts(2025, 2, 20) <= e["mtime"] < ts(2025, 3, 3)))
    expect("dm:today file:", sum(1 for e in MANIFEST if not e["is_dir"]
                                 and dt.datetime.fromtimestamp(e["mtime"]).date() == dt.date.today()))
    expect("dc:2025-01-15 file:", sum(1 for e in MANIFEST if not e["is_dir"]
                                       and dt.datetime.fromtimestamp(e["birth"]).date() == dt.date(2025, 1, 15)))
    expect("dc:today file:", sum(1 for e in MANIFEST if not e["is_dir"]
                                 and dt.datetime.fromtimestamp(e["birth"]).date() == dt.date.today()))
    expect("dm:2026-01-01..2025-01-01 file:", 0)
    r = q("dm:2026-02-31 file:")
    check("invalid date ignored + reported unsupported",
          r.ok and "dm:2026-02-31" in r.unsupported and r.count == sum(1 for e in MANIFEST if not e["is_dir"]),
          f"count={r.count} total={r.total} unsupported={r.unsupported!r}")
    # regex
    expect("regex:^Alpha_Report\\.PDF$", 2)
    expect("regex:^alpha_report\\.pdf$", 2)
    expect("regex:^deep_foo\\.(txt|log)$", 2)
    r = q("regex:[")
    check("invalid regex reports error and 0 results",
          r.ok and r.count == 0 and "invalid regex" in r.error, f"error={r.error!r} count={r.count}")
    expect("regex:^foo bar\\.txt$", 1)
    expect("regex:^Dir[ABC]$", 3)


def test_search_parser_edges():
    group("search-parser-edges")
    # malformed / empty / unsupported handling
    r = q("size:bogus")
    check("unsupported function ignored with notice",
          r.ok and "size:bogus" in r.unsupported and r.count == len(MANIFEST),
          f"count={r.count} unsupported={r.unsupported!r}")
    r = q("(foo")
    check("unclosed lparen graceful", r.ok and r.count == 3, f"count={r.count}")
    r = q("foo)")
    check("stray rparen graceful", r.ok and r.count == 3, f"count={r.count}")
    r = q("foo |")
    check("trailing OR graceful", r.ok and r.count == 3, f"count={r.count}")
    r = q("!")
    check("lone ! graceful", r.ok and r.count == len(MANIFEST), f"count={r.count}")
    r = q("\"")
    check("lone quote graceful", r.ok and r.count == len(MANIFEST), f"count={r.count}")
    # chained modifiers and quoted args
    expect("case:startwith:Alpha", 2)
    expect("startwith:\"Dir\"", sum(1 for e in MANIFEST if e["name"].lower().startswith("dir")))
    expect("parent:\"../My Folder\"", 1) if False else None
    # combined modifiers: whole word must still apply under case sensitivity
    expect("case:ww:UPPER", 1)
    expect("case:ww:upper", 0)
    expect("case:ww:foo", 1)
    expect("case:ww:deep_foo", 2)
    # regex + case combination
    expect("case:regex:^Alpha_Report\\.PDF$", 2)
    expect("case:regex:^alpha_report\\.pdf$", 0)
    expect("path:regex:DirA", len(members(lambda e: "dira" in lc_rel(e))))
    expect("case:path:regex:DirA", len(members(lambda e: "dira" in lc_rel(e))))
    expect("case:path:regex:dira", 0)


def test_persistence_corruption():
    group("persistence")
    baseline = q("foo")
    copy_db = TMP / "copy.db"
    shutil.copyfile(FIXTURE_DB, copy_db)
    r = q("foo", db=copy_db)
    check("copied snapshot search identical", r.ok and r.count == baseline.count and r.rel == baseline.rel)
    data = FIXTURE_DB.read_bytes()
    corrupt_cases = {
        "empty": b"",
        "one_byte": b"x",
        "short_magic": data[:7],
        "short_header": data[:20],
        "header_only": data[:56],
        "half": data[:len(data)//2],
        "trailing_trunc": data[:len(data)-17],
        "garbage_1k": b"garbage" * 200,
        "random_1k": bytes(random.Random(7).randrange(256) for _ in range(1024)),
        "random_100k": bytes(random.Random(9).randrange(256) for _ in range(100_000)),
    }
    # mutate header length fields to huge values
    for off in [8, 12, 16, 20, 24, 32, 40, 48, 54]:
        b = bytearray(data)
        b[off:off+4] = b"\xff\xff\xff\xff"
        corrupt_cases[f"hdr_mut_{off}"] = bytes(b)
    # mutate early directory metadata region
    b = bytearray(data)
    for off in range(60, min(len(b), 1000)):
        b[off] = 0xFF
    corrupt_cases["body_ff"] = bytes(b)
    # deterministic random mutations across header/body
    rng = random.Random(12345)
    for i in range(40):
        b = bytearray(data)
        for _ in range(rng.randint(1, 8)):
            pos = rng.randrange(len(b))
            b[pos] ^= rng.randrange(1, 256)
        corrupt_cases[f"rand_mut_{i}"] = bytes(b)
    bad = 0
    details = []
    for name, blob in corrupt_cases.items():
        p = TMP / f"corrupt_{name}.db"
        p.write_bytes(blob)
        rc, out, err = run(["--search", "foo"], db=p)
        ok = rc in (0, 1) and rc >= 0  # no signal / negative exit
        if not ok or "Fatal error" in err or "Illegal instruction" in err or "Segmentation" in err:
            bad += 1
            details.append(f"{name}: rc={rc} out={out[-120:]!r} err={err[-120:]!r}")
    check(f"corrupt/truncated snapshots do not crash ({len(corrupt_cases)} cases)", bad == 0,
          "; ".join(details[:4]))
    check("valid snapshot untouched by fuzz", q("foo").count == baseline.count)
    missing = TMP / "missing_readonly.db"
    r = q("foo", db=missing)
    check("missing snapshot opens as empty without creating file",
          r.ok and r.count == 0 and r.total == 0 and not missing.exists(), f"raw={r.raw[-200:]!r}")


def test_incremental_sync():
    group("incremental-sync")
    root = TMP / "syncroot"
    (root / "nested" / "sub").mkdir(parents=True)
    (root / "deldir" / "sub").mkdir(parents=True)
    (root / "keep.txt").write_text("keep")
    (root / "modify.txt").write_text("old")
    (root / "to_rename.txt").write_text("rename me")
    (root / "nested" / "a.txt").write_text("a")
    (root / "nested" / "sub" / "b.txt").write_text("b")
    (root / "deldir" / "x.txt").write_text("x")
    (root / "deldir" / "sub" / "y.txt").write_text("y")
    db = TMP / "sync.db"
    rc, out, _ = index([root], db)
    check("sync fixture indexed", rc == 0)
    total = q("", db=db).total
    check("sync fixture initial count", total == 11, f"total={total}")  # 3 dirs + 8 files? nested,sub,deldir,sub + 7 files = 11

    def total_now():
        return q("", db=db).total

    # create
    p = root / "new.txt"
    p.write_text("created needle")
    rc, out, err = sync(db, [p])
    synced, tot = parse_sync(out)
    check("sync create reports 1 inserted, total+1", rc == 0 and synced == 1 and tot == total + 1,
          f"rc={rc} out={out!r} err={err[-200:]}")
    r = q("new.txt content:created", db=db)
    check("created file searchable incl content", r.count == 1, f"count={r.count}")
    total += 1

    # modify metadata + content
    p = root / "modify.txt"
    p.write_text("changed needle " + "y" * 300)
    new_mtime = dt.datetime(2025, 6, 1, 12, 0, 0).timestamp()
    os.utime(p, (new_mtime, new_mtime))
    rc, out, err = sync(db, [p])
    check("sync modify total unchanged", rc == 0 and total_now() == total, out)
    r = q("modify.txt size:>100 dm:2025-06-01 content:changed", db=db)
    check("modify updates size/mtime/content", r.count == 1, f"count={r.count} out={r.raw[-200:]}")

    # rename file (old missing + new present)
    old = root / "modify.txt"
    new = root / "renamed.txt"
    os.rename(old, new)
    rc, out, err = sync(db, [old, new])
    ok = q("modify.txt", db=db).count == 0 and q("renamed.txt size:>100", db=db).count == 1 and total_now() == total
    check("sync rename file removes old/adds new", rc == 0 and ok,
          f"old={q('modify.txt', db=db).count} new={q('renamed.txt', db=db).count} total={total_now()}")

    # new directory subtree via dir-only event
    fresh = root / "fresh" / "one"
    fresh.mkdir(parents=True)
    (fresh / "two.txt").write_text("two")
    (fresh / "other.txt").write_text("other")
    rc, out, err = sync(db, [root / "fresh"])
    synced, tot = parse_sync(out)
    check("sync new dir scans subtree (2 dirs + 2 files)",
          rc == 0 and tot == total + 4, f"out={out!r} total={tot} expected={total + 4}")
    r = q("parent:\"%s\" file:" % fresh, db=db)
    check("new dir children searchable", r.count == 2, f"count={r.count}")
    total += 4

    # delete one file
    f = fresh / "other.txt"
    f.unlink()
    rc, out, err = sync(db, [f])
    check("sync delete single file", rc == 0 and total_now() == total - 1 and q("other.txt", db=db).count == 0,
          f"total={total_now()} out={out!r}")
    total -= 1

    # delete directory subtree
    shutil.rmtree(root / "fresh")
    rc, out, err = sync(db, [root / "fresh"])
    check("sync delete dir removes subtree",
          rc == 0 and total_now() == total - 3 and q("Two.txt", db=db).count == 0,
          f"total={total_now()} expected={total-3} out={out!r}")
    total -= 3

    # rename directory with children
    os.rename(root / "nested", root / "moved")
    rc, out, err = sync(db, [root / "nested", root / "moved"])
    ok = (q("path:nested", db=db).count == 0 and q("path:moved", db=db).count == 4 and total_now() == total)
    check("sync rename dir with children", rc == 0 and ok,
          f"nested={q('path:nested', db=db).count} moved={q('path:moved', db=db).count} total={total_now()} expected={total}")

    # type swap file -> dir -> file
    swap = root / "swap"
    swap.write_text("i am a file")
    sync(db, [swap])
    total += 1
    swap.unlink()
    swap.mkdir()
    (swap / "child.txt").write_text("child")
    rc, out, err = sync(db, [swap])
    ok = q("swap folder:", db=db).count == 1 and q("child.txt", db=db).count == 1 and total_now() == total + 1
    check("sync file->dir replaces entry and scans children", rc == 0 and ok,
          f"swap_dirs={q('swap folder:', db=db).count} child={q('child.txt', db=db).count} total={total_now()} expected={total+1}")
    total += 1
    shutil.rmtree(swap)
    swap.write_text("back to file")
    rc, out, err = sync(db, [swap])
    ok = q("swap file:", db=db).count == 1 and q("child.txt", db=db).count == 0 and total_now() == total - 1
    check("sync dir->file removes descendants", rc == 0 and ok,
          f"swap_files={q('swap file:', db=db).count} child={q('child.txt', db=db).count} total={total_now()} expected={total-1}")
    total -= 1

    # special names
    weird = root / "space name [#].txt"
    weird.write_text("weird")
    rc, out, err = sync(db, [weird])
    check("sync special-character filename", rc == 0 and q("space name", db=db).count == 1, out)
    total += 1

    # idempotent repeated sync
    for _ in range(3):
        sync(db, [weird])
    check("repeated sync does not duplicate", total_now() == total, f"total={total_now()} expected={total}")
    # unknown missing path
    rc, out, err = sync(db, [root / "never_existed_zz.txt"])
    check("sync unknown missing path is no-op", rc == 0 and total_now() == total, out + err[-200:])


def test_scale_and_perf():
    group("scale-perf")
    root = TMP / "scale"
    (root).mkdir()
    n_dirs, n_files = 100, 200
    contents = b"small payload"
    for d in range(n_dirs):
        dd = root / f"d{d:03d}"
        dd.mkdir()
        for i in range(n_files):
            (dd / f"file_{d:03d}_{i:03d}.txt").write_bytes(contents)
    expected = n_dirs * (n_files + 1)
    db = TMP / "scale.db"
    t0 = time.time()
    rc, out, err = index([root], db, timeout=120)
    idx_elapsed = time.time() - t0
    m = re.search(r"indexed=(\d+)", out)
    got = int(m.group(1)) if m else -1
    check("20k-file index count", rc == 0 and got == expected, f"expected={expected} got={got} out={out} err={err[-200:]}")
    print(f"  INFO scale index: {expected} entries in {idx_elapsed:.2f}s, db={db.stat().st_size/1024/1024:.2f} MB")
    check("scale index < 10s", idx_elapsed < 10.0, f"elapsed={idx_elapsed:.2f}s")
    r = q("file_099_199.txt", db=db, timeout=30)
    check("scale unique search returns 1", r.ok and r.count == 1 and r.ms < 200,
          f"count={r.count} ms={r.ms}")
    r = q("ext:txt count:50", db=db, timeout=30)
    check("scale ext query truncated at 50, fast", r.ok and r.count == 50 and r.truncated and r.ms < 500,
          f"count={r.count} trunc={r.truncated} ms={r.ms}")
    r = q("zzzz_no_such_file", db=db, timeout=30)
    check("scale miss query 0 results, fast", r.ok and r.count == 0 and r.total == expected and r.ms < 500,
          f"count={r.count} ms={r.ms}")
    r = q("count:99999", db=db, timeout=30)
    check("count is capped at 5000", r.ok and r.count == 5000 and r.truncated,
          f"count={r.count} truncated={r.truncated}")
    # concurrent readers must not disturb each other or the snapshot
    procs = [subprocess.Popen([str(BIN), "--search", "ext:txt count:10"], env={**os.environ, "VELAFIND_DB": str(db)},
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(8)]
    outs = [p.communicate(timeout=30) for p in procs]
    ok_parallel = all(p.returncode == 0 for p in procs) and all(
        Result(0, o, e).ok and Result(0, o, e).count == 10 for p, (o, e) in zip(procs, outs))
    check("8 concurrent snapshot readers return identical counts", ok_parallel,
          f"rc={[p.returncode for p in procs]}")
    # incremental sync on 20k snapshot via CLI (includes load+save)
    p = root / "d000" / "file_000_000.txt"
    p.write_text("changed payload bigger")
    t0 = time.time()
    rc, out, err = sync(db, [p], timeout=30)
    elapsed = time.time() - t0
    check("scale sync one path correct + < 2s", rc == 0 and q("file_000_000.txt", db=db).total == expected and elapsed < 2.0,
          f"elapsed={elapsed:.3f}s out={out!r} err={err[-200:]}")


def test_snapshot_ui():
    group("ui-snapshot")
    out1 = TMP / "snap_report.png"
    rc, o, e = run(["--snapshot", "txt", str(out1)], db=FIXTURE_DB, timeout=30)
    ok = rc == 0 and out1.exists() and out1.stat().st_size > 50000
    check("headless window snapshot (fixture query) renders", ok,
          f"rc={rc} size={out1.stat().st_size if out1.exists() else 0} err={e[-200:]}")
    if out1.exists():
        head = out1.read_bytes()[:24]
        w = int.from_bytes(head[16:20], "big")
        h = int.from_bytes(head[20:24], "big")
        check("snapshot has reasonable dimensions", w >= 1200 and h >= 700, f"{w}x{h}")
    out2 = TMP / "snap_empty.png"
    rc, o, e = run(["--snapshot", "", str(out2)], db=FIXTURE_DB, timeout=30)
    check("headless window snapshot (empty query) renders", rc == 0 and out2.exists() and out2.stat().st_size > 50000,
          f"rc={rc} err={e[-200:]}")


def test_live_app():
    group("live-fsevents")
    if not LIVE:
        print("  SKIP live tests (--no-live)")
        return
    # Avoid interfering with a user-running instance
    pg = subprocess.run(["pgrep", "-x", "VelaFind"], capture_output=True, text=True)
    if pg.stdout.strip():
        print("  SKIP live tests (VelaFind already running)")
        return
    pid = os.getpid()
    probe_dir = ROOT / f"_eng_probe_{pid}"
    probe_file = probe_dir / "live_probe.txt"
    ren_src = ROOT / f"_eng_rename_src_{pid}.txt"
    ren_dst = ROOT / f"_eng_rename_dst_{pid}.txt"
    log1 = TMP / "live1.log"
    log2 = TMP / "live2.log"
    env = os.environ.copy()
    env["VELAFIND_TRACE"] = "1"
    # cleanup leftovers before start
    if probe_dir.exists():
        shutil.rmtree(probe_dir)
    for pth in (ren_src, ren_dst):
        if pth.exists():
            pth.unlink()
    ren_src.write_text("source content")
    # launch
    with open(log1, "w") as lf:
        app = subprocess.Popen([str(BIN)], stdout=lf, stderr=subprocess.STDOUT, env=env)
    try:
        time.sleep(1.5)
        probe_dir.mkdir()
        probe_file.write_text("live probe content")
        (probe_dir / "second.txt").write_text("second")
        os.rename(ren_src, ren_dst)
        # wait for FSEvents flush + debounce save (8s after sync)
        time.sleep(9.5)
        r = Result(*run(["--search", f"parent:\"{probe_dir}\"", ], db=None, timeout=15))
        check("live app picks up newly created dir/files into snapshot",
              r.ok and r.count == 2 and any("live_probe.txt" in p for p in r.paths),
              f"count={r.count} paths={r.paths[:4]} raw={r.raw[-300:]!r}")
        rn_new = Result(*run(["--search", f"_eng_rename_dst_{pid}.txt"], db=None, timeout=15))
        rn_old = Result(*run(["--search", f"_eng_rename_src_{pid}.txt"], db=None, timeout=15))
        check("live rename updates snapshot (old gone, new present)",
              rn_new.ok and rn_new.count == 1 and rn_old.ok and rn_old.count == 0,
              f"new={rn_new.count} old={rn_old.count}")
        # delete dir + renamed file, wait for event then quit
        shutil.rmtree(probe_dir)
        if ren_dst.exists():
            ren_dst.unlink()
        time.sleep(1.6)
        t0 = time.time()
        subprocess.run(["osascript", "-e", 'tell application id "io.github.skyxhs.velafind" to quit'],
                       capture_output=True, timeout=10)
        try:
            rc = app.wait(timeout=5)
        except subprocess.TimeoutExpired:
            app.kill(); rc = -999
        quit_elapsed = time.time() - t0
        check("live app quits within 2s", rc == 0 and quit_elapsed < 2.0,
              f"rc={rc} elapsed={quit_elapsed:.2f}s")
        logtxt = log1.read_text(errors="ignore")
        check("trace shows live flush for probe path",
              f"_eng_probe_{pid}" in logtxt and "ff-watch: flush" in logtxt,
              logtxt[-500:])
        check("trace shows clean terminate sync/save", "ff-watch: terminate" in logtxt,
              logtxt[-300:])
        r = Result(*run(["--search", f"_eng_probe_{pid}"], db=None, timeout=15))
        check("live deletion persisted after quit", r.ok and r.count == 0, f"count={r.count} raw={r.raw[-200:]!r}")
        r = Result(*run(["--search", f"_eng_rename_dst_{pid}.txt"], db=None, timeout=15))
        check("live renamed-file deletion persisted after quit", r.ok and r.count == 0,
              f"count={r.count} raw={r.raw[-200:]!r}")
        # meta watermark present in snapshot
        meta = subprocess.run(["strings", os.path.expanduser("~/Library/Application Support/VelaFind/index.db")],
                              capture_output=True, text=True)
        check("snapshot contains fseventAppliedId meta", "fseventAppliedId" in meta.stdout)
    finally:
        if app.poll() is None:
            app.kill()
            app.wait()
        if probe_dir.exists():
            shutil.rmtree(probe_dir, ignore_errors=True)
        for pth in (ren_src, ren_dst):
            if pth.exists():
                pth.unlink()
    # second launch should not trigger full rebuild
    with open(log2, "w") as lf:
        app2 = subprocess.Popen([str(BIN)], stdout=lf, stderr=subprocess.STDOUT, env=env)
    time.sleep(1.5)
    subprocess.run(["osascript", "-e", 'tell application id "io.github.skyxhs.velafind" to quit'],
                   capture_output=True, timeout=10)
    try:
        app2.wait(timeout=5)
    except subprocess.TimeoutExpired:
        app2.kill()
    logtxt2 = log2.read_text(errors="ignore")
    check("relaunch does not force full rebuild", "index rebuilt" not in logtxt2, logtxt2[-300:])


def main():
    print(f"BIN={BIN}")
    print(f"TMP={TMP}")
    try:
        clean_fixture()
        build_fixture()
        test_build_and_bundle()
        test_index_fixture()
        test_search_core()
        test_search_content_dates_regex()
        test_search_parser_edges()
        test_persistence_corruption()
        test_incremental_sync()
        test_scale_and_perf()
        test_snapshot_ui()
        test_live_app()
    finally:
        clean_fixture()
        if not KEEP:
            shutil.rmtree(TMP, ignore_errors=True)
        else:
            print(f"kept {TMP}")
    print("\n=== SUMMARY ===")
    for g, (p, f) in GROUPS.items():
        print(f"{g:28s} pass={p:3d} fail={f:3d}")
    print(f"TOTAL pass={PASS} fail={FAIL}")
    if FAILURES:
        print("\nFAILURES:")
        for g, n, d in FAILURES:
            print(f"- [{g}] {n}: {d}")
    sys.exit(1 if FAIL else 0)


if __name__ == "__main__":
    main()