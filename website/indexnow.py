#!/usr/bin/env python3
"""Tell IndexNow search engines (Bing, Yandex, ...) that the pages in sitemap.xml changed."""
import json, pathlib, re, urllib.request

SITE = pathlib.Path(__file__).resolve().parent / "harness"
KEY = next(p.stem for p in SITE.glob("*.txt") if re.fullmatch(r"[0-9a-f]{32}", p.stem))
urls = re.findall(r"<loc>(.*?)</loc>", (SITE / "sitemap.xml").read_text())
req = urllib.request.Request("https://api.indexnow.org/indexnow", headers={"Content-Type": "application/json; charset=utf-8"},
    data=json.dumps({"host": "harness.mieru.or.id", "key": KEY, "keyLocation": f"https://harness.mieru.or.id/{KEY}.txt", "urlList": urls}).encode())
with urllib.request.urlopen(req) as r:   # 200: accepted, 202: accepted, key still to be checked
    print(r.status, "for", len(urls), "pages")
