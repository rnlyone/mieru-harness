#!/usr/bin/env python3
"""Build the harness.mieru.or.id pages: one template, three languages.

  python3 website/harness-src/build.py

writes website/harness/{en.html, releases/, id/, jp/}. Copy lives in strings/*.json,
the release history in releases.json (add an entry for every release).
"""
import html, json, pathlib, re
from datetime import datetime

SRC = pathlib.Path(__file__).resolve().parent
OUT = SRC.parent / "harness"
ASSET_V = "13"
LANGS = {
    "en": {"prefix": "", "html": "en", "label": "EN"},
    "id": {"prefix": "/id", "html": "id", "label": "ID"},
    "jp": {"prefix": "/jp", "html": "ja", "label": "JP"},
}
SITE = "https://harness.mieru.or.id"
FONTS = "https://fonts.googleapis.com/css2?family=Archivo:wdth,wght@62..125,400..800&family=Geist+Mono:wght@400;500;700&family=Inter:wght@400;500;600&display=swap"
FONTS_JA = "https://fonts.googleapis.com/css2?family=Noto+Sans+JP:wght@400;500;700&display=swap"
DOWN = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M8 1.5v9M4 7l4 4 4-4M2 14.5h12" fill="none" stroke="currentColor" stroke-width="1.6"/></svg>'
REPO = "https://github.com/rnlyone/mieru-harness"
GH = '<svg viewBox="0 0 16 16" aria-hidden="true"><path fill="currentColor" d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0016 8c0-4.42-3.58-8-8-8z"/></svg>'
MARK = '<svg viewBox="128 150 264 210" aria-hidden="true"><g fill="#fff"><path d="M158.5 199 A127.5 127.5 0 0 0 286 326.5" fill="none" stroke="#fff" stroke-width="50" stroke-linecap="round"/><path d="M228.8 173.3 L341.8 205.7 A60 60 0 1 1 228.8 173.3 Z" stroke="#fff" stroke-width="16" stroke-linejoin="round"/><circle cx="352" cy="288.5" r="25.2"/></g></svg>'

releases = json.loads((SRC / "releases.json").read_text())
latest = next(r for r in releases if r.get("dmg"))


def mb(n): return f"{round(n / 1e6)} MB"


def date(iso, lang):
    d = datetime.fromisoformat(iso.replace("Z", "+00:00"))
    if lang == "jp": return f"{d.year}年{d.month}月{d.day}日"
    months = {"en": "January February March April May June July August September October November December",
              "id": "Januari Februari Maret April Mei Juni Juli Agustus September Oktober November Desember"}[lang].split()
    return f"{d.day} {months[d.month - 1]} {d.year}" if lang == "id" else f"{months[d.month - 1]} {d.day}, {d.year}"


def fill(tpl, s):
    def sub(m):
        k = m.group(1)
        if k not in s: raise KeyError(f"missing string {k!r}")
        return s[k]
    out = re.sub(r"\{\{(\w+)\}\}", sub, tpl)
    return re.sub(r"\{\{(\w+)\}\}", sub, out)  # strings may hold placeholders too


