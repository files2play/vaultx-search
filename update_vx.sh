#!/usr/bin/env bash
set -e
cd "${1:-$HOME/vaultx_engine}"
[ -f vx_main.py ] && [ -f templates/vx_index.html ] || { echo "VaultX project not found here. Nothing changed."; exit 1; }
BK="$HOME/vaultx_backup_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BK" && cp -r . "$BK/"
echo "Backup: $BK"
grep -qx httpx requirements.txt || printf '\nhttpx\n' >> requirements.txt

cat > vx_telegram.py <<'EOF'
import os, time, html, hashlib, secrets, logging
from urllib.parse import urlparse
import httpx
import vx_database as store
import vx_crawler as crawler

TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "")
ADMIN = os.getenv("ADMIN_CHAT_ID", "")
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
    if cmd == "/start":
        return ["<b>VaultX Sync</b>", f"Your code: <code>{new_code(chat)}</code>",
                "Tap Sync ID on the website and enter it within 10 minutes.", f"Chat ID: <code>{chat}</code>", "",
                "/history /fav /myfavs /delfav /search /wipe"]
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
        if len(hits) < 3:
            hits += live_search(arg)[0][:5]
        return [f"• <a href=\"{esc(h['url'])}\">{esc(h['title'][:120] or h['url'][:120])}</a>" for h in hits] or ["No results."]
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
        return ["<b>VaultX stats</b>", f"Pages: {s['pages']}", f"Paired users: {users}", f"Searches: {s['searches']}", f"Database: {s['mb']} MB"]
    return ["Commands: /start /history /fav /myfavs /delfav /search /wipe"]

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
        api("setWebhook", url=base.rstrip("/") + "/telegram", secret_token=SECRET, allowed_updates=["message"])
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
EOF

cat > vx_main.py <<'EOF'
import os, hmac, time, logging, threading, importlib.util
from collections import deque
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

def live_search(q):
    try:
        from ddgs import DDGS
        hits = DDGS().text(q, max_results=10)
        out = [{"url": h["href"], "title": h["title"], "snippet": h["body"]} for h in hits]
        for i, r in enumerate(out):
            recent_live.append(r["url"])
            if i < 3:
                crawler.submit(r["url"])
        return out, None
    except Exception as e:
        logging.warning("live search: %s", e)
        return [], "Live search is unavailable right now. Try again shortly."

bot.live_search = live_search
threading.Thread(target=bot.start, daemon=True).start()

@app.get("/")
def home():
    return FileResponse(BASE / "templates" / "vx_index.html")

@app.get("/admin")
def admin_page():
    return FileResponse(BASE / "templates" / "vx_admin.html")

@app.get("/api/search")
def search(q: str = "", mode: str = "vault"):
    q = q.strip()[:200]
    if not q:
        return {"results": [], "live": [], "cards": []}
    store.log_search(q)
    results, fixed = store.search(q) if mode == "vault" else ([], None)
    cards = []
    for p in PLUGINS:
        try:
            card = p.handle(q, results) if hasattr(p, "handle") else None
            if card:
                cards.append(card)
        except Exception:
            logging.exception("plugin error")
    live, error = [], None
    is_math = any(c["title"] == "Calculator" for c in cards)
    if mode == "live" or (len(results) < 3 and not is_math):
        live, error = live_search(q)
        have = {r["url"] for r in results}
        live = [r for r in live if r["url"] not in have]
    for r in results:
        r.pop("body", None)
    return {"results": results, "live": live, "cards": cards, "corrected": fixed, "error": error}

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
EOF

