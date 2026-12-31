#!/usr/bin/env python3
"""Builds data/ecdict.sqlite from ECDICT (https://github.com/skywind3000/ECDICT, MIT license).

Keeps only the columns Dict uses, and on top of ECDICT replaces the glosses in scripts/ecdict-fixes.tsv and adds the
words in scripts/ecdict-additions.tsv, with their inflected forms. Every form ECDICT lists is kept as a word, its
rule-made ones too: Dict cuts text by what is a word, and a real form left out ("abductors") cuts it wrong, while a
wrong one ("sheeps") never turns up in text. build.sh and the iPhone build run it with --if-stale, which builds only
when it or its lists changed; one build runs at a time, and the database is replaced only once built in full.

Provenance, per ECDICT's README at the pinned commit: its author compiled it from EDictAZ.txt (author unknown), a
CET-4-to-GRE word list with glosses (source not given), crawled phonetics, the open cdict-1.0 dictionary and user
contributions; English definitions and inflections come partly from WordNet and NodeBox; the marks are Collins
stars, Oxford 3000 membership, exam syllabi and BNC/contemporary corpus frequency. Its MIT license (bundled as
ECDICT-LICENSE.txt) covers the author's compilation; the rights in the older sources it drew on are not stated, so
redistribution is not established beyond that license. The owner accepts that for personal use and a free DMG for
friends; it is an open question before selling Dict (the App Store).
"""
import csv, fcntl, hashlib, os, sqlite3, sys, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "data")
CSV = os.path.join(DATA, "ecdict.csv")
DB = os.path.join(DATA, "ecdict.sqlite")
# One fixed ECDICT, so a fresh checkout builds the same database (and the fixes still find their words).
COMMIT = "bc015ed2e24a7abef49fc6dbbb7fe32c1dadaf8b"  # 2025-03-28
URL = f"https://raw.githubusercontent.com/skywind3000/ECDICT/{COMMIT}/ecdict.csv"
LICENSE_URL = f"https://raw.githubusercontent.com/skywind3000/ECDICT/{COMMIT}/LICENSE"
CSV_SHA256 = "1a6947e04785db63613a92e14903cdae7954f7e84860b10e68e5c7cbb3f9c3cf"
LICENSE_SHA256 = "f8552dd246f61a4e064569eae6194a01c6b3d63b03bf27c6ca863593c549ed0f"
LICENSE = os.path.join(DATA, "ECDICT-LICENSE.txt")
FIXES = os.path.join(ROOT, "scripts", "ecdict-fixes.tsv")
ADDITIONS = os.path.join(ROOT, "scripts", "ecdict-additions.tsv")
# ECDICT's exchange letters for the forms of a word, as its own rows name them ("chatbot的复数").
FORMS = {"s": "复数", "p": "过去式", "d": "过去分词", "i": "现在分词", "3": "第三人称单数", "r": "比较级", "t": "最高级"}


def entries(path, columns):
    """The tab-separated lines of a list, `columns` (a range) fields each; # starts a comment."""
    with open(path, encoding="utf-8") as f:
        for number, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line.strip() or line.startswith("#"):
                continue
            parts = [part.strip() for part in line.split("\t")]
            if len(parts) not in columns or not all(parts):
                sys.exit(f"{path}:{number}: expected word<TAB>translation" + ("[<TAB>forms]" if len(columns) > 1 else ""))
            yield parts + [""] * (max(columns) - len(parts))


def forms_of(word, exchange, path):
    """{form: [kind letters]} from "s:chatbots" or "p:retweeted/d:retweeted/i:retweeting/3:retweets"."""
    forms = {}
    for item in exchange.split("/"):
        kind, _, form = item.partition(":")
        if kind not in FORMS or not form:
            sys.exit(f"{path}: {word!r} has a form {item!r} that isn't kind:form")
        forms.setdefault(form, []).append(kind)
    return forms


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(url, path, expected):
    """The file at `path`, downloaded if missing; stops if it isn't the pinned one."""
    if not os.path.exists(path):
        print(f"downloading {url}…", file=sys.stderr)
        urllib.request.urlretrieve(url, path + ".part")
        os.replace(path + ".part", path)
    if sha256(path) != expected:
        sys.exit(f"{path} is not ECDICT {COMMIT[:7]}'s; delete it to download that one")