HEAD = """<!doctype html>
<html lang="{{html_lang}}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{{page_title}}</title>
<meta name="description" content="{{page_desc}}">
<meta property="og:title" content="{{page_title}}">
<meta property="og:description" content="{{page_desc}}">
<meta property="og:url" content="{{canonical}}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Mieru">
<meta property="og:locale" content="{{og_locale}}">
<meta property="og:image" content="https://harness.mieru.or.id/assets/mieru-app.png">
<meta property="og:image:alt" content="{{shot_alt}}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{{page_title}}">
<meta name="twitter:description" content="{{page_desc}}">
<meta name="twitter:image" content="https://harness.mieru.or.id/assets/mieru-app.png">
<meta name="robots" content="index, follow, max-image-preview:large">
<meta name="keywords" content="Mieru, AI coding agent, macOS, Mac app, native Swift, Rust, DeepSeek, Intel Mac, Catalina, Big Sur, Monterey, coding assistant">
<script type="application/ld+json">{{ld_json}}</script>
<meta name="theme-color" content="#121316">
<meta name="author" content="Ruzman">
<link rel="canonical" href="{{canonical}}">
{{alternates}}
<link rel="icon" href="/mieru.svg" type="image/svg+xml">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link rel="stylesheet" href="{{fonts}}">
{{fonts_extra}}
<link rel="stylesheet" href="/assets/site.css?v={{asset_v}}">
</head>
<body>
<script>document.documentElement.classList.add("js")</script>

<header class="bar mono">
  <a class="home" href="{{home}}" aria-label="Mieru">""" + MARK + """<b>Mieru</b></a>
  <nav aria-label="{{nav_label}}">
    <a href="{{home_anchor}}#performance" data-nav="performance">{{nav_perf}}</a>
    <a href="{{home_anchor}}#compatibility" data-nav="compatibility">{{nav_old}}</a>
    <a href="{{home_anchor}}#features" data-nav="features">{{nav_features}}</a>
    <a href="{{home_anchor}}#start" data-nav="start">{{nav_start}}</a>
    <a href="{{releases_url}}"{{releases_current}}>{{nav_releases}}</a>
    <a href="{{ent_url}}"{{ent_current}}>{{nav_ent}}</a>
    <a href="{{donate_url}}"{{donate_current}}>{{nav_donate}}</a>
  </nav>
  <span class="grow"></span>
  <span class="langs" role="group" aria-label="{{lang_label}}">{{switcher}}</span>
  <span class="ver" data-version-label>macOS 10.15+</span>
  <a class="get" href="{{dmg}}" data-dmg>""" + DOWN + """ {{get}}</a>
</header>
"""

FOOT = """
<footer class="frame">
  <div class="word" id="word" aria-hidden="true"><canvas id="wordc"></canvas></div>
  <div class="fine">
    <p class="credit">{{credit}}</p>
    <p>{{disclaimer}}</p>
    <p class="mono links"><a href="{{releases_url}}">{{nav_releases}}</a><a href="{{ent_url}}">{{nav_ent}}</a><a href="{{donate_url}}">{{nav_donate}}</a><a href="{{repo}}">{{gh_view}}</a><a href="https://ruzman.my.id">ruzman.my.id</a><a href="https://update.harness.mieru.or.id/update.json">update.json</a></p>
  </div>
</footer>
<script type="application/json" id="i18n">{{i18n}}</script>
<script src="/assets/site.js?v={{asset_v}}" defer></script>
</body>
</html>
"""

