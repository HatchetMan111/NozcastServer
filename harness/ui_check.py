#!/usr/bin/env python3
"""Playwright-UI-Check für Nozcast (Live-Instanz).

Prüft Login, Kernrouten (/ bis /systeme), horizontale Überläufe auf Mobile
(320–430 px), Tablet (768 px) und Desktop (1024–1920 px), Input-Schriftgrößen,
Touch-Ziele, PWA-Bausteine (Manifest, Icons, Apple-Touch-Icon, Service-Worker-
Status), Browser-Konsole/Netzwerk (404/5xx) und erzeugt Screenshots.

Die Web-UI stammt unverändert aus dem Upstream-Binary (htmx, eingebettet);
Abweichungen von unseren UI-Regeln (z. B. Input-Schriftgröße < 16 px, kein
Service Worker → online-only) werden als WARN/Notiz ausgegeben und im README
dokumentiert. Harte Fehler (Login, Überlauf, 404/5xx, fehlende PWA-Dateien)
führen zu Exit 1.

Aufruf:
  python3 harness/ui_check.py --url http://localhost:18080 \
      --user admin --password '…' --screenshots-dir /tmp/nozcast-ui \
      --write-preview-dir docs
"""
from __future__ import annotations

import argparse
import json
import sys
import urllib.request
from pathlib import Path

from playwright.sync_api import sync_playwright

MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
TABLET_WIDTHS = [768]
DESKTOP_WIDTHS = [1024, 1280, 1440, 1920]
ROUTES = ["/", "/bibliotheque", "/chercher", "/explorer", "/file", "/playlists",
          "/dossiers", "/historique", "/boite", "/signets", "/statistiques",
          "/reglages", "/telechargements", "/systeme", "/utilisateurs",
          "/podcasts/ajouter"]

OVERFLOW_JS = """
() => {
  const w = window.innerWidth;
  const doc = document.documentElement;
  const body = document.body;
  window.scrollTo(200, 0);
  const scrollX = window.scrollX;
  window.scrollTo(0, 0);
  const bad = [];
  for (const el of document.querySelectorAll('button, input, select, textarea, a, h1, h2, h3, p, table, .card, [role=dialog]')) {
    const style = getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden') continue;
    const rect = el.getBoundingClientRect();
    if (rect.width === 0 || rect.height === 0) continue;
    let p = el.parentElement, allowed = false;
    while (p) {
      const ps = getComputedStyle(p);
      if (['auto', 'scroll'].includes(ps.overflowX) && p.scrollWidth > p.clientWidth) { allowed = true; break; }
      if (['hidden', 'clip'].includes(ps.overflowX)) { allowed = true; break; }
      p = p.parentElement;
    }
    if (allowed) continue;
    if (rect.right > w + 1 || rect.left < -1) {
      bad.push({tag: el.tagName.toLowerCase(), cls: String(el.className || '').slice(0, 40),
                text: (el.textContent || '').trim().slice(0, 40),
                left: Math.round(rect.left), right: Math.round(rect.right)});
    }
  }
  return {
    innerWidth: w, docScrollWidth: doc.scrollWidth, bodyScrollWidth: body.scrollWidth,
    scrollX, overflowX: getComputedStyle(doc).overflowX,
    overscrollX: getComputedStyle(body).overscrollBehaviorX,
    bad: bad.slice(0, 8)
  };
}
"""

CONTROLS_JS = """
() => {
  const out = {inputs: [], smallButtons: [], buttons: []};
  for (const el of document.querySelectorAll('input, select, textarea')) {
    const style = getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden') continue;
    const rect = el.getBoundingClientRect();
    if (rect.width === 0 || rect.height === 0) continue;
    if (el.type === 'checkbox' || el.type === 'radio') continue;
    out.inputs.push({type: el.type, id: el.id, name: el.name, fs: parseFloat(style.fontSize),
                     placeholder: (el.placeholder || '').slice(0, 30)});
  }
  for (const el of document.querySelectorAll('button, input[type=submit], [role=button]')) {
    const style = getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden') continue;
    const rect = el.getBoundingClientRect();
    if (rect.width === 0 || rect.height === 0) continue;
    const label = (el.innerText || el.getAttribute('aria-label') || '').trim().slice(0, 30);
    out.buttons.push({label, w: Math.round(rect.width), h: Math.round(rect.height)});
    if (rect.height < 39.5 || rect.width < 39.5) out.smallButtons.push({label, w: Math.round(rect.width), h: Math.round(rect.height)});
  }
  return out;
}
"""


