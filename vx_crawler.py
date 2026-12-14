import os, time, socket, ipaddress, logging
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urljoin, urldefrag, urlparse
from urllib.robotparser import RobotFileParser
import requests
from bs4 import BeautifulSoup
import vx_database as store

MAX_PAGES = int(os.getenv("MAX_PAGES", "30"))
AGENT = "FindoraaBot/1.0"
pool = ThreadPoolExecutor(max_workers=1)
pending = set()

def safe(url):
    """Block non-web and private-network addresses (SSRF protection)."""
    try:
        p = urlparse(url)
        if p.scheme not in ("http", "https") or not p.hostname:
            return False
        return all(ipaddress.ip_address(a[4][0]).is_global for a in socket.getaddrinfo(p.hostname, None))
    except (OSError, ValueError):
        return False

def fetch(url, kind="html"):
    for _ in range(5):
        if not safe(url):
            return None, url
        with requests.get(url, headers={"User-Agent": AGENT}, timeout=8, stream=True, allow_redirects=False) as r:
            if r.is_redirect:
                url = urljoin(url, r.headers["location"])
                continue
            if not r.ok or kind not in r.headers.get("content-type", ""):
                return None, url
            data, start = b"", time.time()
            for chunk in r.iter_content(16384):
                data += chunk
                if len(data) > 1_500_000 or time.time() - start > 20:
                    break
            return data, url
    return None, url

def allowed(url, cache):
    root = "{0.scheme}://{0.netloc}".format(urlparse(url))
    if root not in cache:
        rp = RobotFileParser()
        try:
            data, _ = fetch(root + "/robots.txt", "text/plain")
        except requests.RequestException:
            data = None
        rp.parse((data or b"").decode("utf-8", "ignore").splitlines())
        cache[root] = rp
    return cache[root].can_fetch(AGENT, url)

def index_page(url):
    data, url = fetch(url)
    if not data:
        return []
    soup = BeautifulSoup(data, "html.parser")
    links = [urldefrag(urljoin(url, a["href"]))[0] for a in soup.find_all("a", href=True)]
    title = soup.title.get_text(" ", strip=True)[:200] if soup.title else url
    pics = []
    for img in soup.find_all("img", alt=True):
        src = urljoin(url, img.get("data-src") or img.get("src") or "")
        if img["alt"].strip() and src.startswith("http") and len(pics) < 30:
            pics.append((src, img["alt"].strip()[:200]))
    for tag in soup(["script", "style", "nav", "footer", "header", "aside", "noscript"]):
        tag.decompose()
    parts = [t.get_text(" ", strip=True) for t in soup.find_all(["h1", "h2", "h3", "p", "li", "pre"])]
    body = "\n".join(p for p in parts if p) or soup.get_text(" ", strip=True)
    store.save(url, title, body[:100_000], pics)
    return links

def crawl(start, depth, click):
    queue, seen, robots = [(start, 1)], {start}, {}
    host, done = urlparse(start).netloc, 0
    while queue and done < MAX_PAGES:
        url, level = queue.pop(0)
        try:
            if not allowed(url, robots):
                continue
            links = index_page(url)
            done += 1
            if click and url == start:
                store.click(url)
        except Exception as e:
            logging.warning("crawl failed %s: %s", url, e)
            continue
        if level < depth:
            for link in links:
                if link not in seen and urlparse(link).netloc == host:
                    seen.add(link)
                    queue.append((link, level + 1))
        time.sleep(0.5)

def submit(url, depth=1, click=False, force=False):
    if url in pending or (not force and len(pending) >= 50):
        return
    pending.add(url)
    pool.submit(crawl, url, depth, click).add_done_callback(lambda _: pending.discard(url))