MAIN = """
<main class="frame" id="top">

  <section id="mieru" aria-labelledby="t-hero">
    <div class="head mono"><span>{{hero_label}}</span><span>{{hero_head}}</span></div>
    <div class="hero">
      <div class="copy">
        <h1 id="t-hero" data-in>{{h1}}</h1>
        <p class="lede" data-in style="--d:1">{{lede}}</p>
        <div class="actions" data-in style="--d:2">
          <a class="btn primary mono" href="{{dmg}}" data-dmg>""" + DOWN + """<span data-dl-text>{{dl_text}}</span></a>
          <a class="btn mono" href="#start">{{btn_install}}</a>
          <a class="btn mono" href="{{repo}}">""" + GH + """{{gh_view}}</a>
        </div>
        <p class="meta mono" data-in style="--d:3"><span data-meta>{{meta}}</span></p>
        <a class="new" href="#performance" data-in style="--d:3">{{hero_new}}</a>
        <p class="note" data-in style="--d:4">{{note}}</p>
      </div>
      <div class="stage" id="stage" aria-hidden="true">
        <canvas id="ascii"></canvas>
        <div class="cap mono"><span>{{cap}}</span><span data-lens-hint>{{lens_hint}}</span></div>
      </div>
    </div>
    <figure class="shot">
      <div class="pane">
        <picture>
          <source type="image/webp" srcset="/assets/mieru-app-1000.webp 1000w, /assets/mieru-app-1600.webp 1600w, /assets/mieru-app-2560.webp 2560w" sizes="(max-width: 1480px) 92vw, 1320px">
          <img src="/assets/mieru-app.png" width="2598" height="1600" alt="{{shot_alt}}" loading="lazy" decoding="async">
        </picture>
      </div>
      <figcaption class="mono"><span>{{shot_cap}}</span><span>{{shot_meta}}</span></figcaption>
    </figure>
  </section>

  <section id="performance" aria-labelledby="t-perf">
    <div class="head mono"><span>{{pf_label}}</span><span>{{pf_meta}}</span></div>
    <div class="intro">
      <h2 id="t-perf" data-in>{{pf_h2}}</h2>
      <p data-in style="--d:1">{{pf_intro}}</p>
    </div>
    <div class="perf">
{{perf}}
    </div>
    <p class="perf-method">{{pf_method}}</p>
  </section>

  <section id="compatibility" aria-labelledby="t-older">
    <div class="head mono"><span>{{old_label}}</span><span>{{old_meta}}</span></div>
    <div class="principles older">
      <div class="lead">
        <h2 id="t-older" data-in>{{old_h2}}</h2>
        <p data-in style="--d:1">{{old_p}}</p>
        <p class="meta mono" data-in style="--d:2">{{min_text}} · {{universal}} · {{size_as}}</p>
      </div>
      <dl>
{{olds}}
      </dl>
    </div>
  </section>

  <section id="features" aria-labelledby="t-features">
    <div class="head mono"><span>{{feat_label}}</span><span>{{feat_meta}}</span></div>
    <div class="intro">
      <h2 id="t-features" data-in>{{feat_h2}}</h2>
      <p data-in style="--d:1">{{feat_intro}}</p>
    </div>
    <div class="grid">
{{cards}}
    </div>
  </section>

  <section id="start" aria-labelledby="t-start">
    <div class="head mono"><span>{{st_label}}</span><span>{{st_meta}}</span></div>
    <div class="start">
      <div>
        <h2 id="t-start" class="sr">{{st_h2}}</h2>
        <ol class="steps">
{{steps}}
        </ol>
      </div>
      <aside class="release" aria-labelledby="t-rel" data-in>
        <div>
          <p class="when mono" data-date>{{rel_date}}</p>
          <h3 id="t-rel" data-rel-version>{{rel_h3}}</h3>
        </div>
        <ul class="notes" data-notes>{{rel_notes}}</ul>
        <dl class="facts mono">
          <dt>{{f_system}}</dt><dd data-min>{{min_text}}</dd>
          <dt>{{f_size}}</dt><dd data-size>{{size}}</dd>
          <dt>{{f_arch}}</dt><dd data-arch>{{arch}}</dd>
        </dl>
        <div>
          <p class="mono label">SHA-256</p>
          <div class="sha"><code data-sha>{{sha}}</code><button type="button" data-copy>{{copy}}</button></div>
        </div>
        <pre class="cmd" data-cmd>shasum -a 256 ~/Downloads/{{dmg_file}}</pre>
        <div class="actions">
          <a class="btn primary mono" href="{{dmg}}" data-dmg>""" + DOWN + """<span data-dl-text>{{dl_text}}</span></a>
          <a class="btn mono" href="{{releases_url}}">{{rel_all}}</a>
        </div>
      </aside>
    </div>
  </section>

</main>

<nav class="index" aria-label="{{nav_label}}">
  <a href="#mieru" data-sec="mieru">Mieru</a>
  <a href="#performance" data-sec="performance">{{nav_perf}}</a>
  <a href="#compatibility" data-sec="compatibility">{{nav_old}}</a>
  <a href="#features" data-sec="features">{{nav_features}}</a>
  <a href="#start" data-sec="start">{{nav_start}}</a>
</nav>
"""

