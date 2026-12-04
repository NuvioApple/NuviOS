#!/usr/bin/env python3
"""Builds NuviOS/LiveGuide.json: now/next listings for the Live TV channels.

Listings come from epgshare01's free XMLTV files. A channel is matched by name, so any
channel without a listing simply shows as "Live". Re-run it (and rebuild the app) to
refresh; it keeps roughly the next 40 hours.

    python3 scripts/build_live_guide.py
"""
import gzip, json, re, sys, time, urllib.request, html
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "NuviOS"
# Free XMLTV guides: epgshare01 (by country) and i.mjh.nz (Pluto, Samsung TV Plus, Plex, Roku).
SOURCES = [(f, f"https://epgshare01.online/epgshare01/epg_ripper_{f}.xml.gz") for f in ["UK1", "ZA1", "US2", "CA2", "AU1", "IE1"]] + [
    (n, f"https://i.mjh.nz/{n.replace('_', '/')}.xml.gz") for n in
    ["SamsungTVPlus_all", "PlutoTV_us", "Plex_all", "Roku_all"]]
norm = lambda s: re.sub(r"[^a-z0-9]", "", s.lower())
strip_tail = lambda s: re.sub(r"\.(hd|sd|us\d*|uk\d*|za\d*|ca\d*|au\d*|ie\d*)$", "", s, flags=re.I)

channels = json.load(open(ROOT / "LiveChannels.json"))["channels"]
by_name = {norm(c["name"]): c["id"] for c in channels}
now = time.time(); lo, hi = now - 3 * 3600, now + 40 * 3600

def ts(s):
    return int(datetime.strptime(s[:14] + s[14:].strip().replace(" ", ""), "%Y%m%d%H%M%S%z").timestamp())

out = {}
for f, src in SOURCES:
    try:
        raw = urllib.request.urlopen(urllib.request.Request(
            src, headers={"User-Agent": "Mozilla/5.0"}), timeout=90).read()
        text = gzip.decompress(raw).decode("utf8", "replace")
    except Exception as e:
        print(f, "skipped:", e); continue
    names = {i: n for i, n in re.findall(r'<channel id="([^"]+)">\s*<display-name[^>]*>([^<]*)', text)}
    match = {}
    for cid in set(re.findall(r'<programme channel="([^"]+)"', text)):
        for cand in (names.get(cid, ""), strip_tail(cid), strip_tail(strip_tail(cid))):
            if cand and norm(cand) in by_name:
                match[cid] = by_name[norm(cand)]; break
    for m in re.finditer(r'<programme channel="([^"]+)" start="([^"]+)" stop="([^"]+)">(.*?)</programme>', text, re.S):
        cid = match.get(m.group(1))
        if not cid or (cid in out and f != out[cid][0]): continue
        s, e = ts(m.group(2)), ts(m.group(3))
        if e < lo or s > hi: continue
        t = re.search(r"<title[^>]*>([^<]*)", m.group(4))
        if t:
            row = [s, e, html.unescape(t.group(1)).strip()]
            # A thumbnail only for what is on now or soon: Browse shows the current programme.
            icon = re.search(r'<icon src="(https?://[^"]+)"', m.group(4))
            if icon and e > now - 3600 and s < now + 12 * 3600:
                row.append(html.unescape(icon.group(1)))
            out.setdefault(cid, (f, []))[1].append(row)
    print(f, "ok")

# TVmaze fills the gaps: a poster for any current programme the feeds gave no image for.
# Free and keyless (about 20 calls per 10 s), so it is throttled, and only an exact title match counts.
import urllib.parse
posters, asked = {}, 0
def tvmaze(title):
    global asked
    if title in posters: return posters[title]
    posters[title] = None
    asked += 1
    time.sleep(0.6)
    try:
        url = "https://api.tvmaze.com/singlesearch/shows?q=" + urllib.parse.quote(title)
        d = json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=20))
        img = d.get("image") or {}
        if norm(d.get("name", "")) == norm(title) and (img.get("original") or img.get("medium")):
            posters[title] = (img.get("medium") or img.get("original")) + "#poster"
    except Exception:
        pass
    return posters[title]
filled = 0
for _, (_, rows) in out.items():
    for r in rows:
        if len(r) == 3 and r[1] > now - 3600 and r[0] < now + 12 * 3600:
            img = tvmaze(r[2])
            if img: r.append(img); filled += 1
print(f"TVmaze: {asked} lookups, {filled} posters added")

# TMDB covers films and anything TVmaze missed. Needs a free key in TMDB_API_KEY (the v3 key
# or the v4 read token); without one this step is skipped. Exact title match only.
import os
key = os.environ.get("TMDB_API_KEY", "").strip()
if key:
    tm, tm_asked, tm_filled = {}, 0, 0
    def tmdb(title):
        global tm_asked
        if title in tm: return tm[title]
        tm[title] = None; tm_asked += 1; time.sleep(0.12)
        for kind in ("movie", "tv"):
            q = "query=" + urllib.parse.quote(title)
            url = f"https://api.themoviedb.org/3/search/{kind}?{q}"
            headers = {"User-Agent": "Mozilla/5.0", "Accept": "application/json"}
            if len(key) > 40: headers["Authorization"] = "Bearer " + key
            else: url += "&api_key=" + key
            try:
                res = json.load(urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20))["results"]
            except Exception:
                continue
            for r in res[:5]:
                if norm(r.get("title") or r.get("name") or "") == norm(title):
                    if r.get("backdrop_path"): tm[title] = "https://image.tmdb.org/t/p/w780" + r["backdrop_path"]
                    elif r.get("poster_path"): tm[title] = "https://image.tmdb.org/t/p/w500" + r["poster_path"] + "#poster"
                    if tm[title]: return tm[title]
        return None
    for _, (_, rows) in out.items():
        for r in rows:
            if len(r) == 3 and r[1] > now - 3600 and r[0] < now + 12 * 3600:
                img = tmdb(r[2])
                if img: r.append(img); tm_filled += 1
    print(f"TMDB: {tm_asked} lookups, {tm_filled} images added")
else:
    print("TMDB: skipped (set TMDB_API_KEY to enable)")

guide = {"generated": int(now), "programmes": {k: sorted(v[1]) for k, v in out.items()}}
json.dump(guide, open(ROOT / "LiveGuide.json", "w"), ensure_ascii=False, separators=(",", ":"))
print(len(out), "of", len(channels), "channels have listings")
