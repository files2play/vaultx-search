import os, re, math, time, sqlite3, difflib
from contextlib import contextmanager
from urllib.parse import urlparse

PATH = os.getenv("DB_PATH", "vx_vault.db")

@contextmanager
def db():
    c = sqlite3.connect(PATH, timeout=30)
    c.row_factory = sqlite3.Row
    try:
        with c:
            yield c
    finally:
        c.close()

def init():
    with db() as c:
        c.executescript("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS pages(id INTEGER PRIMARY KEY, url TEXT UNIQUE, domain TEXT,
          title TEXT, body TEXT, clicks INTEGER DEFAULT 0, added REAL, visited REAL);
        CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(title, body, content='pages',
          content_rowid='id', tokenize="unicode61 categories 'L* M* N* Co'");
        CREATE VIRTUAL TABLE IF NOT EXISTS vocab USING fts5vocab(fts, 'row');
        CREATE TRIGGER IF NOT EXISTS p_ai AFTER INSERT ON pages BEGIN
          INSERT INTO fts(rowid,title,body) VALUES(new.id,new.title,new.body); END;
        CREATE TRIGGER IF NOT EXISTS p_ad AFTER DELETE ON pages BEGIN
          INSERT INTO fts(fts,rowid,title,body) VALUES('delete',old.id,old.title,old.body); END;
        CREATE TRIGGER IF NOT EXISTS p_au AFTER UPDATE OF title,body ON pages BEGIN
          INSERT INTO fts(fts,rowid,title,body) VALUES('delete',old.id,old.title,old.body);
          INSERT INTO fts(rowid,title,body) VALUES(new.id,new.title,new.body); END;
        CREATE TABLE IF NOT EXISTS images(page_id INTEGER, src TEXT, alt TEXT, UNIQUE(page_id,src));
        CREATE TABLE IF NOT EXISTS searches(q TEXT PRIMARY KEY, n INTEGER);
        """)

def save(url, title, body, images):
    with db() as c:
        c.execute("""INSERT INTO pages(url,domain,title,body,added) VALUES(?,?,?,?,?)
          ON CONFLICT(url) DO UPDATE SET title=excluded.title, body=excluded.body""",
          (url, urlparse(url).netloc, title, body, time.time()))
        pid = c.execute("SELECT id FROM pages WHERE url=?", (url,)).fetchone()[0]
        c.execute("DELETE FROM images WHERE page_id=?", (pid,))
        c.executemany("INSERT OR IGNORE INTO images VALUES(?,?,?)", [(pid, s, a) for s, a in images])

def terms(q):
    return [t for t in re.split(r"[^\w\u0900-\u097F]+|_", q.lower()) if t][:8]

def correct(c, words):
    out = []
    for w in words:
        hit = c.execute("SELECT 1 FROM vocab WHERE term>=? AND term<? LIMIT 1", (w, w + "\uffff")).fetchone()
        if not hit and len(w) > 2:
            near = [r[0] for r in c.execute(
                "SELECT term FROM vocab WHERE term>=? AND term<? AND length(term) BETWEEN ? AND ? LIMIT 3000",
                (w[0], w[0] + "\uffff", len(w) - 2, len(w) + 2))]
            w = (difflib.get_close_matches(w, near, 1, 0.7) or [w])[0]
        out.append(w)
    return out

def query(c, words):
    for joiner in (" AND ", " OR "):
        match = joiner.join(f'"{w}"*' for w in words)
        rows = c.execute("""SELECT p.url, p.title, substr(p.body,1,20000) AS body, p.clicks, fts.rank AS rank,
          snippet(fts,1,char(1),char(2),' … ',32) AS snippet
          FROM fts JOIN pages p ON p.id=fts.rowid
          WHERE fts MATCH ? AND fts.rank MATCH 'bm25(5.0,1.0)' ORDER BY fts.rank LIMIT 30""", (match,)).fetchall()
        if rows:
            return rows
    return []

def search(q):
    words = terms(q)
    if not words:
        return [], None
    with db() as c:
        fixed, rows = words, query(c, words)
        if not rows:
            fixed = correct(c, words)
            rows = query(c, fixed) if fixed != words else []
    res = [dict(r) for r in rows]
    res.sort(key=lambda r: -r["rank"] * (1 + 0.2 * math.log1p(r["clicks"])), reverse=True)
    return res[:20], " ".join(fixed) if fixed != words else None

def images(q):
    words = terms(q)
    if not words:
        return []
    where = " AND ".join(["(i.alt || ' ' || p.title) LIKE ?"] * len(words))
    with db() as c:
        return [dict(r) for r in c.execute(
            f"SELECT i.src, i.alt, p.url FROM images i JOIN pages p ON p.id=i.page_id WHERE {where} LIMIT 60",
            [f"%{w}%" for w in words])]

def log_search(q):
    with db() as c:
        c.execute("INSERT INTO searches VALUES(?,1) ON CONFLICT(q) DO UPDATE SET n=n+1", (q.lower(),))

def click(url):
    with db() as c:
        return c.execute("UPDATE pages SET clicks=clicks+1, visited=? WHERE url=?", (time.time(), url)).rowcount

def stats():
    with db() as c:
        one = lambda s: c.execute(s).fetchone()[0]
        out = {"pages": one("SELECT count(*) FROM pages"),
               "searches": one("SELECT coalesce(sum(n),0) FROM searches"),
               "top": [list(r) for r in c.execute("SELECT q,n FROM searches ORDER BY n DESC LIMIT 10")],
               "domains": [list(r) for r in c.execute("SELECT domain,count(*) FROM pages GROUP BY domain ORDER BY 2 DESC")]}
    out["mb"] = round(sum(os.path.getsize(p) for p in (PATH, PATH + "-wal") if os.path.exists(p)) / 1048576, 2)
    return out

def urls(domain):
    with db() as c:
        return [r[0] for r in c.execute("SELECT url FROM pages WHERE domain=?", (domain,))]

def purge(where, args):
    with db() as c:
        c.execute(f"DELETE FROM images WHERE page_id IN (SELECT id FROM pages WHERE {where})", args)
        n = c.execute(f"DELETE FROM pages WHERE {where}", args).rowcount
    with db() as c:
        c.execute("VACUUM")
    return n