RELEASES = """
<main class="frame" id="top">
  <section aria-labelledby="t-rels">
    <div class="head mono"><span>{{r_label}}</span><span>{{r_meta}}</span></div>
    <div class="intro rel-intro">
      <h1 id="t-rels" data-in>{{r_h1}}</h1>
      <div data-in style="--d:1">
        <p>{{r_lede}}</p>
        <p class="rel-gh"><a class="btn mono" href="{{repo}}">""" + GH + """{{gh_view}}</a></p>
      </div>
    </div>
    <ol class="versions" reversed>
{{versions}}
    </ol>
  </section>
</main>
"""

ENTERPRISE = """
<main class="frame" id="top">
  <section aria-labelledby="t-ent">
    <div class="head mono"><span>{{ent_label}}</span><span>{{ent_meta}}</span></div>
    <div class="intro rel-intro">
      <h1 id="t-ent" data-in>{{ent_h1}}</h1>
      <div data-in style="--d:1"><p>{{ent_lede}}</p></div>
    </div>
    <div class="ent">
      <div class="ent-offer">
        <h2 class="mono">{{ent_offer_h}}</h2>
        <dl>
{{offers}}
        </dl>
      </div>
      <form class="ent-form" method="post" action="{{ent_api}}" data-enterprise data-ok="{{f_ok}}" data-err="{{f_err}}" data-sending="{{f_sending}}">
        <input type="hidden" name="lang" value="{{lang}}">
        <input type="hidden" name="return" value="{{ent_canonical}}">
        <div class="hp" aria-hidden="true"><label>Website <input name="website" tabindex="-1" autocomplete="off"></label></div>
        <label><span class="mono">{{f_org}}</span><input name="organisation" required maxlength="160" autocomplete="organization"></label>
        <div class="two">
          <label><span class="mono">{{f_name}}</span><input name="name" required maxlength="120" autocomplete="name"></label>
          <label><span class="mono">{{f_email}}</span><input name="email" type="email" required maxlength="160" autocomplete="email"></label>
        </div>
        <div class="two">
          <label><span class="mono">{{f_macs}}</span><select name="macs">{{macs_opts}}</select></label>
          <label><span class="mono">{{f_os}}</span><select name="oldest">{{os_opts}}</select></label>
        </div>
        <fieldset><legend class="mono">{{f_needs}}</legend>{{needs_opts}}</fieldset>
        <label><span class="mono">{{f_msg}}</span><textarea name="message" rows="5" maxlength="4000" placeholder="{{f_msg_ph}}"></textarea></label>
        <p class="ent-ok" id="sent" role="status">{{f_ok}}</p>
        <p class="ent-status" role="status" aria-live="polite" data-status></p>
        <div class="actions"><button class="btn primary mono" type="submit">{{f_send}}</button></div>
        <p class="fine-print">{{f_privacy}}</p>
      </form>
    </div>
  </section>
</main>
"""

