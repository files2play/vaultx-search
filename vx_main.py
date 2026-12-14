import os, hmac, time, logging, threading, importlib.util
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import unquote
from fastapi import FastAPI, Body, Header, HTTPException, Depends, BackgroundTasks
from fastapi.responses import FileResponse
import vx_database as store
import vx_crawler as crawler

BASE = Path(__file__).parent
store.init()
import vx_telegram as bot
app = FastAPI(docs_url=None, redoc_url=None)
recent_live = deque(maxlen=500)
attempts = deque(maxlen=20)

def load_plugins():
    found = []
    for f in sorted((BASE / "plugins").glob("*.py")):
        try:
            spec = importlib.util.spec_from_file_location(f.stem, f)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            if hasattr(mod, "register"):
                mod.register(app)
            found.append(mod)
        except Exception:
            logging.exception("plugin %s failed", f.name)
    return found

PLUGINS = load_plugins()

web_pool = ThreadPoolExecutor(max_workers=4)

def ddg(q):
    from ddgs import DDGS
    return DDGS(timeout=4).text(q, max_results=10)

def live_search(q):
    try:
        hits = web_pool.submit(ddg, q).result(timeout=4)
        out = [{"url": h["href"], "title": h["title"], "snippet": h["body"]} for h in hits]
    except Exception as e:
        logging.warning("live search: %s", type(e).__name__)
        return [], "Live Web did not answer within 4 seconds or is unavailable. Try again."
    for i, r in enumerate(out):
        recent_live.append(r["url"])
        if i < 3:
            crawler.submit(r["url"])
    return out, None

bot.live_search = live_search
threading.Thread(target=bot.start, daemon=True).start()

@app.get("/")
def home():
    return FileResponse(BASE / "templates" / "vx_index.html")

@app.get("/admin")
def admin_page():
    return FileResponse(BASE / "templates" / "vx_admin.html")

@app.get("/api/search")
def search(tasks: BackgroundTasks, q: str = "", mode: str = "vault"):
    start = time.perf_counter()
    q = q.strip()[:200]
    results, live, cards, fixed, error = [], [], [], None, None
    if q:
        tasks.add_task(store.log_search, q)
        if mode == "live":
            live, error = live_search(q)
        else:
            results, fixed = store.search(q)
        for p in PLUGINS:
            try:
                card = p.handle(q, results) if hasattr(p, "handle") else None
                if card:
                    cards.append(card)
            except Exception:
                logging.exception("plugin error")
        for r in results:
            r.pop("body", None)
    ms = round((time.perf_counter() - start) * 1000, 1)
    return {"results": results, "live": live, "cards": cards, "corrected": fixed, "error": error, "ms": ms}

@app.get("/api/images")
def images(q: str = ""):
    return store.images(q[:200])

@app.post("/api/click")
def click(data: bytes = Body(...)):
    url = data.decode("utf-8", "ignore")[:2000]
    if not store.click(url) and url in recent_live:
        crawler.submit(url, click=True)
    return {"ok": True}

@app.post("/api/pair")
def pair(code: str = Body(..., embed=True)):
    now = time.time()
    if len(attempts) == 20 and now - attempts[0] < 60:
        raise HTTPException(429, "Too many attempts. Wait a minute.")
    attempts.append(now)
    token = bot.pair(code)
    if not token:
        raise HTTPException(400, "Code is wrong or expired. Send /start again.")
    return {"token": token}

@app.post("/api/sync")
def sync(events: list = Body(..., embed=True), x_sync_token: str = Header("")):
    favs = bot.sync(x_sync_token, events)
    if favs is None:
        raise HTTPException(401, "Not paired")
    return {"favs": favs}

@app.post("/api/telegram/webhook")
@app.post("/telegram")
def telegram(tasks: BackgroundTasks, update: dict = Body(...), x_telegram_bot_api_secret_token: str = Header("")):
    if not bot.TOKEN or not hmac.compare_digest(x_telegram_bot_api_secret_token.encode(), bot.SECRET.encode()):
        raise HTTPException(403)
    tasks.add_task(bot.handle, update)
    return {"ok": True}

def admin(x_admin_key: str = Header("")):
    password = os.getenv("ADMIN_PASSWORD", "")
    if not password or not hmac.compare_digest(unquote(x_admin_key).encode(), password.encode()):
        time.sleep(1)
        raise HTTPException(401, "Wrong password, or ADMIN_PASSWORD is not set")

@app.get("/api/admin/stats", dependencies=[Depends(admin)])
def stats():
    return {**store.stats(), "queued": len(crawler.pending)}

@app.post("/api/admin/crawl", dependencies=[Depends(admin)])
def crawl(url: str = Body(...), depth: int = Body(1)):
    if not crawler.safe(url):
        raise HTTPException(400, "Enter a public http(s) URL")
    crawler.submit(url, max(1, min(depth, 3)), force=True)
    return {"message": "Crawl queued"}

@app.post("/api/admin/domain", dependencies=[Depends(admin)])
def domain(name: str = Body(...), action: str = Body(...)):
    if action == "delete":
        return {"message": f"Deleted {store.purge('domain=?', (name,))} pages"}
    found = store.urls(name)[:crawler.MAX_PAGES]
    for url in found:
        crawler.submit(url, force=True)
    return {"message": f"Refreshing {len(found)} pages"}

@app.post("/api/admin/gc", dependencies=[Depends(admin)])
def gc():
    n = store.purge("clicks=0 AND added<?", (time.time() - 90 * 86400,))
    return {"message": f"Purged {n} old unvisited pages"}
