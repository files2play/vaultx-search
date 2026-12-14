#!/usr/bin/env bash
set -e
cd "${1:-$HOME/vaultx_engine}"
[ -f vx_telegram.py ] || { echo "Run update_vx.sh first. Nothing changed."; exit 1; }
if grep -q "api/telegram/webhook" vx_main.py; then echo "Already updated. Nothing changed."; exit 0; fi
command -v python >/dev/null || pkg install -y python
BK="$HOME/vaultx_backup_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BK" && cp -r . "$BK/"
echo "Backup: $BK"

cat > "$BK/patch.py" <<'EOF'
from pathlib import Path
files = {}

def read(name):
    return files.setdefault(name, Path(name).read_text(encoding="utf-8"))

def swap(name, old, new):
    text = read(name)
    if old not in text:
        raise SystemExit(f"{name} differs from the expected version near: {old[:50]!r}. No files changed.")
    files[name] = text.replace(old, new)

def block(name, start, end, new):
    text = read(name)
    if start not in text or end not in text:
        raise SystemExit(f"{name}: section {start!r} not found. No files changed.")
    a = text.index(start)
    files[name] = text[:a] + new + text[text.index(end, a):]

block("vx_database.py", "def search(q):", "def images(q):", '''def query(c, words):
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

''')
swap("vx_database.py", '''"SELECT term FROM vocab WHERE length(term) BETWEEN ? AND ? ORDER BY doc DESC LIMIT 20000",
                (len(w) - 2, len(w) + 2))]''', '''"SELECT term FROM vocab WHERE term>=? AND term<? AND length(term) BETWEEN ? AND ? LIMIT 3000",
                (w[0], w[0] + "\\uffff", len(w) - 2, len(w) + 2))]''')

swap("vx_main.py", "from collections import deque\n", "from collections import deque\nfrom concurrent.futures import ThreadPoolExecutor\n")
block("vx_main.py", "def live_search(q):", "bot.live_search = live_search", '''web_pool = ThreadPoolExecutor(max_workers=4)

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

''')
block("vx_main.py", '@app.get("/api/search")', '@app.get("/api/images")', '''@app.get("/api/search")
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

''')
swap("vx_main.py", '@app.post("/telegram")', '@app.post("/api/telegram/webhook")\n@app.post("/telegram")')

t = "vx_telegram.py"
swap(t, 'os.getenv("TELEGRAM_BOT_TOKEN", "")', 'os.getenv("TELEGRAM_BOT_TOKEN", "").strip()')
swap(t, 'os.getenv("ADMIN_CHAT_ID", "")', 'os.getenv("ADMIN_CHAT_ID", "").strip()')
swap(t, '        api("setWebhook", url=base.rstrip("/") + "/telegram", secret_token=SECRET, allowed_updates=["message"])\n',
'''        for attempt in range(6):
            r = api("setWebhook", url=base.strip().rstrip("/") + "/api/telegram/webhook",
                    secret_token=SECRET, allowed_updates=["message"])
            if r.get("ok"):
                logging.warning("telegram webhook registered")
                break
            logging.warning("setWebhook failed: %s", r.get("description", "no response"))
            time.sleep(5 * (attempt + 1))
''')
swap(t, '    if cmd == "/start":\n', '    if cmd == "/ping":\n        return ["pong. Findoraa is alive."]\n    if cmd == "/start":\n')
swap(t, "        if len(hits) < 3:\n            hits += live_search(arg)[0][:5]\n", "")
swap(t, '["No results."]', '["No results in Vault yet. Add sites with /fav or /crawl."]')
swap(t, "/search /wipe", "/search /wipe /ping")

for name in (t, "templates/vx_admin.html"):
    swap(name, "VaultX", "Findoraa")
swap("vx_crawler.py", "VaultXBot", "FindoraaBot")

for name, text in files.items():
    if name.endswith(".py"):
        compile(text, name, "exec")
for name, text in files.items():
    Path(name).write_text(text, encoding="utf-8")
EOF
python "$BK/patch.py"