DONATE = """
<main class="frame" id="top">
  <section aria-labelledby="t-dn">
    <div class="head mono"><span>{{dn_label}}</span><span>{{dn_meta}}</span></div>
    <div class="intro rel-intro">
      <h1 id="t-dn" data-in>{{dn_h1}}</h1>
      <div data-in style="--d:1"><p>{{dn_lede}}</p></div>
    </div>
    <div class="ent">
      <div class="ent-offer">
        <h2 class="mono">{{dn_where}}</h2>
        <dl>
          <div class="row"><dt><a href="https://paypal.me/ruzmn" rel="noopener">PayPal</a></dt><dd>{{dn_paypal}}<br><a class="mono" href="https://paypal.me/ruzmn" rel="noopener">paypal.me/ruzmn</a></dd></div>
          <div class="row"><dt><a href="https://saweria.co/ruzman" rel="noopener">Saweria</a></dt><dd>{{dn_saweria}}<br><a class="mono" href="https://saweria.co/ruzman" rel="noopener">saweria.co/ruzman</a></dd></div>
          <div class="row"><dt><a href="https://github.com/sponsors/rnlyone" rel="noopener">GitHub Sponsors</a></dt><dd>{{dn_github}}<br><a class="mono" href="https://github.com/sponsors/rnlyone" rel="noopener">github.com/sponsors/rnlyone</a></dd></div>
        </dl>
      </div>
      <div class="ent-offer">
        <h2 class="mono">{{dn_amount}}</h2>
        <div class="actions">
          <a class="btn primary mono" href="https://paypal.me/ruzmn/5USD" rel="noopener"><span>{{dn_coffee}}</span><b>$5</b></a>
          <a class="btn primary mono" href="https://paypal.me/ruzmn/10USD" rel="noopener"><span>{{dn_meal}}</span><b>$10</b></a>
          <a class="btn primary mono" href="https://paypal.me/ruzmn/25USD" rel="noopener"><span>{{dn_dinner}}</span><b>$25</b></a>
          <a class="btn mono" href="https://paypal.me/ruzmn" rel="noopener"><span>{{dn_any}}</span></a>
        </div>
        <p class="dn-note">{{dn_amount_note}}</p>
        <h2 class="mono">{{dn_other}}</h2>
        <ul class="dn-list">
          <li><a href="{{repo}}">{{dn_other_1}}</a></li>
          <li>{{dn_other_2}}</li>
          <li>{{dn_other_3}}</li>
        </ul>
      </div>
    </div>
  </section>
</main>
"""

CARD = """      <article class="cell" data-in style="--d:{{d}}">
        <div class="top mono"><span>{{top}}</span><span class="key">{{key}}</span></div>
<pre aria-hidden="true">{{pre}}</pre>
        <div class="body">
          <h3>{{h3}}</h3>
          <p>{{p}}</p>
          <div class="tags">{{tags}}</div>
        </div>
      </article>"""

METRIC = """      <figure class="metric" data-in style="--d:{{d}}">
        <figcaption><span class="name">{{name}}</span><b class="gain">{{gain}}</b></figcaption>
        <div class="bars" role="img" aria-label="{{pf_old}}: {{old}}. {{pf_new}}: {{new}}.">
          <div class="b old"><span class="mono">{{pf_old}}</span><span class="track"><i style="--w:{{wo}}"></i></span><em>{{old}}</em></div>
          <div class="b now"><span class="mono">{{pf_new}}</span><span class="track"><i style="--w:{{wn}}"></i></span><em>{{new}}</em></div>
        </div>
        <p>{{note}}</p>
      </figure>"""

# Measured numbers behind the performance charts (1.4.1, 1.5), in the order of pf_data.
# Bars are drawn to scale; the larger value of each pair fills the track.
PERF = [(1.303, 0.025), (167, 19), (792, None), (108.58, None), (335, 240), (86.7, 38.8)]
APP_MB = 39   # installed size, Apple silicon


def pretty(v):
    """1.5.0-preview.0.1 → 1.5.0 Preview 0.1"""
    return re.sub(r"-preview\.(\d+(?:\.\d+)*)$", r" Preview \1", v)


VERSION = """      <li class="ver-row{{cls}}" id="v{{vid}}" data-in>
        <div class="ver-id">
          <h2>{{v}}</h2>
          <p class="mono">{{when}}{{tag}}</p>
        </div>
        <ul class="ver-notes">{{notes}}</ul>
        <div class="ver-get">{{get}}</div>
      </li>"""


ENT_API = "https://mh-reports.ruzman.my.id/api/enterprise.php"


def switcher(lang, page):
    out = []
    for k, L in LANGS.items():
        if page in ("releases", "enterprise", "donate"): href = f"{L['prefix']}/{page}/"
        else: href = "/?lang=en" if k == "en" else f"{L['prefix']}/"
        cur = ' aria-current="page"' if k == lang else ""
        out.append(f'<a href="{href}" hreflang="{L["html"]}" lang="{L["html"]}" data-lang="{k}"{cur}>{L["label"]}</a>')
    return "".join(out)


