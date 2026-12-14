import math, vx_database as store

def handle(query, results):
    words = [w for w in store.terms(query) if len(w) > 2]
    best, top = None, 0
    for r in results[:5]:
        for para in r.get("body", "").split("\n"):
            low = para.lower()
            size = len(low.split())
            if not 12 <= size <= 120:
                continue
            found = sum(w in low for w in words)
            score = sum(low.count(w) for w in words) / math.sqrt(size) * found
            if score > top:
                best, top = (para, r["url"]), score
    return {"title": "Instant answer", "text": best[0], "url": best[1]} if best else None