cat > templates/vx_index.html <<'EOF'
<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Findoraa</title>
<style>
:root{--bg:#fff;--fg:#202428;--mut:#646b73;--line:#dfe3e8;--soft:#f2f4f7;--link:#1746c7;--hl:#fff0a8;--ac:#0b8577}
:root[data-theme=dark]{--bg:#17191c;--fg:#e6e8eb;--mut:#9aa1a9;--line:#3a3f46;--soft:#24272c;--link:#8fb2ff;--hl:#655713;--ac:#4ccdbb;color-scheme:dark}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;font:15px/1.55 system-ui,Roboto,sans-serif;background:var(--bg);color:var(--fg)}
button,input{font:inherit;color:inherit}button{cursor:pointer;border:1px solid transparent;background:var(--soft);border-radius:99px;padding:7px 16px}
:focus-visible{outline:2px solid var(--ac)}
#top{display:flex;justify-content:flex-end;gap:8px;padding:12px}
header,nav,main,#btns{max-width:680px;margin:auto;padding:0 16px}
h1{margin:14vh 0 24px;text-align:center;font-size:clamp(3rem,13vw,4.6rem);letter-spacing:-.05em;cursor:pointer}
h1 span{background:linear-gradient(95deg,#0b9c89,#3d6df2 55%,#9a4fe0);-webkit-background-clip:text;background-clip:text;color:transparent}
#box{position:relative;flex:1;min-width:0}
form{display:flex;align-items:center;gap:10px;border:1px solid var(--line);border-radius:26px;padding:0 8px 0 18px;height:50px;box-shadow:0 2px 10px #0001;background:var(--bg)}
form:focus-within{box-shadow:0 3px 16px #0003}
#q{flex:1;min-width:0;border:0;outline:0;background:none}
#x{background:none;padding:6px 10px}
#sug{position:absolute;z-index:5;left:0;right:0;margin:4px 0;padding:6px 0;list-style:none;background:var(--bg);border:1px solid var(--line);border-radius:18px;box-shadow:0 8px 24px #0003}
#sug li{padding:8px 18px;cursor:pointer;overflow-wrap:anywhere}#sug li:hover,#sug li.sel{background:var(--soft)}
#btns{display:flex;justify-content:center;gap:10px;margin-top:22px}
[aria-pressed=true]{border-color:var(--ac);color:var(--ac)}
.on header{display:flex;align-items:center;gap:12px;margin:0 auto}
.on h1{font-size:1.4rem;margin:0}.on #btns{display:none}
nav{display:none;gap:6px;align-items:center;border-bottom:1px solid var(--line);padding-top:10px;padding-bottom:8px}
.on nav{display:flex}#live{margin-left:auto}
#badge,#msg{color:var(--mut);font-size:13px;margin:10px 0}
article{margin:22px 0;overflow-wrap:anywhere}article p{margin:2px 0}
.src{display:flex;gap:10px;align-items:center;font-size:12px;color:var(--mut)}.src img{width:20px;height:20px;border-radius:50%}
a{color:var(--link);text-decoration:none}.hit{display:inline-block;font-size:19px;margin:4px 0}.hit:hover{text-decoration:underline}
mark{background:var(--hl);color:inherit}.card{border:1px solid var(--line);border-radius:14px;padding:12px 16px;margin:14px 0}
#grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(145px,1fr));gap:10px}
#grid img{width:100%;aspect-ratio:4/3;object-fit:cover;border-radius:10px}
dialog{background:var(--bg);color:var(--fg);border:1px solid var(--line);border-radius:18px;max-width:320px;text-align:center}
#code{width:100%;margin:12px 0;text-align:center;font-size:1.5rem;letter-spacing:.3em;background:var(--soft);border:0;border-radius:12px}
@media(max-width:520px){.on header{flex-direction:column;align-items:stretch;gap:6px}}
</style></head><body>
<div id="top"><button id="sync">Sync ID</button><button id="theme" aria-label="Switch light or dark theme">◐</button></div>
<header><h1 id="logo"><span>Findoraa</span></h1>
<div id="box"><form id="f"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><circle cx="11" cy="11" r="7"/><path d="m20 20-4-4"/></svg>
<input id="q" autocomplete="off" enterkeyhint="search" aria-label="Search"><button type="button" id="x" aria-label="Clear" hidden>✕</button></form><ul id="sug" hidden></ul></div></header>
<div id="btns"><button id="bv">Vault Search</button><button id="bl">Live Web</button></div>
<nav><button id="all" aria-pressed="true">All</button><button id="img" aria-pressed="false">Images</button><button id="live" aria-pressed="false">Live Web</button></nav>
<main><div id="badge" role="status"></div><div id="msg"></div><div id="out"></div><div id="grid"></div></main>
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
let tab='all',isLive=false,seq=0,busy=false,past=[],sel=-1;

const dbp=new Promise((ok,no)=>{const r=indexedDB.open('vaultx',1);r.onupgradeneeded=()=>r.result.createObjectStore('q',{keyPath:'id'});r.onsuccess=()=>ok(r.result);r.onerror=()=>no(r.error)});
async function idb(mode,fn){const db=await dbp;return new Promise((ok,no)=>{const t=db.transaction('q',mode),r=fn(t.objectStore('q'));t.oncomplete=()=>ok(r&&r.result);t.onerror=t.onabort=()=>no(t.error)})}
async function record(kind,v){
  if(kind==='s')past=[v,...past.filter(x=>x!==v)];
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
      const todo=(await idb('readonly',s=>s.getAll())).filter(e=>!e.s),batch=todo.slice(0,100);
      const r=await fetch('/api/sync',{method:'POST',headers:{'Content-Type':'application/json','X-Sync-Token':token},body:JSON.stringify({events:batch})});
      if(r.status===401){put('token',null);put('favs',[]);break}
      if(!r.ok)break;
      put('favs',(await r.json()).favs);
      await idb('readwrite',s=>{batch.forEach(e=>s.put({...e,s:1}))});
      more=todo.length>100;
    }
  }catch{}
  busy=false;
}
idb('readonly',s=>s.getAll()).then(a=>{past=[...new Set(a.filter(e=>e.kind==='s').sort((x,y)=>y.t-x.t).map(e=>e.v))]}).catch(()=>{});

function hide(){$('sug').hidden=true;sel=-1}
function suggest(){
  const v=$('q').value.trim().toLowerCase();$('x').hidden=!$('q').value;sel=-1;
  const list=past.filter(p=>p.toLowerCase().includes(v)&&p.toLowerCase()!==v).slice(0,6);
  $('sug').innerHTML=list.map(p=>`<li>${esc(p)}</li>`).join('');$('sug').hidden=!list.length;
}
const fav=u=>get('favs',[]).some(d=>host(u)===d||host(u).endsWith('.'+d));
const boost=a=>a.sort((x,y)=>fav(y.url)-fav(x.url));
function item(r){
  const h=host(r.url),path=r.url.replace(/^https?:\/\/[^/]+/,'').split(/[?#]/)[0].split('/').filter(Boolean).slice(0,3).join(' › ');
  const s=esc(r.snippet).replace(/\x01/g,'<mark>').replace(/\x02/g,'</mark>');
  return `<article><div class="src"><img loading="lazy" alt="" src="https://icons.duckduckgo.com/ip3/${esc(h)}.ico" onerror="this.remove()"><span>${fav(r.url)?'★ ':''}${esc(h)}${path?' › '+esc(path):''}</span></div><a class="hit" href="${web(r.url)}" data-u="${esc(r.url)}" target="_blank" rel="noopener">${esc(r.title||r.url)}</a><p>${s}</p></article>`;
}
const clear=()=>{$('out').innerHTML=$('grid').innerHTML=$('msg').textContent=$('badge').textContent=''};
async function run(){
  const q=$('q').value.trim();if(!q)return;
  hide();$('q').blur();
  const n=++seq,images=tab==='img',live=isLive&&!images,t0=performance.now();
  document.body.classList.add('on');clear();$('badge').textContent='Searching…';
  const stop=new AbortController(),timer=setTimeout(()=>stop.abort(),60000);
  try{
    const r=await fetch((images?'/api/images?':'/api/search?')+new URLSearchParams({q,mode:live?'live':'vault'}),{signal:stop.signal});
    if(!r.ok)throw 0;
    const d=await r.json();if(n!==seq)return;
    const ms=images?performance.now()-t0:d.ms;
    const time=ms<1000?Math.round(ms)+'ms':(ms/1000).toFixed(1)+'s';
    $('badge').textContent=live?`🌐 ${time} • Live Web`:`⚡ ${time} • Vault Index`;
    if(images){
      $('msg').textContent=d.length?'':'No images in Vault yet.';
      $('grid').innerHTML=boost(d).map(i=>`<a href="${web(i.url)}" target="_blank" rel="noopener"><img loading="lazy" referrerpolicy="no-referrer" src="${web(i.src)}" alt="${esc(i.alt)}" onerror="this.parentNode.remove()"></a>`).join('');
      return;
    }
    const hits=boost(live?d.live:d.results);
    $('out').innerHTML=d.cards.map(c=>`<div class="card"><b>${esc(c.title)}</b><p>${esc(c.text)}</p>${c.url?`<a href="${web(c.url)}" target="_blank" rel="noopener">${esc(host(c.url))}</a>`:''}</div>`).join('')+hits.map(item).join('');
    $('msg').textContent=d.error||(!hits.length&&!d.cards.length?(live?'No web results. Try other words.':"No results in Vault yet. Turn on 'Live Web' or add sites via Telegram /crawl."):d.corrected?`Showing matches for “${d.corrected}”`:'');
  }catch{if(n===seq){$('badge').textContent='';$('msg').textContent='Search failed. Check your connection and try again.'}}
  finally{clearTimeout(timer)}
}
function mode(on){isLive=on;for(const id of ['live','bl'])$(id).setAttribute('aria-pressed',on);$('bv').setAttribute('aria-pressed',!on);$('q').placeholder=on?'Search the web':'Search your Vault  ( / )'}
function setTab(t){tab=t;$('all').setAttribute('aria-pressed',t==='all');$('img').setAttribute('aria-pressed',t==='img');run()}
function go(){const q=$('q').value.trim();if(q){record('s',q);run()}else $('q').focus()}
$('f').onsubmit=e=>{e.preventDefault();go()};
$('q').oninput=$('q').onfocus=suggest;
$('q').onblur=()=>setTimeout(hide,150);
$('q').onkeydown=e=>{
  const li=[...$('sug').children];
  if(e.key==='Escape')return hide();
  if($('sug').hidden||!['ArrowDown','ArrowUp'].includes(e.key))return;
  e.preventDefault();sel=(sel+(e.key==='ArrowDown'?1:sel<0?0:-1)+li.length)%li.length;
  li.forEach((x,i)=>x.classList.toggle('sel',i===sel));$('q').value=li[sel].textContent;
};
$('sug').onpointerdown=e=>e.preventDefault();
$('sug').onclick=e=>{const li=e.target.closest('li');if(li){$('q').value=li.textContent;$('x').hidden=false;go()}};
$('x').onclick=()=>{$('q').value='';$('q').focus();suggest()};
$('bv').onclick=()=>{mode(false);go()};
$('bl').onclick=()=>{mode(true);go()};
$('live').onclick=()=>{mode(!isLive);if(tab==='img')setTab('all');else run()};
$('all').onclick=()=>setTab('all');$('img').onclick=()=>setTab('img');
$('logo').onclick=()=>{seq++;document.body.classList.remove('on');clear();$('q').value='';$('x').hidden=true;tab='all';$('all').setAttribute('aria-pressed',true);$('img').setAttribute('aria-pressed',false)};
$('out').onclick=$('out').onauxclick=e=>{const a=e.target.closest('a.hit');if(a){navigator.sendBeacon('/api/click',a.dataset.u);record('c',a.dataset.u)}};
document.addEventListener('keydown',e=>{if(e.key==='/'&&!/INPUT|TEXTAREA/.test(document.activeElement.tagName)){e.preventDefault();$('q').focus()}});
const theme=t=>{document.documentElement.dataset.theme=t;put('theme',t)};
theme(get('theme',matchMedia('(prefers-color-scheme:dark)').matches?'dark':'light'));
$('theme').onclick=()=>theme(document.documentElement.dataset.theme==='dark'?'light':'dark');
const state=t=>$('state').textContent=t||(get('token')?'This browser is linked.':'Send /start to your Findoraa bot, then enter the code.');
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
mode(false);
addEventListener('online',flush);
document.addEventListener('visibilitychange',flush);
setInterval(flush,60000);flush();
</script></body></html>
EOF

echo "Findoraa update done. Now run: git add . && git commit -m 'Findoraa' && git push"