def alternates(page):
    rows = []
    for k, L in LANGS.items():
        path = f"{L['prefix']}/{page}/" if page in ("releases", "enterprise", "donate") else f"{L['prefix']}/"
        rows.append(f'<link rel="alternate" hreflang="{L["html"]}" href="{SITE}{path}">')
    rows.append(f'<link rel="alternate" hreflang="x-default" href="{SITE}{"/" + page + "/" if page in ("releases", "enterprise", "donate") else "/"}">')
    return "\n".join(rows)


pages = []   # (page, canonical URL) of everything written, for the sitemap


def ld_json(t, lang, page):
    """Structured data: the app on the main page, a web page elsewhere (both name the app)."""
    app = {"@type": "SoftwareApplication", "name": "Mieru", "applicationCategory": "DeveloperApplication",
           "operatingSystem": "macOS 10.15 or later", "softwareVersion": pretty(latest["version"]),
           "downloadUrl": latest["dmg"], "fileSize": mb(latest["size"]), "url": SITE + "/",
           "image": SITE + "/assets/mieru-app.png", "screenshot": SITE + "/assets/mieru-app.png",
           "description": t["desc"], "inLanguage": LANGS[lang]["html"], "isAccessibleForFree": True,
           "license": "https://opensource.org/licenses/MIT", "codeRepository": REPO,
           "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
           "author": {"@type": "Person", "name": "Ruzman", "url": "https://ruzman.my.id"}}
    if page == "main":
        data = {"@context": "https://schema.org", **app}
    else:
        data = {"@context": "https://schema.org", "@type": "WebPage", "name": t["page_title"], "description": t["page_desc"],
                "url": t["canonical"], "inLanguage": LANGS[lang]["html"], "about": app}
    return json.dumps(data, ensure_ascii=False).replace("</", "<\\/")