cat > templates/vx_index.html <<'EOF'
<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>VaultX</title>
<link href="https://fonts.googleapis.com/css2?family=Sora:wght@400;600&display=swap" rel="stylesheet">
<style>
:root{--bg:#f7f9fa;--fg:#112326;--mut:#647a7e;--box:#fff;--line:#dde6e7;--ac:#007c70;--hl:#ffe68a}
@media(prefers-color-scheme:dark){:root{--bg:#0c1416;--fg:#e6eeee;--mut:#8aa0a2;--box:#142023;--line:#25373a;--ac:#52d6c1;--hl:#665708;color-scheme:dark}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;font:15px/1.6 Sora,system-ui,sans-serif;background:var(--bg);color:var(--fg)}
button,input{font:inherit;color:inherit}button{cursor:pointer;background:none;border:1px solid var(--line);border-radius:99px;padding:6px 14px}
:focus-visible{outline:2px solid var(--ac);outline-offset:2px}
header{display:flex;justify-content:flex-end;padding:14px}
main{max-width:700px;margin:auto;padding:0 16px 60px}
h1{font-size:clamp(2.6rem,11vw,4rem);letter-spacing:-.05em;text-align:center;margin:18vh 0 20px;transition:.2s}
.on h1{font-size:1.6rem;margin:0 0 12px}
form{display:flex;background:var(--box);border:1px solid var(--line);border-radius:99px;padding:6px 6px 6px 20px;box-shadow:0 8px 30px #0001}
form:focus-within{border-color:var(--ac)}
#q{flex:1;min-width:0;border:0;background:none;outline:0}
form button{background:var(--ac);color:var(--bg);border:0}
nav{display:flex;gap:4px;justify-content:center;align-items:center;margin:14px 0}
nav button{border:0;color:var(--mut)}nav button[aria-pressed=true]{color:var(--fg);background:var(--line)}
#live{margin-left:10px;border:1px solid var(--line)}#live[aria-pressed=true]{background:var(--ac);color:var(--bg)}
article,.card{background:var(--box);border:1px solid var(--line);border-radius:16px;padding:14px 16px;margin:10px 0;overflow-wrap:anywhere}
.card{border-color:var(--ac)}
.src{display:flex;gap:8px;align-items:center;color:var(--mut);font-size:12px}.src img{width:16px;height:16px}
.src b{border:1px solid var(--line);border-radius:6px;padding:0 6px;font-weight:400}
a{color:var(--ac);text-decoration:none}.hit{display:block;font-weight:600;margin:6px 0}
mark{background:var(--hl);color:inherit}p{margin:0}
#grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:10px}
#grid img{width:100%;aspect-ratio:4/3;object-fit:cover;border-radius:12px}
#msg{text-align:center;color:var(--mut)}
#load{width:24px;height:24px;margin:20px auto;border:3px solid var(--line);border-top-color:var(--ac);border-radius:50%;animation:s .7s linear infinite}
@keyframes s{to{transform:rotate(360deg)}}
dialog{background:var(--box);color:var(--fg);border:1px solid var(--line);border-radius:18px;max-width:320px;text-align:center}
dialog input{width:100%;text-align:center;font-size:1.6rem;letter-spacing:.3em;background:var(--bg);border:1px solid var(--line);border-radius:12px;margin:12px 0}
</style></head><body>
<header><button id="sync">Sync ID</button></header>
<main><h1>VaultX</h1>
<form id="f"><input id="q" placeholder="Search anything  ( / )" autocomplete="off" enterkeyhint="search" aria-label="Search" required><button>Search</button></form>
<nav><button id="all" aria-pressed="true">All</button><button id="img" aria-pressed="false">Images</button><button id="live" aria-pressed="false">Live Web</button></nav>
<div id="load" hidden></div><div id="msg" role="status"></div><div id="out"></div><div id="grid"></div></main>
<dialog id="dlg"><b>Link with Telegram</b><p id="state"></p>
<input id="code" inputmode="numeric" maxlength="6" placeholder="000000" aria-label="6-digit pairing code">
<button id="link">Link browser</button> <button id="unlink">Disconnect</button> <button id="close">Close</button></dialog>
<script>
const $=id=>document.getElementById(id);
const get=(k,d)=>{try{return JSON.parse(localStorage.getItem(k))??d}catch{return d}};
const put=(k,v)=>{try{localStorage.setItem(k,JSON.stringify(v))}catch{}};
const esc=s=>String(s??'').replace(/[&<>"']/g,c=>'&#'+c.charCodeAt(0)+';');
const web=u=>/^https?:\/\//i.test(u)?esc(u):'#';
const host=u=>{try{return new URL(u).hostname.replace(/^www\./,'')}catch{return ''}};
let tab='all',seq=0,busy=false;

const dbp=new Promise((ok,no)=>{const r=indexedDB.open('vaultx',1);r.onupgradeneeded=()=>r.result.createObjectStore('q',{keyPath:'id'});r.onsuccess=()=>ok(r.result);r.onerror=()=>no(r.error)});
async function idb(mode,fn){const db=await dbp;return new Promise((ok,no)=>{const t=db.transaction('q',mode),r=fn(t.objectStore('q'));t.oncomplete=()=>ok(r&&r.result);t.onerror=t.onabort=()=>no(t.error)})}
async function record(kind,v){
  try{await idb('readwrite',s=>s.put({id:Date.now().toString(36)+Math.random().toString(36).slice(2),kind,v,t:Date.now(),s:0}))}catch{}
  flush();
}
async function flush(){
  const token=get('token');
  if(!token||busy||!navigator.onLine)return;
  busy=true;
  try{
    let more=true;
    while(more){
      const todo=(await idb('readonly',s=>s.getAll())).filter(e=>!e.s);
      const batch=todo.slice(0,100);
      const r=await fetch('/api/sync',{method:'POST',keepalive:batch.length<20,headers:{'Content-Type':'application/json','X-Sync-Token':token},body:JSON.stringify({events:batch})});
      if(r.status===401){put('token',null);put('favs',[]);break}
      if(!r.ok)break;
      put('favs',(await r.json()).favs);
      await idb('readwrite',s=>{batch.forEach(e=>s.put({...e,s:1}))});
      more=todo.length>100;
    }
  }catch{}
  busy=false;
}

const fav=u=>get('favs',[]).some(d=>host(u)===d||host(u).endsWith('.'+d));
const boost=a=>a.sort((x,y)=>fav(y.url)-fav(x.url));
function item(r,from){
  const h=host(r.url),s=esc(r.snippet).replace(/\x01/g,'<mark>').replace(/\x02/g,'</mark>');
  return `<article><div class="src"><img loading="lazy" alt="" src="https://icons.duckduckgo.com/ip3/${esc(h)}.ico" onerror="this.remove()"><span>${esc(h)}</span><b>${fav(r.url)?'★ ':''}${from}</b></div><a class="hit" href="${web(r.url)}" data-u="${esc(r.url)}" target="_blank" rel="noopener">${esc(r.title||r.url)}</a><p>${s}</p></article>`;
}
async function run(){
  const q=$('q').value.trim();if(!q)return;
  const n=++seq,images=tab==='img';
  document.body.classList.add('on');
  $('out').innerHTML=$('grid').innerHTML=$('msg').textContent='';$('load').hidden=false;
  const stop=new AbortController(),timer=setTimeout(()=>stop.abort(),30000);
  try{
    const p=new URLSearchParams({q,mode:$('live').ariaPressed==='true'?'live':'vault'});
    const r=await fetch((images?'/api/images?':'/api/search?')+p,{signal:stop.signal});
    if(!r.ok)throw 0;
    const d=await r.json();if(n!==seq)return;
    if(images){
      $('msg').textContent=d.length?'':'No images in your vault yet.';
      $('grid').innerHTML=boost(d).map(i=>`<a href="${web(i.url)}" target="_blank" rel="noopener"><img loading="lazy" referrerpolicy="no-referrer" src="${web(i.src)}" alt="${esc(i.alt)}" onerror="this.parentNode.remove()"></a>`).join('');
    }else{
      $('out').innerHTML=d.cards.map(c=>`<div class="card"><b>${esc(c.title)}</b><p>${esc(c.text)}</p>${c.url?`<a href="${web(c.url)}" target="_blank" rel="noopener">${esc(host(c.url))}</a>`:''}</div>`).join('')+boost(d.results).map(x=>item(x,'Vault')).join('')+boost(d.live).map(x=>item(x,'Web')).join('');
      $('msg').textContent=d.error||(!$('out').innerHTML?'No results. Try other words or turn on Live Web.':d.corrected?`Showing matches for “${d.corrected}”`:'');
    }
  }catch{if(n===seq)$('msg').textContent='Search failed. Check your connection and try again.'}
  finally{clearTimeout(timer);if(n===seq)$('load').hidden=true}
}
$('f').onsubmit=e=>{e.preventDefault();const q=$('q').value.trim();if(q){record('s',q);run()}};
for(const id of ['all','img'])$(id).onclick=()=>{tab=id;$('all').ariaPressed=id==='all';$('img').ariaPressed=id==='img';$('all').setAttribute('aria-pressed',id==='all');$('img').setAttribute('aria-pressed',id==='img');run()};
$('live').onclick=e=>{const b=e.target;const on=b.getAttribute('aria-pressed')!=='true';b.setAttribute('aria-pressed',on);b.ariaPressed=String(on);run()};
$('out').onclick=$('out').onauxclick=e=>{const a=e.target.closest('a.hit');if(a){navigator.sendBeacon('/api/click',a.dataset.u);record('c',a.dataset.u)}};
document.onkeydown=e=>{if(e.key==='/'&&!/INPUT|TEXTAREA/.test(document.activeElement.tagName)){e.preventDefault();$('q').focus()}};
const state=t=>$('state').textContent=t||(get('token')?'This browser is linked.':'Send /start to your VaultX bot, then enter the code.');
$('sync').onclick=()=>{state();$('dlg').showModal()};
$('close').onclick=()=>$('dlg').close();
$('unlink').onclick=()=>{put('token',null);put('favs',[]);state()};
$('link').onclick=async()=>{
  try{
    const r=await fetch('/api/pair',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({code:$('code').value.trim()})});
    const d=await r.json();
    if(!r.ok)return state(d.detail);
    put('token',d.token);$('code').value='';
    await idb('readwrite',s=>{const g=s.getAll();g.onsuccess=()=>g.result.forEach(e=>s.put({...e,s:0}))});
    for(const site of get('fav',[]))await record('f',site);
    put('fav',[]);state();flush();
  }catch{state('Could not connect. Try again.')}
};
addEventListener('online',flush);
document.addEventListener('visibilitychange',flush);
setInterval(flush,60000);flush();
</script></body></html>
EOF

echo "Updated. Now run: git add . && git commit -m 'VaultX sync bot' && git push"
