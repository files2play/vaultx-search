import os, time, html, hashlib, secrets, logging
from urllib.parse import urlparse
import httpx
import vx_database as store
import vx_crawler as crawler

TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "").strip()
ADMIN = os.getenv("ADMIN_CHAT_ID", "").strip()
SECRET = hashlib.sha256(("hook" + TOKEN).encode()).hexdigest()
live_search = None

with store.db() as c:
    c.executescript("""
    CREATE TABLE IF NOT EXISTS users(chat_id INTEGER PRIMARY KEY, code TEXT, expires REAL, wiped REAL DEFAULT 0);
    CREATE TABLE IF NOT EXISTS devices(token TEXT PRIMARY KEY, chat_id INTEGER);
    CREATE TABLE IF NOT EXISTS events(chat_id INTEGER, id TEXT, kind TEXT, v TEXT, t REAL, PRIMARY KEY(chat_id,id));
    CREATE TABLE IF NOT EXISTS favs(chat_id INTEGER, domain TEXT, PRIMARY KEY(chat_id,domain));
    """)

def digest(token):
    return hashlib.sha256(token.encode()).hexdigest()

def domain_of(text):
    host = urlparse(text if "://" in text else "https://" + text).hostname or ""
    host = host.lower().removeprefix("www.")
    return host if "." in host else ""

def new_code(chat):
    with store.db() as c:
        while True:
            code = f"{secrets.randbelow(1000000):06d}"
            if not c.execute("SELECT 1 FROM users WHERE code=? AND expires>?", (code, time.time())).fetchone():
                break
        c.execute("""INSERT INTO users(chat_id,code,expires) VALUES(?,?,?)
          ON CONFLICT(chat_id) DO UPDATE SET code=excluded.code, expires=excluded.expires""",
          (chat, code, time.time() + 600))
    return code

def pair(code):
    with store.db() as c:
        row = c.execute("SELECT chat_id FROM users WHERE code=? AND expires>?", (code, time.time())).fetchone()
        if not row:
            return None
        token = secrets.token_urlsafe(32)
        c.execute("UPDATE users SET code=NULL WHERE chat_id=?", (row[0],))
        c.execute("INSERT INTO devices VALUES(?,?)", (digest(token), row[0]))
    return token

def sync(token, events):
    with store.db() as c:
        row = c.execute("""SELECT u.chat_id, u.wiped FROM devices d JOIN users u USING(chat_id)
          WHERE d.token=?""", (digest(token),)).fetchone()
        if not row:
            return None
        chat, wiped = row
        for e in events[:100]:
            try:
                eid, kind, value, t = str(e["id"])[:40], e["kind"], str(e["v"])[:2000], e["t"] / 1000
            except (KeyError, TypeError):
                continue
            if t <= wiped:
                continue
            if kind == "f" and domain_of(value):
                c.execute("INSERT OR IGNORE INTO favs VALUES(?,?)", (chat, domain_of(value)))
            elif kind in ("s", "c"):
                c.execute("INSERT OR IGNORE INTO events VALUES(?,?,?,?,?)", (chat, eid, kind, value, t))
        return [r[0] for r in c.execute("SELECT domain FROM favs WHERE chat_id=?", (chat,))]

def api(method, **data):
    try:
        return httpx.post(f"https://api.telegram.org/bot{TOKEN}/{method}", json=data, timeout=40).json()
    except Exception as e:
        logging.warning("telegram %s failed: %s", method, type(e).__name__)
        return {}

def send(chat, lines):
    out = ""
    for line in lines:
        if len(out) + len(line) > 3900:
            break
        out += line + "\n"
    api("sendMessage", chat_id=chat, text=out, parse_mode="HTML", link_preview_options={"is_disabled": True})