def build(lang):
    s = json.loads((SRC / "strings" / f"{lang}.json").read_text())
    L = LANGS[lang]
    p = L["prefix"]
    size = latest["size"]
    rel_h3_raw = s["rel_h3"]
    s.update({
        "html_lang": L["html"], "asset_v": ASSET_V, "fonts": FONTS, "repo": REPO,
        "fonts_extra": f'<link rel="stylesheet" href="{FONTS_JA}">' if lang == "jp" else "",
        "home": f"{p}/" if p else "/?lang=en", "releases_url": f"{p}/releases/",
        "ent_url": f"{p}/enterprise/", "ent_api": ENT_API, "lang": lang, "ent_canonical": f"{SITE}{p}/enterprise/",
        "dmg": latest["dmg"], "dmg_file": latest["dmg"].rsplit("/", 1)[1],
        "sha": latest["sha256"], "size": mb(size), "v": latest["version"],
        "rel_date": s["released"].replace("{d}", date(latest["date"], lang)),
        "dl_text": s["download"].replace("{v}", pretty(latest["version"])),
        "min_text": s["min"].replace("{m}", "10.15"),
        "size_as": s["size_as"].replace("{s}", mb(size)),
        "meta": " · ".join([s["min"].replace("{m}", "10.15"), s["universal"], s["size_as"].replace("{s}", mb(size))]),
        # Each chip has its own disk image; "size" and "dmg" are the Apple silicon one.
        "arch": f'Apple silicon · <a href="{latest["x64"]}">Intel</a>' if latest.get("x64") else "Universal",
        "donate_url": f"{p}/donate/", "og_locale": {"en": "en_US", "id": "id_ID", "jp": "ja_JP"}[lang],
        "rel_h3": s["rel_h3"].replace("{v}", pretty(latest["version"])),
        "rel_notes": "".join(f"<li>{html.escape(n)}</li>" for n in latest["notes"][lang]),
    })
    dmg_mb = size / 1e6
    facts = {"dmg_mb": mb(size), "app_mb": f"{APP_MB} MB",
             "disk_gain": s["pf_gain_x"].replace("{n}", f"{792 / APP_MB:.0f}"),
             "dmg_gain": s["pf_gain_x"].replace("{n}", f"{PERF[3][0] / dmg_mb:.1f}".replace(".", "," if lang == "id" else "."))}
    numbers = [(a, b if b is not None else (APP_MB if i == 2 else dmg_mb)) for i, (a, b) in enumerate(PERF)]
    rows = []
    for i, ((name, gain, old, new, note), (a, b)) in enumerate(zip(s.pop("pf_data"), numbers)):
        top = max(a, b)
        sub = lambda t: re.sub(r"\{(\w+)\}", lambda m: facts.get(m.group(1), m.group(0)), t)
        rows.append(fill(METRIC, {"d": str(i % 3), "name": name, "gain": sub(gain), "old": old, "new": sub(new), "note": sub(note),
                                  "wo": f"{a / top * 100:.2f}%", "wn": f"{b / top * 100:.2f}%", "pf_old": s["pf_old"], "pf_new": s["pf_new"]}))
    s["perf"] = "\n".join(rows)
    for k in ("steps_data", "old_data"):
        s[k] = [[t.replace("{dmg_mb}", mb(size)) for t in row] for row in s[k]]
    for k in ("lede", "desc"):
        s[k] = s[k].replace("{dmg_mb}", mb(size))
    for c in s["cards_data"]: c["pre"] = c["pre"].replace("{dmg_mb}", mb(size))
    s["cards"] = "\n".join(fill(CARD, {**c, "d": str(i % 4)}) for i, c in enumerate(s.pop("cards_data")))
    s["olds"] = "\n".join(
        f'        <div class="row" data-in style="--d:{i % 4}"><dt>{dt}</dt><dd>{dd}</dd></div>'
        for i, (dt, dd) in enumerate(s.pop("old_data")))
    s["offers"] = "\n".join(
        f'          <div class="row"><dt>{dt}</dt><dd>{dd}</dd></div>' for dt, dd in s.pop("ent_offer"))
    s["macs_opts"] = "".join(f'<option>{html.escape(o)}</option>' for o in s.pop("f_macs_opts"))
    s["os_opts"] = "".join(f'<option>{html.escape(o)}</option>' for o in s.pop("f_os_opts"))
    s["needs_opts"] = "".join(f'<label class="check"><input type="checkbox" name="needs[]" value="{html.escape(o)}"> <span>{html.escape(o)}</span></label>'
                              for o in s.pop("f_needs_opts"))
    s["steps"] = "\n".join(
        f'          <li data-in style="--d:{i}"><h3>{h}</h3><p>{t}</p></li>'
        for i, (h, t) in enumerate(s.pop("steps_data")))
    i18n = {k: s[k] for k in ("download", "version", "min", "universal", "released", "locale", "copy", "copied", "touch",
                              "chip_arm64", "chip_x64", "chip_universal", "dl_for", "other_builds", "chip_note")}
    i18n["feedNotes"] = lang == "id"
    i18n["notes"] = {r["version"]: r["notes"][lang] for r in releases}
    i18n["relH3"] = rel_h3_raw
    i18n["pretty"] = True
    s["i18n"] = json.dumps(i18n, ensure_ascii=False).replace("</", "<\\/")

    for page in ("main", "releases", "enterprise", "donate"):
        t = dict(s)
        t["donate_current"] = ' aria-current="page"' if page == "donate" else ""
        t["switcher"] = switcher(lang, page)
        t["alternates"] = alternates(page)
        t["nav_label"] = s["nav_label"]
        t["ent_current"] = ' aria-current="page"' if page == "enterprise" else ""
        if page == "donate":
            t.update(page_title=s["dn_title"], page_desc=s["dn_desc"], canonical=f"{SITE}{p}/donate/",
                     home_anchor=f"{p}/" if p else "/?lang=en", releases_current="")
            body = DONATE
            out = OUT / (f"{lang}/donate/index.html" if p else "donate/index.html")
        elif page == "enterprise":
            t.update(page_title=s["ent_title"], page_desc=s["ent_desc"], canonical=f"{SITE}{p}/enterprise/",
                     home_anchor=f"{p}/" if p else "/?lang=en", releases_current="")
            body = ENTERPRISE
            out = OUT / (f"{lang}/enterprise/index.html" if p else "enterprise/index.html")
        elif page == "main":
            t.update(page_title=s["title"], page_desc=s["desc"], canonical=f"{SITE}{p}/",
                     home_anchor="", releases_current="")
            body = MAIN
            out = OUT / ("en.html" if lang == "en" else f"{lang}/index.html")
        else:
            rows = []
            for r in releases:
                notes = "".join(f"<li>{html.escape(n)}</li>" for n in r["notes"][lang])
                when = date(r["date"], lang)
                if r.get("name"): when += " · " + s["r_as"].replace("{name}", r["name"])
                tag = f' · <b class="tag">{s["r_latest"]}</b>' if r is latest else ""
                if r.get("dmg"):
                    get = (f'<a class="btn{" primary" if r is latest else ""} mono" href="{r["dmg"]}">{DOWN}'
                           f'<span>{s["r_dl"]}</span></a>'
                           f'<p class="mono">{mb(r["size"])} · {"Apple silicon" if r.get("x64") else "Universal"}</p>'
                           + (f'<p class="mono"><a href="{r["x64"]}">Intel</a></p>' if r.get("x64") else "") +
                           f'<p class="mono sha-line" title="{r["sha256"]}">SHA-256 {r["sha256"][:16]}…</p>')
                else:
                    get = f'<p class="mono gone">{s["r_gone"]}</p>'
                rows.append(fill(VERSION, {"v": pretty(r["version"]), "vid": r["version"], "when": when, "tag": tag, "notes": notes, "get": get,
                                           "cls": " is-latest" if r is latest else ""}))
            t.update(page_title=s["r_title"], page_desc=s["r_desc"], canonical=f"{SITE}{p}/releases/",
                     home_anchor=f"{p}/" if p else "/?lang=en", releases_current=' aria-current="page"',
                     versions="\n".join(rows))
            body = RELEASES
            out = OUT / (f"{lang}/releases/index.html" if p else "releases/index.html")
        t["ld_json"] = ld_json(t, lang, page)
        doc = fill(HEAD + body + FOOT, t)
        pages.append((page, t["canonical"]))
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(doc)
        print("wrote", out.relative_to(OUT.parent), len(doc))


for lang in LANGS: build(lang)

# robots.txt and sitemap.xml, with each page's other languages.
today = datetime.now().strftime("%Y-%m-%d")
urls = []
for page in ("main", "releases", "enterprise", "donate"):
    alts = "".join(f'\n    <xhtml:link rel="alternate" hreflang="{L["html"]}" href="{SITE}{L["prefix"]}/{"" if page == "main" else page + "/"}"/>'
                   for L in LANGS.values())
    for loc in [u for pg, u in pages if pg == page]:
        prio = "1.0" if page == "main" else "0.8" if page == "releases" else "0.5"
        urls.append(f"  <url>\n    <loc>{loc}</loc>\n    <lastmod>{today}</lastmod>\n    <priority>{prio}</priority>{alts}\n  </url>")
(OUT / "sitemap.xml").write_text('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
                                 'xmlns:xhtml="http://www.w3.org/1999/xhtml">\n' + "\n".join(urls) + "\n</urlset>\n")
(OUT / "robots.txt").write_text(f"User-agent: *\nAllow: /\nDisallow: /lib/\n\nSitemap: {SITE}/sitemap.xml\n")
print("wrote sitemap.xml with", len(urls), "pages, and robots.txt")
