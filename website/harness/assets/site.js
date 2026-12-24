(() => {
  const FEED = "https://update.harness.mieru.or.id/update.json";
  const params = new URLSearchParams(location.search);
  const seek = params.get("t");                       // ?t=ms renders one frozen frame
  const still = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const $$ = s => document.querySelectorAll(s);
  const T = JSON.parse(document.getElementById("i18n").textContent);
  const fill = (s, o) => s.replace(/\{(\w+)\}/g, (_, k) => o[k]);

  /* ---------- counts for /admin/: visits and download clicks, no cookies ---------- */
  const count = (kind, file) => {
    if (seek !== null || navigator.webdriver) return;
    let ref = "";
    try { ref = new URL(document.referrer).hostname; } catch (_) {}
    if (ref === location.hostname) ref = "";
    navigator.sendBeacon?.("/api/visit.php", JSON.stringify({ kind, file, ref, page: location.pathname }));
  };
  count("view");
  ["click", "auxclick"].forEach(type => document.addEventListener(type, e => {
    const a = e.button < 2 && e.target.closest?.('a[href$=".dmg"]');
    if (a) count("download", a.href.split("/").pop());
  }));

  /* ---------- language choice sticks (read by / on the server) ---------- */
  $$("[data-lang]").forEach(a => a.addEventListener("click", () => {
    document.cookie = "mieru_lang=" + a.dataset.lang + "; path=/; max-age=31536000; SameSite=Lax; Secure";
  }));

  /* ---------- release info: everything comes from the feed ---------- */
  const mb = n => Math.round(n / 1e6) + " MB";
  const pretty = v => v.replace(/-preview\.(\d+(?:\.\d+)*)$/, " Preview $1");
  // Which chip this Mac has, so nobody downloads the wrong build. Chromium says so
  // outright; Safari and Firefox always claim "Intel" in the user agent, so the GPU tells:
  // Apple silicon GPUs decode ASTC textures, Intel and AMD Mac GPUs don't.
  async function chip() {
    if (!/Macintosh|Mac OS X/.test(navigator.userAgent)) return null;
    try {
      const h = navigator.userAgentData && await navigator.userAgentData.getHighEntropyValues(["architecture"]);
      if (h && h.architecture === "arm") return "arm64";
      if (h && h.architecture === "x86") return "x64";
    } catch (_) {}
    try {
      const gl = document.createElement("canvas").getContext("webgl");
      if (!gl) return null;
      const info = gl.getExtension("WEBGL_debug_renderer_info");
      const gpu = info ? String(gl.getParameter(info.UNMASKED_RENDERER_WEBGL)) : "";
      if (/Apple M\d/i.test(gpu)) return "arm64";
      if (/Intel|AMD|Radeon|NVIDIA/i.test(gpu)) return "x64";
      return gl.getExtension("WEBGL_compressed_texture_astc") ? "arm64" : "x64";
    } catch (_) { return null; }
  }

  Promise.all([fetch(FEED, { cache: "no-cache" }).then(r => r.json()), chip()]).then(([{ latest: L }, mine]) => {
    const has = k => L.downloads && L.downloads[k];
    // Apple silicon when the chip is unknown; releases before 1.5.0 Preview 0.7 also had a universal file.
    const mineKey = mine && has("macos-" + mine) ? "macos-" + mine : null;
    const key = mineKey || (has("macos-arm64") ? "macos-arm64" : "macos-universal");
    const url = L.downloads[key], file = url.split("/").pop();
    const label = k => T["chip_" + k.replace("macos-", "")] || k;
    $$("[data-dmg]").forEach(a => a.href = url);
    $$("[data-dl-text]").forEach(e => e.textContent = key === "macos-universal"
      ? fill(T.download, { v: pretty(L.version) })
      : fill(T.dl_for, { chip: label(key) }) + " · " + pretty(L.version));
    $$("[data-arch]").forEach(e => e.textContent = key === "macos-universal" ? T.universal : label(key));
    // The other builds, one click away, under each download button.
    const others = ["macos-arm64", "macos-x64", "macos-universal"].filter(k => k !== key && has(k));
    if (others.length) $$(".actions").forEach(box => {
      if (!box.querySelector("[data-dmg]") || box.nextElementSibling?.classList.contains("alt")) return;
      const p = document.createElement("p");
      p.className = "alt mono";
      p.append(T.other_builds + " ");
      others.forEach((k, i) => {
        const a = Object.assign(document.createElement("a"), { href: L.downloads[k], textContent: label(k) });
        if (L.size && L.size[k]) a.title = mb(L.size[k]);
        if (i) p.append(" · ");
        p.append(a);
      });
      box.after(p);
    });
    $$("[data-version]").forEach(e => e.textContent = pretty(L.version));
    $$("[data-version-label]").forEach(e => e.textContent = fill(T.version, { v: pretty(L.version) }));
    const size = L.size && L.size[key];
    if (size) $$("[data-size]").forEach(e => e.textContent = mb(size));
    const min = fill(T.min, { m: (L.minMacOS || "11").replace(/\.0$/, "") });
    $$("[data-min]").forEach(e => e.textContent = min);
    $$("[data-meta]").forEach(e => e.textContent = [min, key === "macos-universal" ? T.universal : mineKey ? fill(T.chip_note, { chip: label(key) }) : label(key), size && mb(size)].filter(Boolean).join(" · "));
    // Notes come from the page's own release history; the feed's notes are Indonesian,
    // so a version the history does not know yet shows them only on the Indonesian page.
    const notes = T.notes[L.version] || (T.feedNotes && L.notes ? [L.notes.replace(/^Mieru [\d.]+:\s*/, "")] : null);
    if (notes) $$("[data-notes]").forEach(e => {
      e.replaceChildren(...notes.map(n => Object.assign(document.createElement("li"), { textContent: n })));
    });
    $$("[data-rel-version]").forEach(e => e.textContent = fill(T.relH3, { v: pretty(L.version) }));
    if (L.releasedAt) {
      const d = new Date(L.releasedAt).toLocaleDateString(T.locale, { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" });
      $$("[data-date]").forEach(e => e.textContent = fill(T.released, { d }));
    }
    const sha = L.sha256 && L.sha256[key];
    if (sha) $$("[data-sha]").forEach(e => e.textContent = sha);
    $$("[data-cmd]").forEach(e => e.textContent = "shasum -a 256 ~/Downloads/" + file);
  }).catch(() => {});

  document.querySelector("[data-copy]")?.addEventListener("click", e => {
    const t = document.querySelector("[data-sha]").textContent;
    navigator.clipboard.writeText(t).then(() => {
      e.target.textContent = T.copied;
      setTimeout(() => e.target.textContent = T.copy, 1600);
    });
  });

  /* ---------- entrances, once per element ---------- */
  const io = new IntersectionObserver(es => es.forEach(x => {
    if (x.isIntersecting) { x.target.classList.add("in"); io.unobserve(x.target); }
  }), { rootMargin: "0px 0px -8% 0px" });
  $$("[data-in]").forEach(el => (seek !== null || still) ? el.classList.add("in") : io.observe(el));

  /* ---------- enterprise request ---------- */
  $$("[data-enterprise]").forEach(form => {
    const status = form.querySelector("[data-status]");
    const button = form.querySelector("button[type=submit]");
    if (location.hash === "#sent") form.classList.add("sent");
    form.addEventListener("submit", async e => {
      e.preventDefault();
      if (!form.reportValidity()) return;
      const body = {};
      new FormData(form).forEach((v, k) => { if (k === "needs[]") (body.needs = body.needs || []).push(v); else body[k] = v; });
      const label = button.textContent;
      button.disabled = true; button.textContent = form.dataset.sending;
      status.textContent = ""; status.classList.remove("err");
      try {
        const r = await fetch(form.action, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
        if (!r.ok) throw new Error(String(r.status));
        form.classList.add("sent");
      } catch (_) {
        status.textContent = form.dataset.err; status.classList.add("err");
      } finally {
        button.disabled = false; button.textContent = label;
      }
    });
  });

  /* ---------- section index, current section ---------- */
  const marks = [...$$(".index a")], navs = [...$$(".bar nav a")];
  const secs = marks.map(a => document.getElementById(a.dataset.sec));
  const current = () => {
    if (!secs.length) return;
    const y = innerHeight * .45;
    let on = secs[0];
    secs.forEach(s => { if (s.getBoundingClientRect().top < y) on = s; });
    marks.forEach(a => a.classList.toggle("on", a.dataset.sec === on.id));
    navs.forEach(a => { if (a.dataset.nav) a.setAttribute("aria-current", a.dataset.nav === on.id); });
  };
  addEventListener("scroll", current, { passive: true }); current();

  /* ---------- ASCII field ---------- */
  const RAMP = " .,:;-=+*#%@";
  const N = RAMP.length - 1;
  const hash = (x, y) => { const s = Math.sin(x * 127.1 + y * 311.7) * 43758.5453; return s - Math.floor(s); };
  const clamp = v => v < 0 ? 0 : v > 1 ? 1 : v;
  const smooth = (a, b, v) => { const t = clamp((v - a) / (b - a)); return t * t * (3 - 2 * t); };

  // The Mieru mark, from assets/mieru-logo.svg (its own 512-unit space).
  const MARK = { cx: 255.5, cy: 258, w: 250, h: 200, draw(c) {
    c.fillStyle = c.strokeStyle = "#fff";
    c.lineWidth = 50; c.lineCap = "round";
    c.stroke(new Path2D("M158.5 199 A127.5 127.5 0 0 0 286 326.5"));
    const drop = new Path2D("M228.8 173.3 L341.8 205.7 A60 60 0 1 1 228.8 173.3 Z");
    c.lineWidth = 16; c.lineJoin = "round"; c.fill(drop); c.stroke(drop);
    c.beginPath(); c.arc(352, 288.5, 25.2, 0, Math.PI * 2); c.fill();
  }};

  function field(canvas, opts) {
    const ctx = canvas.getContext("2d");
    const st = { cols: 0, rows: 0, cw: 0, ch: 0, mask: null, lens: null, last: -1e9, t: 0 };

    function layout() {
      const dpr = Math.min(devicePixelRatio || 1, 2);
      const w = canvas.clientWidth, h = canvas.clientHeight;
      if (!w || !h) return false;
      canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      const fs = opts.font(w);
      ctx.font = `500 ${fs}px "Geist Mono", ui-monospace, Menlo, monospace`;
      ctx.textBaseline = "top";
      st.cw = ctx.measureText("M").width; st.ch = Math.round(fs * 1.18);
      st.cols = Math.floor(w / st.cw); st.rows = Math.floor(h / st.ch);
      st.ox = (w - st.cols * st.cw) / 2; st.oy = (h - st.rows * st.ch) / 2;
      // Supersampled mask, one value per character cell (cells are taller than wide).
      const S = 4, m = document.createElement("canvas");
      m.width = st.cols * S; m.height = st.rows * S;
      const mc = m.getContext("2d");
      opts.mask(mc, st.cols * st.cw, st.rows * st.ch, S / st.cw, S / st.ch);
      const px = mc.getImageData(0, 0, m.width, m.height).data;
      st.mask = new Float32Array(st.cols * st.rows);
      for (let y = 0; y < st.rows; y++) for (let x = 0; x < st.cols; x++) {
        let a = 0;
        for (let j = 0; j < S; j++) for (let i = 0; i < S; i++) a += px[((y * S + j) * m.width + x * S + i) * 4 + 3];
        st.mask[y * st.cols + x] = a / (S * S * 255);
      }
      return true;
    }

    function frame(T) {
      st.t = T;
      const { cols, rows, cw, ch, mask } = st;
      if (!mask) return;
      const w = canvas.clientWidth, h = canvas.clientHeight;
      ctx.clearRect(0, 0, w, h);
      const s = T / 1000, ccx = cols / 2, ccy = rows / 2, R = opts.lensR(w);
      // lens: the pointer, or a slow path over the mark when nobody is pointing
      let lx, ly;
      if (st.lens && T - st.last < 2600) { lx = st.lens.x; ly = st.lens.y; }
      else if (!opts.autoLens) { lx = ly = -1e5; }
      else { lx = w * (.5 + .22 * Math.sin(s * .45)); ly = h * (.5 + .2 * Math.sin(s * .7 + 1.3)); }
      const reveal = opts.reveal ? s : 99;
      for (let y = 0; y < rows; y++) {
        const py = st.oy + y * ch;
        for (let x = 0; x < cols; x++) {
          const m = mask[y * cols + x], px = st.ox + x * cw, hsh = hash(x, y);
          // background: drifting grain, sparse
          const n = .5 + .5 * Math.sin(x * .07 + y * .05 + s * .9 + Math.sin(y * .09 - s * .4 + x * .03) * 1.6);
          const twinkle = hash(x + Math.floor(s * 3), y);
          let bg = hsh > .55 ? n * n * n * .30 * (.4 + .6 * twinkle) : 0;
          // mark: arrives from the centre outwards, with grain, then breathes
          const dist = Math.hypot((x - ccx) / cols, (y - ccy) / rows * .55);
          const p = smooth(0, 1, (reveal * .85 - .2 - dist * 1.6 - hsh * .45) / .6);
          let mk = m > .5 ? .74 + .14 * Math.sin(x * .3 + y * .45 - s * 2.4) + .12 * hsh : m * 1.2;
          // lens: sharp and bright inside, grain removed
          const dl = Math.hypot(px + cw / 2 - lx, py + ch / 2 - ly);
          const L = 1 - smooth(R * .35, R, dl);
          mk = mk * (1 - L) + (m > .5 ? 1 : m * 1.4) * L;
          bg *= 1 - L * .85;
          let v = bg * (1 - p * m) + mk * p;
          if (L > 0 && m < .05) v = Math.max(v, L * .09 * (hsh > .7 ? 1 : 0));
          v = clamp(v);
          const k = Math.round(v * N);
          if (!k) continue;
          ctx.globalAlpha = .18 + .82 * v;
          ctx.fillStyle = L > .5 && m > .5 ? "#ffffff" : "#f2f1ee";
          ctx.fillText(RAMP[k], px, py);
        }
      }
      ctx.globalAlpha = 1;
    }

    const host = canvas.parentElement;
    const move = e => {
      const r = canvas.getBoundingClientRect();
      st.lens = { x: e.clientX - r.left, y: e.clientY - r.top }; st.last = st.t || 0;
      if (!running) frame(st.t || 99999);
    };
    host.addEventListener("pointermove", move);
    host.addEventListener("pointerdown", move);
    host.addEventListener("pointerleave", () => { st.last = -1e9; if (!running) frame(st.t || 99999); });

    let running = false, visible = true, raf = 0, start = 0, prev = 0;
    const FPS = 24;
    function loop(now) {
      raf = requestAnimationFrame(loop);
      if (!start) start = now;
      if (now - prev < 1000 / FPS) return;
      prev = now; frame(now - start);
    }
    function play() { if (!running && visible) { running = true; raf = requestAnimationFrame(loop); } }
    function stop() { running = false; cancelAnimationFrame(raf); }
    new IntersectionObserver(([e]) => { visible = e.isIntersecting; if (opts.animate) visible ? play() : stop(); }).observe(canvas);

    function init() {
      if (!layout()) return;
      if (seek !== null) frame(parseFloat(seek));
      else if (!opts.animate) frame(99999);
      else play();
    }
    let rt; addEventListener("resize", () => { clearTimeout(rt); rt = setTimeout(() => { layout(); if (!running) frame(st.t || 99999); }, 120); });
    return { init };
  }

  const heroCanvas = document.getElementById("ascii");
  const hero = heroCanvas && field(heroCanvas, {
    animate: seek === null && !still, reveal: !still, autoLens: !still,
    font: w => w < 520 ? 9 : 11,
    lensR: w => Math.max(70, w * .16),
    mask(c, W, H, sx, sy) {
      const fit = Math.min(W * .74 / MARK.w, H * .78 / MARK.h);
      c.setTransform(fit * sx, 0, 0, fit * sy, (W / 2 - MARK.cx * fit) * sx, (H / 2 - MARK.cy * fit) * sy);
      MARK.draw(c);
    }
  });

  const word = field(document.getElementById("wordc"), {
    animate: false, reveal: false, autoLens: false,
    font: w => w < 520 ? 7 : 10,
    lensR: w => Math.max(60, w * .09),
    mask(c, W, H, sx, sy) {
      c.setTransform(sx, 0, 0, sy, 0, 0);
      let size = H * .9;
      c.font = `800 ${size}px Archivo, system-ui, sans-serif`;
      const tw = c.measureText("Mieru").width;
      size = Math.min(size, size * (W * .94) / tw);
      c.font = `800 ${size}px Archivo, system-ui, sans-serif`;
      c.textAlign = "center"; c.textBaseline = "middle"; c.fillStyle = "#fff";
      c.fillText("Mieru", W / 2, H * .53);
    }
  });

  const touch = matchMedia("(hover: none)").matches;
  const hint = document.querySelector("[data-lens-hint]");
  if (touch && hint) hint.textContent = T.touch;
  document.fonts.ready.then(() => { hero && hero.init(); word.init(); window.__ready = true; });
})();