def stale():
    """Whether the database is missing or older than this builder or its lists."""
    if not (os.path.exists(DB) and os.path.exists(LICENSE)):
        return True
    built = os.path.getmtime(DB)
    return any(os.path.getmtime(path) > built for path in (os.path.abspath(__file__), FIXES, ADDITIONS))


os.makedirs(DATA, exist_ok=True)
# One build at a time (build.sh and the iPhone build may start together); the second then finds it up to date.
lock = open(os.path.join(DATA, "ecdict.lock"), "w")
fcntl.flock(lock, fcntl.LOCK_EX)
if "--if-stale" in sys.argv[1:] and not stale():
    sys.exit(0)
fetch(URL, CSV, CSV_SHA256)
# The MIT license requires its notice to travel with the data; build.sh bundles it next to the database.
fetch(LICENSE_URL, LICENSE, LICENSE_SHA256)

# Built beside the database and swapped in at the end: a run that stops half way leaves the old one, never a
# partial one that a later build would take for up to date.
BUILDING = DB + ".building"
if os.path.exists(BUILDING):
    os.remove(BUILDING)
db = sqlite3.connect(BUILDING)
db.execute("""CREATE TABLE ecdict (
    word TEXT PRIMARY KEY COLLATE NOCASE,
    translation TEXT, tag TEXT, collins INTEGER, oxford INTEGER, exchange TEXT,
    curated INTEGER NOT NULL DEFAULT 0  -- 1: Dict wrote this gloss (a fix or an addition), so it stands on its own
) WITHOUT ROWID""")
csv.field_size_limit(10_000_000)
with open(CSV, newline="", encoding="utf-8") as f:
    # Parts of speech are separated by a literal "\n"; one entry ("a") has "\r\n".
    rows = [(r["word"], r["translation"].replace("\\r\\n", "\\n"), r["tag"], int(r["collins"] or 0), int(r["oxford"] or 0),
             r["exchange"]) for r in csv.DictReader(f) if r["translation"].strip()]
db.executemany("INSERT OR IGNORE INTO ecdict VALUES (?,?,?,?,?,?,0)", rows)
for word, translation in entries(FIXES, range(2, 3)):
    if db.execute("UPDATE ecdict SET translation = ?, curated = 1 WHERE word = ?", (translation, word)).rowcount != 1:
        sys.exit(f"{FIXES}: {word!r} is not in ECDICT")
additions = list(entries(ADDITIONS, range(2, 4)))
added = {word.lower() for word, *_ in additions}
for word, translation, exchange in additions:
    if db.execute("INSERT OR IGNORE INTO ecdict VALUES (?,?,'',0,0,?,1)", (word, translation, exchange)).rowcount != 1:
        print(f"note: ECDICT now has {word!r}; its entry is kept", file=sys.stderr)
    for form, kinds in (forms_of(word, exchange, ADDITIONS) if exchange else {}).items():
        # A form that is also an added word of its own ("doxxing") is that word: the list must say which.
        if form.lower() in added:
            sys.exit(f"{ADDITIONS}: {word!r} lists {form!r}, which has its own line; drop one")
        named = "和".join(FORMS[kind] for kind in kinds)
        db.execute("INSERT OR IGNORE INTO ecdict VALUES (?,?,'',0,0,?,0)",
                   (form, f"{word}的{named}", f"0:{word}/1:{''.join(kinds)}"))
db.commit()
count = db.execute("SELECT count(*) FROM ecdict").fetchone()[0]
db.execute("VACUUM")
db.close()
os.replace(BUILDING, DB)
print(f"✓ {DB}: {count} entries, {os.path.getsize(DB) // 1_000_000} MB")
