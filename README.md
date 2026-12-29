# 🎙️ Nozcast-Proxmox

**Installer-Repo:** [github.com/HatchetMan111/NozcastServer](https://github.com/HatchetMan111/NozcastServer) · **Upstream:** [Antemeri/nozcast](https://github.com/Antemeri/nozcast) (MIT)

**Dein eigener Podcast-Server auf Proxmox: ein schlanker LXC-Container für Nozcast – Abos per RSS/Apple Podcasts/OPML, automatische Downloads in lesbare Ordner, Web-Player, Suche und Android-App. Ein einzelnes statisches Go-Programm mit eingebetteter Web-UI und SQLite – kein Docker, keine externe Datenbank.**

![Vorschaubild der Web-UI von Nozcast](docs/preview.png)

<details>
<summary>Mobile Ansicht (390×844)</summary>

![Mobile Ansicht der Nozcast-Web-UI](docs/preview-mobile.png)

</details>

Installer für [Antemeri/nozcast](https://github.com/Antemeri/nozcast) als unprivilegierten Proxmox-LXC. Das Script lädt den Quellcode des aktuellen Server-Releases (`server-vX.Y.Z`), baut das statische Binary mit der von `go.mod` verlangten Go-Toolchain (offiziell von `go.dev/dl`, SHA-256 gegen die go.dev-JSON geprüft) direkt im Container, richtet einen gehärteten systemd-Dienst ein, legt das erste Admin-Konto an und verifiziert die Web-UI.

| | |
|---|---|
| **Container** | Debian 13 (Fallback 12), unprivileged, 2 vCPU · 2048 MB RAM · 2048 MB Swap · 16 GB Disk (Default) |
| **Dienst** | `/usr/local/bin/nozcast` als systemd-Service `nozcast`, Web-UI/API auf Port **8080** |
| **Build** | Quellcode vom Tag `server-v*` + Go-Toolchain passend zu `go.mod` (z. Z. 1.27.5), `CGO_ENABLED=0`, `-trimpath`, `-ldflags "-s -w -X main.version=<version>"`; Toolchain + Modulcache werden danach entfernt |
| **Daten** | `/var/lib/nozcast/data` (SQLite + tägliche Backups), `/var/lib/nozcast/downloads` (Podcasts als normale Ordner/Jahr) |
| **Config** | `/etc/nozcast/nozcast.env` (0600, Besitzer `nozcast`) |
| **Sicherheit** | Unprivileged LXC, eigener Systemuser `nozcast`, gehärtete systemd-Unit, LAN/VPN only |
| **Modi** | Install / `--update` / `--status` / `--uninstall` / `--debug` |

---

## Inhaltsverzeichnis

- [Schnellstart](#schnellstart)
- [Was ist Nozcast?](#was-ist-nozcast)
- [Ressourcen](#ressourcen)
- [Optionen](#optionen)
- [Wie der Installer arbeitet](#wie-der-installer-arbeitet)
- [Erste Schritte nach der Installation](#erste-schritte-nach-der-installation)
- [Konfiguration](#konfiguration)
- [Update, Status, Deinstallieren](#update-status-deinstallieren)
- [Speicherplatz & Backups](#speicherplatz--backups)
- [Android-App](#android-app)
- [Sicherheit & Zugriff von außen](#sicherheit--zugriff-von-außen)
- [UI, Mobile & PWA/Offline](#ui-mobile--pwaoffline)
- [Bekannte Stolpersteine (LXC)](#bekannte-stolpersteine-lxc)
- [Tests & Live-Nachweis](#tests--live-nachweis)
- [Lizenzhinweise](#lizenzhinweise)

---

## Schnellstart

Auf dem Proxmox-VE-Host als root (Proxmox 8/9, x86_64 oder arm64):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)"
```

Der Installer fragt nach Container-ID, CPU, RAM, Disk, Port, unprivileged, optional statischer IP und Root-Passwort (Enter = Defaults). Ohne Rückfragen (Automation):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)" -- --non-interactive
```

Mit eigener Disk-Größe, statischer IP und anderem Port (Optionen hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)" \
  -- --id 210 --rootfs 50 --ip 192.168.1.50/24 --gateway 192.168.1.1 --port 8080
```

Am Ende zeigt der Installer die **URL** (`http://<CT-IP>:8080`), die **Nozcast-Zugangsdaten (Admin-Benutzer + Passwort)** und das Container-Root-Passwort. Das erste Admin-Konto legt der Installer automatisch per `nozcast password admin` an (Passwort erscheint **einmal** in der Zusammenfassung); mit `--no-admin` überspringst du das und legst das Konto beim ersten Web-Besuch selbst an.

> **Hinweis zur Storage-Wahl:** Der Installer bevorzugt einen Thin-Pool (`lvmthin`/`zfspool`/`btrfs`), aber nur wenn nach der Wunsch-Disk mindestens 25 % (min. 5 GB) frei bleiben. Sonst nimmt er einen `dir`/`lvm`-Storage mit genug Platz. Hat keiner genug, bricht er **vor** `pct create` ab. Mit `--storage NAME` überschreibst du die Wahl.

---

## Was ist Nozcast?

Nozcast ist ein selbstgehosteter Podcast-Server mit Android-App, der jedes abonnierte Podcast-Abo lokal speichert:

- **Abo & Download:** RSS-Feeds verfolgen, Episoden im Hintergrund herunterladen (Queue, Resume, Retries), pro Podcast automatisch/manuell/nur streamen; Hinzufügen per RSS-URL, Apple-Podcasts-Seite, Website oder OPML-Import.
- **Dateien bleiben lesbar:** `downloads/<podcast>/<jahr>/<datum> - <titel>.mp3` + `.json`, `podcast.json`, `cover.jpg`, `feed-snapshots/`. Die Datenbank kann aus dem Ordner neu aufgebaut werden.
- **Nichts wird gelöscht** außer man aktiviert pro Podcast „N neueste behalten" **und** `NOZCAST_AUTO_DELETE=true`.
- **Web-Player:** Wiedergabe fortsetzen, Sleep-Timer, Queue, Playlists (Drag & Drop), Geschwindigkeit + Intro/Outro-Skip pro Podcast, Kapitel (Podcasting 2.0 + MP3/MP4), Transkripte, klickbare Timestamps, Lesezeichen mit Markdown-Export, History, Inbox, Ordner.
- **Mehrere Personen:** Admin/Member mit eigenen Fortschritten, Favoriten, Ordnern, Queue, Playlists, Statistiken.
- **Suche:** SQLite FTS5 über Titel/Beschreibungen/Transkripte; Discovery über Apple Podcasts, fyyd und optional Podcast Index, Charts + Vorschau.
- **Betrieb:** ein statisches Go-Binary, SQLite (pure Go, kein CGO), eingebettete htmx-Web-UI, tägliche DB-Backups, OpenAPI-REST-API, Feed-Ausfall-Warnung (optional ntfy-Webhook), Admin-Systemseite.
- **Upstream-Doku:** [README](https://github.com/Antemeri/nozcast) · [docs/operations.md](https://github.com/Antemeri/nozcast/blob/main/docs/operations.md)

> Upstream beschreibt sich als „vibe-coded" (jung, französisch/englische UI). Backups und etwas Vorsicht bei Internet-Exposition sind angebracht.

---

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (wenige Podcasts, manuelle Downloads) | 1 | 1024 MB | 16 GB |
| mittel (Standard: automatische Downloads, Web-Player) | 2 | 2048 MB | 16–32 GB + Podcasts |
| intensiv (große Archiv-Downloads, viele Nutzer) | 2–4 | 4096 MB | 50 GB+ |

Die **Default-Disk von 16 GB** reicht für Debian + Binary (~1,3 GB belegt nach dem Build) plus einige GB Podcasts. Downloads wachsen mit – `pct resize <CTID> rootfs +50G` vergrößert jederzeit. **Der Build braucht einmalig ca. 1 GB freien Platz + 2 GB RAM** (modernc.org/sqlite); danach bleibt ein ~25 MB großes Binary.

`NOZCAST_MIN_FREE_GB` steht im Installer auf **2** (Upstream-Default 10): Bei einer 16-GB-Disk wären sonst sofort alle Downloads pausiert. Mit größerer Disk kannst du den Wert in `/etc/nozcast/nozcast.env` erhöhen (z. B. 10) und `systemctl restart nozcast` ausführen.

---

## Optionen

Alle Optionen kommen **hinter das schließende Anführungszeichen** des One-Liners (der Installer fängt das `$0`-Verhalten von `bash -c` ab, `--` ist optional):

| Option | Default | Bedeutung |
|---|---|---|
| `--id ID` | nächste freie (`pvesh nextid`) | Container-ID |
| `--hostname NAME` | `nozcast` | Container-Hostname |
| `--storage NAME` | automatisch | Storage für `rootfs` |
| `--template-storage NAME` | `local` | Storage für das LXC-Template |
| `--rootfs GB` | `16` | Disk-Größe in GB (min. 8) |
| `--cores N` | `2` | vCPUs |
| `--memory MB` | `2048` | RAM in MB |
| `--swap MB` | `2048` | Swap in MB |
| `--bridge BR` | `vmbr0` | Netzwerk-Bridge |
| `--ip CIDR` | `dhcp` | statische IP, z. B. `192.168.1.50/24` |
| `--gateway GW` | – | Gateway (Pflicht bei `--ip`) |
| `--password PW` | generiert | Root-Passwort des Containers |
| `--port PORT` | `8080` | Web-UI/API-Port |
| `--tz ZONE` | Host-Zeitzone, sonst `Europe/Berlin` | Zeitzone |
| `--version X.Y.Z` | neuestes `server-v*` Tag | Nozcast-Release pinnen |
| `--admin-user NAME` | `admin` | Benutzername des ersten Admin-Kontos |
| `--no-admin` | – | kein Konto automatisch anlegen (Web-UI fragt) |
| `--min-free-gb N` | `2` | `NOZCAST_MIN_FREE_GB` (Downloads pausieren unter N GB frei) |
| `--explore-countries CC` | `de` | Länder der Explore-Charts (`de,at,ch` …) |
| `--privileged` | unprivileged | privileged Container (nicht empfohlen) |
| `--force` | – | vorhandenen Container gleichen Hostnamens löschen + neu anlegen |
| `--yes` / `-y` | – | Rückfragen überspringen |
| `--non-interactive` | – | keine Rückfragen (Automation, nutzt Defaults + Env-Variablen) |
| `--update` | – | Nozcast im bestehenden Container neu bauen/aktualisieren |
| `--status` | – | Container-, Service-, Versions- und Health-Status |
| `--uninstall` | – | Container stoppen + löschen (Daten weg; braucht `--yes` oder „ja") |
| `--debug` | – | vollständiges `bash -x`-Trace |

**Umgebungsvariablen** (Alternativ zu Optionen, besonders für `--non-interactive`): `CTID`, `CPU`, `RAM`, `DISK`, `SWAP`, `BRIDGE`, `STATIC_IP`, `GATEWAY`, `STORAGE`, `TEMPLATE_STORAGE`, `CT_PASSWORD`, `PORT`/`APP_PORT`, `TZ_NAME`, `NOZCAST_VERSION`, `ADMIN_USER`, `MIN_FREE_GB`, `EXPLORE_COUNTRIES`, `UNPRIV`.

---

## Wie der Installer arbeitet

1. **Vorflug:** prüft root, `pct`, freie CT-ID (gegen `pct` **und** `qm`), Storage-Platz inkl. Reserve.
2. **Template:** `pveam update`, dann Debian 13 (Fallback 12) passend zur Host-Architektur (`amd64`/`arm64`), lädt es bei Bedarf in `local` und prüft die Vol-ID über `pveam list`.
3. **Container:** `pct create` mit `--hostname nozcast`, `--rootfs <storage>:<size>`, `--unprivileged 1`, `--features nesting=1,keyctl=1`, `--onboot 1`, `--start 1`; setzt `onboot` explizit nach und verifiziert es.
4. **Netzwerk:** wartet auf Start + IPv4 (DHCP) und prüft die DNS-Auflösung (2×; bei Defekt automatischer Nameserver-Fallback, gegen DHCP-Überschreiben geschützt).
5. **Im Container (idempotent):**
   - installiert fehlende Basis-Pakete mit apt-Lock-Retry (`ca-certificates`, `curl`, `git`, `jq`),
   - legt Systemuser `nozcast` und `/var/lib/nozcast/{data,downloads}` an,
   - ermittelt das neueste `server-v*`-Tag per `git ls-remote` (oder `--version`),
   - klont den Quellcode, liest die Go-Version aus `go.mod`, lädt die passende Toolchain von `go.dev/dl`, prüft die **SHA-256** gegen `https://go.dev/dl/?mode=json&include=all`,
   - baut mit `CGO_ENABLED=0` statisch (`-trimpath -ldflags "-s -w -X main.version=<version>"`), testet das neue Binary vor dem Austausch (`nozcast help`),
   - installiert `/usr/local/bin/nozcast`, entfernt Toolchain + Modulcache,
   - schreibt beim ersten Lauf `/etc/nozcast/nozcast.env` (0600, `nozcast:nozcast`); bei Updates bleibt die Datei unangetastet (außer explizit `--port`),
   - schreibt die gehärtete Unit `nozcast.service` (`After/Wants=network-online.target`, `Restart=always`, `ProtectSystem=strict`, `ReadWritePaths=/var/lib/nozcast`, `RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX` …), `daemon-reload`, `enable`, `restart`.
6. **Verifikation:** `systemctl is-active nozcast`, `GET /healthz` im Container (200 + Version) und vom Host (`http://<IP>:8080/healthz`), Diagnose-Logs bei Fehler.
7. **Admin-Konto:** prüft `GET /connexion` – existiert noch kein Konto (303 → `/bienvenue`), läuft `nozcast password <admin>` als User `nozcast` und das erzeugte Passwort erscheint in der Zusammenfassung. Existiert ein Konto (200), bleibt es **unverändert** (kein Reset bei `--update`).
8. **Fehlerkette:** ERR-Trap mit Exit-Code, Zeile, Befehl, Phase, CTID, letzten Logzeilen und Container-Diagnose (`/tmp/nozcast-install.log`, 0600; `--debug` für `bash -x`).

**Tests im Repo:** `harness/run.sh` ist ein vollständiger Mock-PVE-Harness (mockt `pct`/`qm`/`pvesm`/`pveam`/`pvesh`/`curl`/`git`/`apt-get`/`systemctl`/…; das Inner-Script läuft in einer Sandbox mit echtem Tar/Go-Tarball-Mock), `harness/ui_check.py` der Playwright-UI-Check.

---

## Erste Schritte nach der Installation

1. `http://<CT-IP>:8080` öffnen und mit dem in der Zusammenfassung gezeigten Admin-Konto anmelden.
2. Passwort ändern: **Réglages → Change password** (bzw. Settings → Account).
3. Podcasts hinzufügen: **Add** (RSS-URL, Apple-Podcasts-Link, Website oder OPML-Import) oder über **Explore/Search**. Nach dem Abonnieren: „Only new episodes will be downloaded" – alte Episoden lädst du per „Download all" bzw. einzeln herunter; Streamen geht auch ohne Download.
4. Weitere Personen: **Utilisateurs → Users** (nur als Admin).
5. API-Token für die Android-App: **Réglages → API tokens** (QR-Code).

Admin-Passwort vergessen / neues Admin-Passwort erzeugen:

```bash
pct exec <CTID> -- runuser -u nozcast -- sh -c 'set -a; . /etc/nozcast/nozcast.env; set +a; exec /usr/local/bin/nozcast password'
```

---

## Konfiguration

`/etc/nozcast/nozcast.env` (0600, Besitzer `nozcast`) – nach Änderungen `pct exec <CTID> -- systemctl restart nozcast`:

| Variable | Installer-Default | Bedeutung |
|---|---|---|
| `NOZCAST_ADDR` | `:8080` | Listen-Adresse (0.0.0.0 – vom LAN erreichbar) |
| `NOZCAST_PUBLIC_URL` | `http://<CT-IP>:8080` | Adresse, wie Clients sie sehen (für lokale RSS-Feeds); hinter Reverse-Proxy auf `https://…` setzen |
| `NOZCAST_DATA_DIR` | `/var/lib/nozcast/data` | SQLite-DB + Backups (immer lokale Disk) |
| `NOZCAST_DOWNLOADS_DIR` | `/var/lib/nozcast/downloads` | Podcast-Downloads (existiert; Nozcast legt sie nicht an) |
| `NOZCAST_LOG_FORMAT` / `_LEVEL` | `text` / `info` | Logging |
| `NOZCAST_MIN_FREE_GB` | `2` | Downloads pausieren unter N GB frei |
| `NOZCAST_REFRESH_INTERVAL` | `1h` | Feed-Prüfintervall (min. 5 min) |
| `NOZCAST_BACKUP_KEEP` | `7` | tägliche DB-Backups in `data/backups` (0 = aus) |
| `NOZCAST_EXPLORE_COUNTRIES` | `de` | Chart-Länder der Explore-Seite |
| `NOZCAST_FEED_ALERT_DAYS` | `3` | Fehltage bis Feed-Warnung |
| `NOZCAST_AUTO_DELETE` | `false` | erlaubt „N neueste behalten"-Regel (löscht älteste Audiodateien!) |
| `NOZCAST_NOTIFY_URL` | leer (Secret) | Webhook (z. B. ntfy) bei verlorenem Feed |
| `NOZCAST_PODCASTINDEX_KEY` / `_SECRET` | leer (Secret) | optionale Podcast-Index-Zugänge |
| `NOZCAST_TRUSTED_PROXIES` | leer | Proxy-IPs/CIDRs für `X-Forwarded-For` (z. B. `127.0.0.1,172.16.0.0/12`) |
| `TZ` | `Europe/Berlin` | Zeitzone (Backup-/Dateidaten) |

---

## Update, Status, Deinstallieren

Derselbe veröffentlichte One-Liner mit Modus-Option:

```bash
# Update (Quellcode neu klonen + bauen, Config/Daten/Konten bleiben erhalten)
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)" -- --update

# Status (Container, Service, Version, Health, URL)
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)" -- --status

# Deinstallieren (Container stoppen + löschen; ALLE Podcasts/Daten weg)
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)" -- --uninstall --yes
```

- Der Container wird über den Hostnamen `nozcast` gefunden (oder `--id`).
- `--update` baut das neueste `server-v*`-Tag (oder `--version X.Y.Z`), **lässt `/etc/nozcast/nozcast.env` unverändert** (außer explizit `--port`) und legt **kein neues Admin-Konto** an bzw. setzt kein Passwort zurück. Ein gestoppter CT wird vorher gestartet.
- Vor einem Update lohnt ein Backup (siehe unten); Datenbank-Migrationen laufen beim Start und sind nicht rückgängig zu machen.

---

## Speicherplatz & Backups

- **Disk vergrößern:** `pct resize <CTID> rootfs +50G` (im CT ggf. `resize2fs`; bei `local`-Storage mit `vm-<id>-disk-0.raw` erledigt Proxmox das).
- **Automatische DB-Backups:** Nozcast kopiert die SQLite-DB täglich nach `/var/lib/nozcast/data/backups/` (`NOZCAST_BACKUP_KEEP` = 7). Auf derselben Disk → schützt vor Fehlern/Migrationen, nicht vor Disk-Verlust.
- **Manuelles Backup / Restore:** Backups und Restore-Anleitung stehen in [docs/operations.md](https://github.com/Antemeri/nozcast/blob/main/docs/operations.md) (im CT mit `runuser -u nozcast -- sh -c 'set -a; . /etc/nozcast/nozcast.env; set +a; exec /usr/local/bin/nozcast backup /var/lib/nozcast/data/vor-update.db'`).
- **Vollbackup des CTs:** `vzdump <CTID>` bzw. Proxmox-Backup-Job – deckt DB, Downloads und Config ab. **Kein Backup, kein Mitleid.**
- Downloads liegen als normale Dateien unter `/var/lib/nozcast/downloads/<podcast>/<jahr>/` und können per rsync/Dateimanager gesichert werden.

---

## Android-App

APK-Releases (Obtainium-fähig): <https://github.com/Antemeri/nozcast/releases> (Tags `android-v*`, z. B. `nozcast-android-0.7.1.apk`). In der App die Server-Adresse `http://<CT-IP>:8080` und einen API-Token aus der Web-UI (**Réglages → API tokens**, mit QR-Code) eintragen.

---

## Sicherheit & Zugriff von außen

- **Kein HTTPS eingebaut:** Der Installer liefert die UI über `http://<IP>:8080` im LAN aus. **Nicht ins Internet öffnen.**
- **Zugriff von außen:** Reverse-Proxy (Caddy/nginx/Traefik/Pangolin) davorschalten, HTTPS terminieren und in `/etc/nozcast/nozcast.env` setzen:
  ```ini
  NOZCAST_PUBLIC_URL=https://nozcast.example.com
  NOZCAST_TRUSTED_PROXIES=127.0.0.1,172.16.0.0/12
  ```
  Der Proxy muss `X-Forwarded-For`/`X-Forwarded-Proto` weiterreichen; `/rss/` und `/api/` durchlassen (Nozcast schützt alles selbst außer `/healthz` und Login). Danach `systemctl restart nozcast`.
- **Admin-Passwort** wird einmal in der Zusammenfassung angezeigt – danach ändern. Generierte Passwörter nicht in Chats/Logs weitergeben (`/tmp/nozcast-install.log` ist 0600).
- **Unprivileged LXC** (Default) und Systemuser `nozcast`; die Unit läuft mit `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, eingeschränkten Address-Familien.
- **Vorher** Backup/Snapshot der bestehenden CTs/VMs bzw. PVE-Konfiguration machen.

---

## UI, Mobile & PWA/Offline

Die Web-UI ist die unveränderte Upstream-UI (htmx, im Binary eingebettet; Französisch/Englisch, folgt der Browsersprache).

**Geprüft auf der Live-Instanz (Playwright, Chromium):**
- **Mobile 320 / 360 / 375 / 390 / 414 / 430 px:** kein horizontales Scrollen, keine Überläufer auf `/`, `/bibliotheque`, Podcast-Seite, `/chercher`, `/explorer`, `/file`, `/playlists`, `/dossiers`, `/historique`, `/boite`, `/signets`, `/statistiques`, `/reglages`, `/telechargements`, `/systeme`, `/utilisateurs`, `/podcasts/ajouter`.
- **Tablet/Desktop 768 / 1024 / 1280 / 1440 / 1920 px:** kein Überlauf, Sidebar/Navigation sichtbar.
- **Konsolen/Netzwerk:** keine JS-Fehler, keine 404/5xx nach Login.
- **Upstream-Abweichungen (WARN, nicht von uns änderbar):** Inputs auf Mobile teils < 16 px (iOS-Zoom möglich), einige Touch-Ziele < 40 px, `html`/`body` ohne explizites `overflow-x: clip`/`overscroll-behavior-x: none`. Optisch/getestet ohne Überlauf.

**PWA-Bausteine (vom Upstream):**
- `/manifest.webmanifest` vorhanden: `name`/`short_name` = Nozcast, `start_url: /`, `display: standalone`, `theme_color`/`background_color: #12100D`, Icons 192×192 + 512×512 (auch `maskable`) + SVG.
- `<link rel="manifest">`, `<link rel="apple-touch-icon">` (512er PNG), `<meta name="theme-color">`, `viewport` mit `viewport-fit=cover` vorhanden.
- **Kein Service Worker:** Nozcast ist **online-only** – offline zeigt der Browser seine Fehlerseite; App-Shell/Offline-Caching gibt es nicht. Ein Chrome-Install-Prompt (braucht HTTPS + SW) entfällt daher.
- **„Zum Home-Bildschirm hinzufügen":** Unter iOS/Android über die Browser-Menüs möglich (Manifest + Apple-Touch-Icon vorhanden). Für vollständige PWA-Installierbarkeit wäre HTTPS (Reverse-Proxy, interne CA/Tailscale) nötig; im LAN-HTTP-Modus funktioniert die Web-App normal im Browser, aber ohne Offline.

**Offline-Verhalten:** online-only (Server liefert UI, Suche, Streaming, Downloads, Transkript-Abrufe). Ohne Netz ist keine Kernfunktion möglich – so getestet (`context.set_offline(True)` → Browser-Fehlerseite, keine weiße App-Seite/endloser Spinner, weil kein SW registriert ist).

**Vorschaubilder:** `docs/preview.png` (1440×900, echte Live-UI mit zwei öffentlichen Podcasts) und `docs/preview-mobile.png` (390×844), oben im README eingebunden.

---

## Bekannte Stolpersteine (LXC)

| Thema | Hinweis |
|---|---|
| Build-Ressourcen | `go build` von `modernc.org/sqlite` braucht einmalig ~1–2 GB RAM und ~1 GB Disk im CT. Default 2 vCPU / 2048 MB RAM / 2048 MB Swap / 16 GB reichen (live getestet, ~2,5 min inkl. Download). Bei `--memory 1024` ggf. Swap erhöhen. |
| Kein Docker nötig | Nozcast ist ein statisches Go-Binary. Der Installer baut es aus dem Quellcode; Upstream veröffentlicht nur Docker-Images (`ghcr.io/antemeri/nozcast`), keine Server-Binaries. |
| Go-Version | `go.mod` verlangt aktuell Go 1.27.5. Der Installer lädt genau die dort genannte Version von `go.dev/dl` und prüft die SHA-256 gegen die offizielle JSON-Liste. |
| UI-Sprache | Französisch/Englisch (englisch als Fallback). Eine deutsche Oberfläche fehlt upstream. |
| TLS/Reverse-Proxy | Kein HTTPS eingebaut; ohne Proxy nur LAN/VPN. Nach Proxy-Umzug `NOZCAST_PUBLIC_URL` + `NOZCAST_TRUSTED_PROXIES` setzen. |
| `NOZCAST_PUBLIC_URL` | Muss die Adresse sein, die Clients nutzen (LAN-IP oder Proxy-URL); wird in lokalen RSS-Feeds verwendet. Nach DHCP-IP-Wechsel in der env-Datei anpassen. |
| Downloads-Ordner | Muss existieren (macht der Installer). Nozcast schreibt eine Marker-Datei `.nozcast-downloads`; fehlt sie bei vorhandener DB, verweigert der Start (Schutz vor nicht gemountetem NAS). |
| DB auf Netzwerk-Share | SQLite-DB nie auf SMB/NFS legen – `NOZCAST_DATA_DIR` ist absichtlich lokal (`/var/lib/nozcast/data`). |
| Feed-Ausfall | Ohne Internet kann Nozcast keine Feeds prüfen; Suche/Charts brauchen `itunes.apple.com`, `fyyd`, optional Podcast Index. |
| systemd-Sandbox | `ProtectSystem=strict` + `ReadWritePaths=/var/lib/nozcast` getestet – Schreibbedarf liegt nur unter `APP_DIR`. Erweiterte Pfade (z. B. NAS-Mount) müssten in der Unit ergänzt werden. |
| Zeitzone | Template ist oft UTC; der Installer setzt `/etc/localtime` auf die Host-Zeitzone (sonst `Europe/Berlin`) und schreibt `TZ=`. |

---

## Tests & Live-Nachweis

**Mock-Harness** (`harness/run.sh`, kein Proxmox nötig – mockt `pct`/`qm`/`pveam`/`pvesm`/`pvesh`/`curl`/`git`/`apt-get`/`systemctl`/`useradd`/`getent`/DNS in einer User-Namespace, Inner-Script läuft echt in Sandbox mit Fake-Go-Tarball):

```bash
bash harness/run.sh
# → ERGEBNIS: 204 bestanden, 0 fehlgeschlagen
```

Abgedeckt u. a.: `--help`, alle Validierungsfehler, Install End-to-End (Default, alle Optionen + statische IP + Version-Pin + Admin-User, Env-Variablen `CTID`/`CPU`/`RAM`/`DISK`), Storage-Wahl (Thin-Pool gesund, Thin zu voll → `local`, alles voll → Abbruch vor `pct create`, kein Thin-Pool, explizit gültig/ungültig), Template-Wahl (Debian-13-Fallback 12, arm64, bereits vorhanden kein Download), ID-Kollision mit VM (auto nächste + explizit belegt), One-Liner-Formen (`-- --non-interactive`, ohne Trenner `$0=--non-interactive`, mit Quote, `--id 150`), Idempotenz (bestehender CT → Hinweis), `--update` (Config-Hash gleich, Admin nicht zurückgesetzt, Port aus Env, `--port`-Override, gestoppter CT wird gestartet, Version 0.15.1 → 0.15.2), `--force`, `--status` (läuft / gestoppt / kein CT), `--uninstall` (ohne `--yes` in non-interactive → Fehler, mit `--yes`, kein CT), Admin-Konto (automatisch, `--no-admin`, existiert bereits, Fehler → Warnung), Fehlerfälle (git clone, Go-SHA-Mismatch, `go build`, Service-Start, Health-Check mit Diagnose, `pct create`, Spawn), DNS-Fallback und harter DNS-Fehler, apt-Bootstrap (jq fehlt), `--debug`, Host nicht erreichbar → Warnung.

**Live-Test auf ProxSmartHome (PVE 9.1.1, 2026-12-29) – über den veröffentlichten GitHub-One-Liner:**

- **Repo-Commit:** `ef18b94` (`HatchetMan111/NozcastServer`, Raw-URL 200, SHA-256 lokal = remote `c5eecbaefe4c…`).
- **Install:** exakt der README-Einzeiler mit `-- --non-interactive` auf `root@10.120.1.11`, Exit **0**, Dauer inkl. Go-Build ~2,5 min.
- **CT 104 `nozcast`** (nächste freie ID via `pvesh nextid`), **unprivileged**, `onboot: 1`, `features: nesting=1,keyctl=1`, 2 vCPU / 2048 MB RAM / 2048 MB Swap / 16 GB Disk, Storage **`local`** (`rootfs: local:104/vm-104-disk-0.raw,size=16G`) – `local-lvm` hatte 24,1 GB frei bei 157,5-GB-Pool → 25-%-Reserve nicht erfüllt, `local` mit 37,7 GB frei gewählt. DHCP-IP **10.120.1.77**, Port **8080**.
- **Build:** Tag `server-v0.15.2`, `go.mod` verlangt Go 1.27.5 → `go1.27.5.linux-amd64.tar.gz` von go.dev, SHA-256 verifiziert, `CGO_ENABLED=0`-Binary gebaut, `nozcast help` ok; Toolchain + Modulcache danach entfernt (`/usr/local/go` nicht mehr vorhanden, `/var/lib/nozcast` 716 K nach Erststart).
- **Verifikation:** `systemctl is-active nozcast` = `active`; `GET /healthz` im CT und vom Host **200** `{"status":"ok","version":"0.15.2"}`; `GET /` = 303 → `/connexion`; `/etc/nozcast/nozcast.env` = `600 nozcast:nozcast`; Admin-Konto automatisch angelegt (`admin`, Passwort einmal in der Summary).
- **Reboot-Test:** `pct reboot 104` → Service wieder `active`, `healthz` **200**, IP unverändert 10.120.1.77, `onboot: 1`.
- **Update-Test** über denselben veröffentlichten One-Liner mit `-- --update`: Exit **0**, „Update abgeschlossen: 0.15.2", „Admin-Konto existiert bereits – bleibt unverändert (kein Reset)", Config-Hash vorher/nachher identisch (`66318e16…`), DB-Hash vorher/nachher identisch, Service + HTTP 200.
- **Status-Test** über den One-Liner mit `-- --status`: Exit 0, Service läuft, Version Nozcast 0.15.2, Health im Container 200, Web-UI `http://10.120.1.77:8080` 200.
- **UI-Check** (`harness/ui_check.py` gegen die Live-Instanz über SSH-Tunnel `localhost:18080`): **28 Checks bestanden, 0 Fehler, 7 Upstream-Warnungen** – Login ok, alle Routen ok, Mobile 320–430 px + Desktop/Tablet 768–1920 px ohne Überlauf, keine 404/5xx, keine JS-Fehler. Screenshots bei 320/390/768/1440 px geprüft.
- **PWA:** Manifest 200 (`name`, `short_name`, `start_url`, `display: standalone`, `theme_color`, `background_color`), Icons 192/512 + SVG je 200, `apple-touch-icon` + Manifest + `viewport-fit=cover` + `theme-color` im HTML. **Kein Service Worker** (Upstream) → online-only; Offline-Test (`set_offline(True)`): Browser-Fehlerseite, keine weiße Seite. Apple-`mobile-web-app-capable`/`-title`-Metas fehlen upstream (WARN).
- **Demo-Daten:** Zwei öffentliche Podcasts (Planet Money, BR Radiowissen) für die Vorschaubilder abonniert.
- **Vorschaubilder:** `docs/preview.png` (1440×900) + `docs/preview-mobile.png` (390×844) im Repo, oben im README eingebunden.
- **Live-Instanz:** CT 104 `nozcast` @ 10.120.1.77:8080 läuft auf ProxSmartHome. Entfernen: `-- --uninstall --yes` (oder `pct stop 104 && pct destroy 104 --purge`).

---

## Lizenzhinweise

- **Installer-Repository:** MIT (`LICENSE`).
- **Upstream [Antemeri/nozcast](https://github.com/Antemeri/nozcast):** MIT; gebündelte Figtree-Schrift und htmx behalten ihre eigenen Lizenzen.
- Dieses Repo enthält keinen Upstream-Code – der Installer lädt Quellcode und Go-Toolchain zur Laufzeit von den offiziellen Quellen.