def fetch(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "nozcast-ui-check/1.0"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return resp.status, resp.headers.get("Content-Type", ""), resp.read()


class Checker:
    def __init__(self):
        self.failed = 0
        self.passed = 0
        self.warnings = 0

    def ok(self, name: str, cond: bool, detail: str = ""):
        if cond:
            self.passed += 1
            print(f"PASS: {name}")
        else:
            self.failed += 1
            print(f"FAIL: {name}" + (f" – {detail}" if detail else ""))

    def warn(self, name: str, cond: bool, detail: str = ""):
        if cond:
            self.passed += 1
            print(f"PASS: {name}")
        else:
            self.warnings += 1
            print(f"WARN: {name}" + (f" – {detail}" if detail else ""))


def login(page, url: str, user: str, password: str) -> bool:
    page.goto(url.rstrip("/") + "/", wait_until="networkidle")
    if "/connexion" in page.url or page.locator("input[name=nom]").count() > 0:
        page.fill("input[name=nom]", user)
        page.fill("input[name=mot_de_passe]", password)
        page.click("form button")
        page.wait_for_load_state("networkidle")
        page.wait_for_timeout(800)
    return "/connexion" not in page.url and "/bienvenue" not in page.url


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--user", default="admin")
    ap.add_argument("--password", required=True)
    ap.add_argument("--screenshots-dir", default="")
    ap.add_argument("--write-preview-dir", default="")
    args = ap.parse_args()

    base = args.url.rstrip("/")
    shot_dir = Path(args.screenshots_dir) if args.screenshots_dir else None
    if shot_dir:
        shot_dir.mkdir(parents=True, exist_ok=True)
    preview_dir = Path(args.write_preview_dir) if args.write_preview_dir else None
    if preview_dir:
        preview_dir.mkdir(parents=True, exist_ok=True)

    C = Checker()

    # ── PWA-/HTTP-Bausteine ────────────────────────────────────────────────
    status, ctype, body = fetch(base + "/healthz")
    C.ok("Health-Endpoint 200 JSON", status == 200 and b'"status":"ok"' in body, f"{status} {ctype}")
    status, ctype, body = fetch(base + "/manifest.webmanifest")
    C.ok("Manifest 200 application/manifest+json", status == 200 and "manifest" in ctype, f"{status} {ctype}")
    manifest = json.loads(body.decode("utf-8"))
    for key in ("name", "short_name", "start_url", "display", "theme_color", "background_color"):
        C.ok(f"Manifest-Feld {key}", bool(manifest.get(key)), str(manifest.get(key)))
    C.ok("Manifest display=standalone", manifest.get("display") == "standalone", str(manifest.get("display")))
    icon_sizes = {i.get("sizes") for i in manifest.get("icons", [])}
    C.ok("Manifest Icons 192x192 + 512x512", {"192x192", "512x512"} <= icon_sizes, str(icon_sizes))
    for icon in manifest.get("icons", []):
        src = icon.get("src", "")
        st, ct, data = fetch(base + src)
        expect_png = src.endswith(".png")
        ok = st == 200 and len(data) > 500 and (not expect_png or "image/png" in ct)
        C.ok(f"Icon {src} 200 ({ct.split(';')[0]})", ok, f"{st} {ct} {len(data)}B")
    # apple-touch-icon: Upstream verlinkt icon-512.png aus dem Layout
    st, ct, data = fetch(base + "/connexion")
    html = data.decode("utf-8", "replace")
    C.ok("apple-touch-icon im HTML verlinkt", "apple-touch-icon" in html)
    C.ok("Manifest im HTML verlinkt", 'rel="manifest"' in html)
    C.ok("viewport-fit=cover im viewport-Meta", "viewport-fit=cover" in html)
    C.ok("theme-color Meta (#12100D)", 'name="theme-color"' in html)

    with sync_playwright() as p:
        browser = p.chromium.launch()

        # ── Login-Seite (Desktop + Mobile) ─────────────────────────────────
        ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="en-US")
        page = ctx.new_page()
        page.goto(base + "/", wait_until="networkidle")
        C.ok("Login-Seite erscheint (/connexion)", "/connexion" in page.url, page.url)
        metas = page.evaluate("""() => ({
            viewport: (document.querySelector('meta[name=viewport]')||{}).content || '',
            themeColor: (document.querySelector('meta[name=theme-color]')||{}).content || '',
            appleCapable: (document.querySelector('meta[name="apple-mobile-web-app-capable"]')||{}).content || '',
            appleTitle: (document.querySelector('meta[name="apple-mobile-web-app-title"]')||{}).content || '',
            manifestLink: (document.querySelector('link[rel=manifest]')||{}).href || ''
        })""")
        C.ok("Viewport-Meta vorhanden", "width=device-width" in metas["viewport"], metas["viewport"])
        C.warn("Viewport mit viewport-fit=cover", "viewport-fit=cover" in metas["viewport"], metas["viewport"])
        C.warn("theme-color Meta", bool(metas["themeColor"]), metas["themeColor"])
        C.warn("Manifest verlinkt", bool(metas["manifestLink"]), metas["manifestLink"])
        C.warn("Apple mobile-web-app-capable Meta", bool(metas["appleCapable"]), "Upstream liefert nur apple-touch-icon")
        C.warn("Apple mobile-web-app-title Meta", bool(metas["appleTitle"]), "Upstream-UI")
        if shot_dir:
            page.screenshot(path=str(shot_dir / "login-desktop.png"))

        login_ok = login(page, base, args.user, args.password)
        C.ok("Login mit Admin-Konto", login_ok, page.url)
        C.ok("Landet auf / (Startseite)", page.url.rstrip("/") == base, page.url)
        sw_regs = page.evaluate("() => navigator.serviceWorker ? navigator.serviceWorker.getRegistrations().then(r => r.length) : -1")
        C.warn("Service Worker registriert (PWA-Offline)", sw_regs > 0,
               f"Upstream liefert keinen SW → online-only, {sw_regs} Registrierungen")
        print(f"INFO: registrierte Service Worker: {sw_regs} (Upstream-UI ist online-only)")

        # Podcast-Link für Route-Test (falls Demo-Daten vorhanden)
        page.goto(base + "/bibliotheque", wait_until="networkidle")
        routes = list(ROUTES)
        pod = page.evaluate("""() => {
            const a = [...document.querySelectorAll('a[href^="/podcasts/"]')].find(x => /\\/podcasts\\/\\d+$/.test(x.getAttribute('href')));
            return a ? a.getAttribute('href') : '';
        }""")
        if pod:
            routes.append(pod)

        # ── Mobile: Überläufe, Inputs, Touch-Ziele ─────────────────────────
        mobile_fail = []
        input_issues = {}
        small_buttons = []
        clip_ok = True
        for w in MOBILE_WIDTHS:
            c = browser.new_context(viewport={"width": w, "height": 800}, is_mobile=True,
                                    has_touch=True, device_scale_factor=3, locale="en-US")
            pg = c.new_page()
            if not login(pg, base, args.user, args.password):
                mobile_fail.append(f"{w}: Login fehlgeschlagen")
                c.close()
                continue
            for route in routes:
                pg.goto(base + route, wait_until="networkidle")
                pg.wait_for_timeout(350)
                r = pg.evaluate(OVERFLOW_JS)
                if r["docScrollWidth"] > r["innerWidth"] or r["bodyScrollWidth"] > r["innerWidth"] or r["scrollX"] != 0:
                    mobile_fail.append(f"{w}px {route}: scrollWidth={r['docScrollWidth']} inner={r['innerWidth']} scrollX={r['scrollX']}")
                if r["bad"]:
                    mobile_fail.append(f"{w}px {route}: Überläufer {r['bad'][:2]}")
                if r["overflowX"] not in ("clip", "hidden") or r["overscrollX"] == "auto":
                    clip_ok = False
                ctl = pg.evaluate(CONTROLS_JS)
                for inp in ctl["inputs"]:
                    if inp["fs"] < 16:
                        input_issues.setdefault(w, []).append((route, inp))
                for b in ctl["smallButtons"]:
                    small_buttons.append((w, route, b))
            c.close()
        C.ok("Mobile 320–430 px: kein horizontales Scrollen/Überlauf", not mobile_fail, "; ".join(mobile_fail[:4]))
        C.warn("Mobile Inputs >= 16 px (iOS-Zoom)", not input_issues,
               f"{sum(len(v) for v in input_issues.values())} Verstöße (Upstream-UI)")
        C.warn("Mobile Touch-Ziele >= 40 px", not small_buttons,
               f"{len(small_buttons)} kleine Controls (Upstream-UI)")
        C.warn("html overflow-x: clip + body overscroll-behavior-x: none", clip_ok,
               "Upstream-CSS setzt das nicht explizit")

        # ── Tablet/Desktop: Überläufe + Layout ─────────────────────────────
        desktop_fail = []
        for w in TABLET_WIDTHS + DESKTOP_WIDTHS:
            c = browser.new_context(viewport={"width": w, "height": 900}, locale="en-US")
            pg = c.new_page()
            if not login(pg, base, args.user, args.password):
                desktop_fail.append(f"{w}: Login fehlgeschlagen")
                c.close()
                continue
            if w >= 1024:
                nav_visible = pg.evaluate("""() => {
                    const n = document.querySelector('#nav');
                    if (!n) return false;
                    const r = n.getBoundingClientRect();
                    return r.width > 0 && getComputedStyle(n).visibility !== 'hidden';
                }""")
                if not nav_visible:
                    desktop_fail.append(f"{w}: Navigation nicht sichtbar")
            for route in routes:
                pg.goto(base + route, wait_until="networkidle")
                pg.wait_for_timeout(250)
                r = pg.evaluate(OVERFLOW_JS)
                if r["docScrollWidth"] > r["innerWidth"] or r["scrollX"] != 0 or r["bad"]:
                    desktop_fail.append(f"{w}px {route}: sw={r['docScrollWidth']} iw={r['innerWidth']} bad={r['bad'][:1]}")
            c.close()
        C.ok("Desktop/Tablet 768–1920 px: kein Überlauf, Navigation sichtbar", not desktop_fail, "; ".join(desktop_fail[:4]))

        # ── Screenshots + Konsolen-/Netzwerkcheck (1440) ───────────────────
        ctx_shot = browser.new_context(viewport={"width": 1440, "height": 900}, locale="en-US")
        pg = ctx_shot.new_page()
        console_errors, bad_responses = [], []
        pg.on("console", lambda m: console_errors.append(m.text[:160]) if m.type == "error" else None)
        pg.on("pageerror", lambda e: console_errors.append("pageerror: " + str(e)[:160]))
        pg.on("response", lambda r: bad_responses.append(f"{r.status} {r.url}") if r.status >= 400 else None)
        login(pg, base, args.user, args.password)
        console_errors.clear()
        bad_responses.clear()
        for route, name in (("/", "home"), (pod or "/bibliotheque", "podcast"),
                            ("/bibliotheque", "library"), ("/reglages", "settings"),
                            ("/systeme", "system"), ("/explorer", "explorer")):
            if route.startswith("/podcasts/") and not pod:
                continue
            pg.goto(base + route, wait_until="networkidle")
            pg.wait_for_timeout(700)
            if shot_dir:
                pg.screenshot(path=str(shot_dir / f"{name}-1440.png"))
            if route == "/" and preview_dir:
                pg.screenshot(path=str(preview_dir / "preview.png"))
        C.ok("Keine 404/5xx-Antworten nach Login", not bad_responses, "; ".join(bad_responses[:3]))
        C.warn("Keine JS-Fehler in der Konsole (nach Login)", not console_errors, "; ".join(console_errors[:2]))

        # 768 / 390 / 320 Screenshots + Preview Mobile
        for w, h, name, mobile in ((768, 900, "home-768.png", False),
                                   (390, 844, "home-390.png", True),
                                   (320, 700, "home-320.png", True)):
            c = browser.new_context(viewport={"width": w, "height": h},
                                    is_mobile=mobile, has_touch=mobile,
                                    device_scale_factor=2 if mobile else 1, locale="en-US")
            p2 = c.new_page()
            login(p2, base, args.user, args.password)
            p2.goto(base + "/", wait_until="networkidle")
            p2.wait_for_timeout(900)
            if shot_dir:
                p2.screenshot(path=str(shot_dir / name))
            if w == 390 and preview_dir:
                p2.screenshot(path=str(preview_dir / "preview-mobile.png"))
            c.close()

        # ── Offline-Verhalten (online-only, Upstream ohne SW) ──────────────
        c = browser.new_context(viewport={"width": 390, "height": 844}, locale="en-US")
        p2 = c.new_page()
        login(p2, base, args.user, args.password)
        c.set_offline(True)
        offline_ok = False
        try:
            p2.goto(base + "/", wait_until="domcontentloaded", timeout=8000)
            body_text = p2.inner_text("body")
            offline_ok = "Nozcast" in body_text or "offline" in body_text.lower() or "server" in body_text.lower()
        except Exception as exc:  # noqa: BLE001
            print(f"INFO: Offline-Reload ohne SW erwartungsgemäß Fehlerseite des Browsers ({str(exc)[:80]})")
        finally:
            c.set_offline(False)
            c.close()
        C.warn("Offline-Meldung statt weißer Seite (ohne SW)", offline_ok,
               "online-only: Upstream liefert keinen Service Worker, Browser zeigt Offline-Fehlerseite")

        browser.close()

    print(f"\nGesamt: {C.passed} Checks bestanden, {C.failed} Fehler, {C.warnings} Warnungen (Upstream-UI)")
    if C.failed:
        print("ERGEBNIS: FEHLGESCHLAGEN")
        return 1
    print("ERGEBNIS: GRUEN")
    return 0


if __name__ == "__main__":
    sys.exit(main())