def reply(chat, cmd, args):
    esc = html.escape
    arg = " ".join(args)
    if cmd == "/ping":
        return ["pong. Findoraa is alive."]
    if cmd == "/start":
        return ["<b>Findoraa Sync</b>", f"Your code: <code>{new_code(chat)}</code>",
                "Tap Sync ID on the website and enter it within 10 minutes.", f"Chat ID: <code>{chat}</code>", "",
                "/history /fav /myfavs /delfav /search /wipe /ping"]
    if cmd == "/history":
        with store.db() as c:
            seen = c.execute("SELECT v,t FROM events WHERE chat_id=? AND kind='s' ORDER BY t DESC LIMIT 15", (chat,)).fetchall()
            top = c.execute("SELECT v,count(*) FROM events WHERE chat_id=? AND kind='c' GROUP BY v ORDER BY 2 DESC LIMIT 5", (chat,)).fetchall()
        if not seen and not top:
            return ["No synced history yet."]
        return (["<b>Recent searches</b>"] + [f"• {esc(v[:100])}  <i>{time.strftime('%d %b %H:%M', time.gmtime(t))} UTC</i>" for v, t in seen]
                + ["", "<b>Top clicked links</b>"] + [f"{n}× {esc(v[:200])}" for v, n in top])
    if cmd == "/fav":
        host = domain_of(arg)
        url = arg if "://" in arg else "https://" + arg
        if not host or not crawler.safe(url):
            return ["Usage: /fav https://example.com"]
        with store.db() as c:
            c.execute("INSERT OR IGNORE INTO users(chat_id) VALUES(?)", (chat,))
            c.execute("INSERT OR IGNORE INTO favs VALUES(?,?)", (chat, host))
        crawler.submit(url)
        return [f"★ {esc(host)} saved. Indexing is queued."]
    if cmd == "/myfavs":
        with store.db() as c:
            rows = c.execute("SELECT domain FROM favs WHERE chat_id=? ORDER BY domain", (chat,)).fetchall()
        return ["<b>Favorite sites</b>"] + [f"★ {esc(r[0])}\n<code>/delfav {esc(r[0])}</code>" for r in rows] if rows else ["No favorites yet. Add one with /fav."]
    if cmd == "/delfav":
        with store.db() as c:
            n = c.execute("DELETE FROM favs WHERE chat_id=? AND domain=?", (chat, domain_of(arg))).rowcount
        return ["Removed." if n else "That domain is not in your list."]
    if cmd == "/wipe":
        with store.db() as c:
            c.execute("PRAGMA secure_delete=ON")
            c.execute("DELETE FROM events WHERE chat_id=?", (chat,))
            c.execute("UPDATE users SET wiped=? WHERE chat_id=?", (time.time(), chat))
        return ["Your synced history was deleted."]
    if cmd == "/search":
        if not arg:
            return ["Usage: /search your words"]
        store.log_search(arg[:200])
        hits, _ = store.search(arg[:200])
        hits = hits[:5]
        return [f"• <a href=\"{esc(h['url'])}\">{esc(h['title'][:120] or h['url'][:120])}</a>" for h in hits] or ["No results in Vault yet. Add sites with /fav or /crawl."]
    if cmd in ("/crawl", "/stats"):
        if str(chat) != ADMIN:
            return ["This command is for the owner only."]
        if cmd == "/crawl":
            if not args or not crawler.safe(args[0]):
                return ["Usage: /crawl https://example.com [1-3]"]
            depth = int(args[1]) if len(args) > 1 and args[1] in ("1", "2", "3") else 1
            crawler.submit(args[0], depth, force=True)
            return [f"Crawl queued at depth {depth}."]
        s = store.stats()
        with store.db() as c:
            users = c.execute("SELECT count(DISTINCT chat_id) FROM devices").fetchone()[0]
        return ["<b>Findoraa stats</b>", f"Pages: {s['pages']}", f"Paired users: {users}", f"Searches: {s['searches']}", f"Database: {s['mb']} MB"]
    return ["Commands: /start /history /fav /myfavs /delfav /search /wipe /ping"]

def handle(update):
    msg = update.get("message") or {}
    text, chat = msg.get("text", ""), msg.get("chat", {})
    if chat.get("type") != "private" or not text.startswith("/"):
        return
    cmd, *args = text.split()
    try:
        send(chat["id"], reply(chat["id"], cmd.split("@")[0].lower(), args))
    except Exception:
        logging.exception("bot command failed")
        send(chat["id"], ["Something went wrong. Please try again."])

def start():
    if not TOKEN:
        return
    koyeb = os.getenv("KOYEB_PUBLIC_DOMAIN")
    base = os.getenv("WEBHOOK_URL") or os.getenv("RENDER_EXTERNAL_URL") or (koyeb and "https://" + koyeb)
    if base:
        for attempt in range(6):
            r = api("setWebhook", url=base.strip().rstrip("/") + "/api/telegram/webhook",
                    secret_token=SECRET, allowed_updates=["message"])
            if r.get("ok"):
                logging.warning("telegram webhook registered")
                break
            logging.warning("setWebhook failed: %s", r.get("description", "no response"))
            time.sleep(5 * (attempt + 1))
    elif os.getenv("TELEGRAM_POLLING") == "1":
        api("deleteWebhook")
        offset = 0
        while True:
            updates = api("getUpdates", offset=offset, timeout=30).get("result")
            if updates is None:
                time.sleep(5)
            for u in updates or []:
                offset = u["update_id"] + 1
                handle(u)
