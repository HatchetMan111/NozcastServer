#!/usr/bin/env bash
# =============================================================================
#  Nozcast – One-Click-Installer (Proxmox VE, LXC)
#  https://github.com/HatchetMan111/NozcastServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Nozcast (https://github.com/Antemeri/nozcast, MIT): selbstgehosteter
#  Podcast-Server mit Android-App – ein statisches Go-Programm mit
#  eingebetteter Web-UI (htmx) und SQLite (pure Go, kein CGO).
#
#  Architektur im Container:
#    - Quellcode des gewählten Server-Release-Tags (server-vX.Y.Z) von GitHub
#    - Go-Toolchain passend zu go.mod von go.dev/dl (SHA-256 gegen die
#      offizielle go.dev-JSON geprüft), Build mit CGO_ENABLED=0, -trimpath,
#      -ldflags "-s -w -X main.version=<version>"
#    - Toolchain + Modulcache werden nach dem Build entfernt (CT bleibt schlank)
#    - Systemuser "nozcast"; Daten unter /var/lib/nozcast/{data,downloads}
#    - /etc/nozcast/nozcast.env (0600) + systemd-Unit nozcast.service
#    - Admin-Konto wird beim ersten Install per `nozcast password admin`
#      angelegt (Passwort erscheint einmal in der Zusammenfassung)
#    - Web-UI/API auf Port 8080, Health-Check /healthz
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --rootfs 32 --ip 192.168.1.50/24 --gateway 192.168.1.1
#
#  Update / Deinstall / Status / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Nozcast"
APP_SLUG="nozcast"
UPSTREAM_OWNER="Antemeri"
UPSTREAM_REPO="nozcast"
UPSTREAM_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}"

# Pfade im Container (per env überschreibbar – der Mock-Harness nutzt das)
APP_DIR="${APP_DIR:-/var/lib/nozcast}"            # Wurzel Datenordner
DATA_DIR="${DATA_DIR:-${APP_DIR}/data}"           # SQLite-Datenbank + Backups
DOWNLOADS_DIR="${DOWNLOADS_DIR:-${APP_DIR}/downloads}"  # Podcast-Downloads
ENV_DIR="${ENV_DIR:-/etc/nozcast}"
ENV_FILE="${ENV_FILE:-${ENV_DIR}/nozcast.env}"
BIN_PATH="${BIN_PATH:-/usr/local/bin/nozcast}"
GO_ROOT="${GO_ROOT:-/usr/local/go}"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
SERVICE_NAME="${SERVICE_NAME:-nozcast}"
HEALTH_PATH="/healthz"
SETUP_LOG_IN_CT="/var/log/nozcast-setup.log"

# Host-/CT-Einstellungen (Defaults per Umgebungsvariable überschreibbar)
CT_ID="${CT_ID:-${CTID:-}}"              # leer = automatisch nächste freie ID (pvesh nextid)
CT_HOSTNAME="${CT_HOSTNAME:-nozcast}"
CT_STORAGE="${CT_STORAGE:-${STORAGE:-}}" # leer = automatisch (Thin-Pool zuerst, mit Reserve)
CT_ROOTFS="${CT_ROOTFS:-${DISK:-16}}"    # GB – Debian + Binary + Platz für Podcast-Downloads
CT_CORES="${CT_CORES:-${CPU:-2}}"        # vCPU – go build + paralleler Download
CT_MEMORY="${CT_MEMORY:-${RAM:-2048}}"   # MB – go build (modernc sqlite) braucht Luft
CT_SWAP="${CT_SWAP:-${SWAP:-2048}}"      # MB Puffer für Build-Spitzen
CT_BRIDGE="${CT_BRIDGE:-${BRIDGE:-vmbr0}}"
CT_IP="${CT_IP:-${STATIC_IP:-dhcp}}"     # dhcp oder CIDR, z. B. 192.168.1.50/24
CT_GATEWAY="${CT_GATEWAY:-${GATEWAY:-}}" # nur bei statischer IP nötig
CT_PASSWORD="${CT_PASSWORD:-}"           # leer = automatisch generieren
UNPRIV="${UNPRIV:-1}"                    # 0 nur mit --privileged (nicht empfohlen)
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"

APP_PORT="${APP_PORT:-${PORT:-8080}}"    # Web-UI/API-Port (Upstream-Default 8080)
PORT_SET=false
TZ_NAME="${TZ_NAME:-}"                   # leer = Zeitzone des Proxmox-Hosts übernehmen
NOZCAST_VERSION="${NOZCAST_VERSION:-${VERSION:-}}"  # leer = neuestes server-v* Tag
ADMIN_USER="${ADMIN_USER:-admin}"        # erster Admin (via `nozcast password`)
NO_ADMIN=false                           # --no-admin: kein Konto automatisch anlegen
ADMIN_CREATED=false
ADMIN_EXISTS=false
ADMIN_PASSWORD=""
MIN_FREE_GB="${MIN_FREE_GB:-2}"          # NOZCAST_MIN_FREE_GB in der env-Datei
EXPLORE_COUNTRIES="${EXPLORE_COUNTRIES:-de}"  # NOZCAST_EXPLORE_COUNTRIES
FORCE_PORT_FLAG="0"

FORCE_RECREATE=false
ASSUME_YES=false
NON_INTERACTIVE=false
INTERACTIVE=false
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
TRUE_MODES=0
TMP_DIR=""
LOG_FILE="${NOZCAST_LOG_FILE:-/tmp/nozcast-install.log}"
CURRENT_STAGE="Initialisierung"
INSTALLED_VERSION=""
OLD_VERSION=""
TEMPLATE_VOLID=""

# Fertiger Einzeiler für Hinweise/Fehlerausgaben (exakt kopierbar; Optionen
# hinter dem schließenden Anführungszeichen, Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)"'
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh"

# ── Farben & Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; NC=''; BOLD=''
fi

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

on_error() {
  local ec=$1 line=$2 cmd=$3
  err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
  err "Fehlgeschlagener Befehl: ${cmd}"
  [[ -n "${CURRENT_STAGE:-}" ]] && err "Phase: ${CURRENT_STAGE}"
  [[ -n "${CT_ID:-}" ]] && err "CTID: ${CT_ID}"
  if [[ -f "$LOG_FILE" ]]; then
    info "Letzte Logzeilen (${LOG_FILE}):"
    tail -n 25 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || true
  fi
  if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CT_ID" &>/dev/null; then
    info "Container-Logs (Setup + Nozcast):"
    pct exec "$CT_ID" -- sh -c '
      tail -n 30 /var/log/nozcast-setup.log 2>/dev/null
      echo "--- systemctl status nozcast ---"
      systemctl status nozcast --no-pager -l 2>/dev/null | tail -n 20 || true
      echo "--- journalctl -u nozcast ---"
      journalctl -u nozcast -n 40 --no-pager 2>/dev/null || true
    ' 2>/dev/null | sed 's/^/    /' || true
    info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
    info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
  fi
  info "Vollständiges Log: ${LOG_FILE}"
  info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
  echo "    ${ONE_LINER} --debug"
  exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
  set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"[:space:]' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=200
  (( id < 100 )) && id=100
  while pct status "$id" &>/dev/null \
      || { command -v qm >/dev/null 2>&1 && qm status "$id" &>/dev/null; }; do
    id=$((id + 1))
  done
  echo "$id"
}

find_ct_id_by_hostname() {
  pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}'
}

get_ct_ip() {
  local ct_id="$1"
  if [[ "$CT_IP" != "dhcp" ]]; then
    echo "${CT_IP%%/*}"
    return 0
  fi
  pct exec "$ct_id" -- hostname -I 2>/dev/null \
    | tr ' ' '\n' | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { if (!f) { print; f=1 } }' || true
}

wait_for_ct_network() {
  local id="$1" tries=0 ip=""
  info "Warte auf Netzwerk im Container (DHCP) ..."
  while true; do
    ip=$(get_ct_ip "$id")
    if [[ -n "$ip" ]]; then
      ok "Container-IP: $ip"
      return 0
    fi
    tries=$((tries + 1))
    if (( tries >= 60 )); then
      err "Container hat nach 60 s keine IP bekommen."
      info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
      return 1
    fi
    sleep 1
  done
}

verify_ct_dns() {
  local id="$1" ok_count=0 tries=0 host_ns ns_list
  info "Prüfe DNS im Container (2x hintereinander) ..."
  while true; do
    if pct exec "$id" -- getent hosts go.dev >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      if (( ok_count >= 2 )); then
        ok "DNS im Container funktioniert (2x bestätigt)"
        return 0
      fi
    else
      ok_count=0
    fi
    tries=$((tries + 1))
    if (( tries >= 10 )); then
      break
    fi
    sleep 2
  done
  host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
  [[ -n "$host_ns" ]] && ns_list="$host_ns $ns_list"
  warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
  if pct exec "$id" -- getent hosts go.dev >/dev/null 2>&1; then
    ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
    return 0
  fi
  die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
  local ct_id="$1" state
  state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
  state="${state#status: }"
  if [[ "$state" == *"running"* ]]; then
    return 0
  fi
  warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
  if ! pct start "$ct_id" 2>&1 | tail -2; then
    die "Container $ct_id konnte nicht gestartet werden.
  Manuell prüfen: pct start $ct_id && pct status $ct_id"
  fi
  local i ip=""
  for ((i = 1; i <= 60; i++)); do
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
      ok "Container läuft (IP: ${ip})"
      return 0
    fi
    sleep 1
  done
  die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
  case "$(uname -m 2>/dev/null || echo unbekannt)" in
    x86_64)        echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *)             echo "" ;;
  esac
}

verify_ct_started() {
  local id="$1" state out=""
  state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" == "running" ]]; then
    ok "Container $id läuft (Status: running)"
    return 0
  fi
  warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
  info "Start-Versuch mit vollständiger Fehlerausgabe:"
  out=$(pct start "$id" 2>&1 || true)
  while IFS= read -r line; do echo "    $line"; done <<< "$out"
  if [[ "$(pct status "$id" 2>/dev/null || true)" == *running* ]]; then
    warn "Container $id läuft nach manuellem pct start – fahre fort."
    return 0
  fi
  die "Container $id startet nicht (pct create --start lief trotzdem Exit 0).
  pct start sagte: ${out:-<keine Ausgabe>}
  Häufigste Ursache: Template-Architektur passt nicht zum Host ($(uname -m) → $(host_arch || echo unbekannt)).
  Aufräumen: pct destroy $id --purge
  Manuell prüfen: pct start $id && pct status $id"
}

select_storage() {
  if [[ -n "$CT_STORAGE" ]]; then
    if command -v pvesm >/dev/null 2>&1; then
      local names
      names=$(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}')
      case $'\n'"$names"$'\n' in
        *$'\n'"$CT_STORAGE"$'\n'*) ;;
        *) die "Storage '$CT_STORAGE' existiert nicht oder unterstützt kein rootdir.
  Verfügbar: pvesm status --content rootdir" ;;
      esac
    fi
    return 0
  fi

  local -a rows=()
  if command -v pvesm >/dev/null 2>&1; then
    mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
      NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
      $3 != "active" { next }
      {
        nf = NF
        if ($nf ~ /%$/) nf--
        if (nf < 4) next
        avail = $nf + 0
        total = $4 + 0
        div = kib ? 1048576 : 1073741824
        printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
      }')
  fi

  local thin_pick="" thin_avail="" other_pick="" other_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in ${rows[@]+"${rows[@]}"}; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" \
          'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$other_pick" ]]; then
          other_pick="$name"; other_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    info "Storage automatisch gewählt: ${CT_STORAGE} (${other_avail} GB frei)"
  else
    die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve).
  pvesm status --content rootdir prüfen, aufräumen, kleineres --rootfs wählen oder --storage NAME setzen."
  fi
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
  local args=("$@")
  # Grube (bash -c): `... " --id 5` belegt $0 mit "--id", nicht $1.
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local j=0
  while [[ $j -lt ${#args[@]} ]]; do
    case "${args[$j]}" in
      --id|--hostname|--storage|--template-storage|--rootfs|--cores|--memory|--swap|\
      --bridge|--ip|--gateway|--port|--tz|--version|--admin-user|--min-free-gb|--explore-countries)
        if [[ $((j + 1)) -ge ${#args[@]} || "${args[$((j + 1))]}" == --* ]]; then
          die "Option ${args[$j]} braucht einen Wert (${args[$j]} <Wert>)"
        fi
        ;;
      --password)
        if [[ $((j + 1)) -ge ${#args[@]} ]]; then
          die "Option ${args[$j]} braucht einen Wert (${args[$j]} <Wert>)"
        fi
        ;;
    esac
    j=$((j + 1))
  done

  local i=0 arg
  while [[ $i -lt ${#args[@]} ]]; do
    arg="${args[$i]}"
    case "$arg" in
      ""|"--"|"\""|"'") i=$((i + 1)) ;;
      --id)               CT_ID="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --hostname)         CT_HOSTNAME="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --storage)          CT_STORAGE="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --template-storage) TEMPLATE_STORAGE="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --rootfs)           CT_ROOTFS="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --cores)            CT_CORES="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --memory)           CT_MEMORY="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --swap)             CT_SWAP="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --bridge)           CT_BRIDGE="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --ip)               CT_IP="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --gateway)          CT_GATEWAY="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --password)         CT_PASSWORD="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --port)             APP_PORT="${args[$((i + 1))]:-}"; PORT_SET=true; i=$((i + 2)) ;;
      --tz)               TZ_NAME="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --version)          NOZCAST_VERSION="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --admin-user)       ADMIN_USER="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --min-free-gb)      MIN_FREE_GB="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --explore-countries) EXPLORE_COUNTRIES="${args[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --no-admin)         NO_ADMIN=true; i=$((i + 1)) ;;
      --privileged)       UNPRIV=0; i=$((i + 1)) ;;
      --force)            FORCE_RECREATE=true; i=$((i + 1)) ;;
      --yes|-y)           ASSUME_YES=true; i=$((i + 1)) ;;
      --non-interactive)  NON_INTERACTIVE=true; i=$((i + 1)) ;;
      --update)           UPDATE=true; i=$((i + 1)) ;;
      --uninstall)        UNINSTALL=true; i=$((i + 1)) ;;
      --status)           STATUS_CHECK=true; i=$((i + 1)) ;;
      --debug)            i=$((i + 1)) ;;
      --help|-h)          print_help; exit 0 ;;
      *) die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
    esac
  done

  TRUE_MODES=0
  $UPDATE && TRUE_MODES=$((TRUE_MODES + 1))
  $UNINSTALL && TRUE_MODES=$((TRUE_MODES + 1))
  $STATUS_CHECK && TRUE_MODES=$((TRUE_MODES + 1))
  if (( TRUE_MODES > 1 )); then
    die "Bitte nur einen Modus wählen: --update, --uninstall oder --status."
  fi
  NOZCAST_VERSION="${NOZCAST_VERSION#server-v}"
  NOZCAST_VERSION="${NOZCAST_VERSION#v}"

  validate_settings
}

validate_settings() {
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( APP_PORT < 1 || APP_PORT > 65535 )); then
    die "Ungültiger Port: '$APP_PORT' (1–65535 erwartet, z. B. --port 8080)"
  fi
  if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || (( CT_ROOTFS < 8 )); then
    die "Ungültige Disk-Größe: '$CT_ROOTFS' GB (>= 8 erwartet – Build + Podcast-Downloads)"
  fi
  if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || (( CT_CORES < 1 )); then
    die "Ungültige CPU-Anzahl: '$CT_CORES' (>= 1 erwartet)"
  fi
  if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || (( CT_MEMORY < 512 )); then
    die "Ungültige RAM-Größe: '$CT_MEMORY' MB (>= 512 erwartet)"
  fi
  if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
    die "Ungültige Swap-Größe: '$CT_SWAP' MB"
  fi
  if [[ -n "$CT_ID" ]] && { ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || (( CT_ID < 100 || CT_ID > 999999999 )); }; then
    die "Ungültige Container-ID: '$CT_ID' (Zahl 100–999999999 erwartet)"
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
    die "Ungültiger Hostname: '$CT_HOSTNAME' (nur Kleinbuchstaben/Ziffern/Bindestrich, max. 63 Zeichen)"
  fi
  if [[ -n "$NOZCAST_VERSION" ]] && ! [[ "$NOZCAST_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][A-Za-z0-9]+)*$ ]]; then
    die "Ungültige Nozcast-Version: '$NOZCAST_VERSION' (z. B. --version 0.15.2)"
  fi
  if [[ -n "$TZ_NAME" ]] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
    die "Ungültige Zeitzone: '$TZ_NAME' (z. B. Europe/Berlin)"
  fi
  if [[ "$CT_IP" != "dhcp" && ! "$CT_IP" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then
    die "Ungültige --ip-Angabe: '$CT_IP' (CIDR wie 192.168.1.50/24 oder 'dhcp' erwartet)"
  fi
  if [[ "$CT_IP" != "dhcp" && -z "$CT_GATEWAY" ]]; then
    die "Statische IP '$CT_IP' verlangt --gateway (z. B. --gateway 192.168.1.1)"
  fi
  if ! [[ "$UNPRIV" =~ ^[01]$ ]]; then
    die "UNPRIV muss 0 oder 1 sein."
  fi
  if ! [[ "$ADMIN_USER" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]]; then
    die "Ungültiger Admin-Benutzername: '$ADMIN_USER' (1–32 Zeichen: Buchstaben, Ziffern, . _ -)"
  fi
  if ! [[ "$MIN_FREE_GB" =~ ^[0-9]+$ ]]; then
    die "Ungültiger --min-free-gb-Wert: '$MIN_FREE_GB' (Zahl >= 0 erwartet)"
  fi
  if ! [[ "$EXPLORE_COUNTRIES" =~ ^[A-Za-z]{2}(,[A-Za-z]{2})*$ ]]; then
    die "Ungültige --explore-countries: '$EXPLORE_COUNTRIES' (z. B. de oder de,at,ch)"
  fi
  return 0
}

print_help() {
  cat <<'EOF'
🎙️  Nozcast – Proxmox-Installer (selbstgehosteter Podcast-Server)

Installation:   bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/NozcastServer/main/install/nozcast.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie via pvesh nextid)
  --hostname NAME    Container-Hostname (Default: nozcast)
  --storage NAME     Storage für rootfs (Default: automatisch – Thin-Pool zuerst, mit Reserve)
  --template-storage NAME  Storage für das LXC-Template (Default: local)
  --rootfs GB        Disk-Größe (Default: 16 – Podcasts wachsen mit!)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 2048)
  --swap MB          Swap (Default: 2048)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --port PORT        Web-UI/API-Port (Default: 8080)
  --tz ZONE          Zeitzone (Default: Host-Zeitzone, sonst Europe/Berlin)
  --version X.Y.Z    Nozcast-Server-Release pinnen (Default: neuestes server-v* Tag)
  --admin-user NAME  Benutzername des ersten Admin-Kontos (Default: admin)
  --no-admin         Kein Admin-Konto automatisch anlegen (Web-UI fragt beim ersten Besuch)
  --min-free-gb N    NOZCAST_MIN_FREE_GB (Default: 2 – Downloads pausieren unter N GB frei)
  --explore-countries CC  Länder für die Explore-Charts (Default: de, z. B. de,at,ch)
  --privileged       Privileged Container (NICHT empfohlen – mehr Host-Angriffsfläche)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen (Default-Werte verwenden)
  --non-interactive  Keine Rückfragen (Automation ohne TTY)
  --update           Nozcast im bestehenden Container aktualisieren (Daten bleiben erhalten)
  --uninstall        Container stoppen und löschen (ALLE Podcasts/Daten gehen verloren!)
  --status           Status, Version, Service und Health-Check anzeigen
  --debug            Vollständiges bash -x Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── Interaktion (nur TTY, nicht bei --yes/--non-interactive) ───────────────
ask_value() {
  local prompt=$1 default=$2 __var=$3 answer=""
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || answer=""
  else
    read -erp "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() {
  local prompt=$1 default=${2:-n} answer=""
  read -r -p "${prompt} [j/N]: " answer || answer=""
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

detect_interactive() {
  INTERACTIVE=false
  if ! $ASSUME_YES && ! $NON_INTERACTIVE && [[ -t 0 ]]; then
    INTERACTIVE=true
  fi
}

prompt_ct_settings() {
  $INTERACTIVE || return 0
  header "🛠️  Container-Einstellungen"

  local auto_id
  auto_id=$(find_free_id)
  while true; do
    ask_value "Container-ID" "${CT_ID:-$auto_id}" CT_ID
    if [[ "$CT_ID" =~ ^[0-9]+$ ]] && (( CT_ID >= 100 && CT_ID <= 999999999 )); then break; fi
    warn "Container-ID muss eine Zahl zwischen 100 und 999999999 sein."
  done
  while true; do
    ask_value "CPU-Kerne" "$CT_CORES" CT_CORES
    if [[ "$CT_CORES" =~ ^[0-9]+$ ]] && (( CT_CORES >= 1 )); then break; fi
    warn "CPU-Kerne: Zahl >= 1 erwartet."
  done
  while true; do
    ask_value "RAM in MB" "$CT_MEMORY" CT_MEMORY
    if [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] && (( CT_MEMORY >= 512 )); then break; fi
    warn "RAM: Zahl >= 512 MB erwartet."
  done
  while true; do
    ask_value "Disk in GB (Podcasts wachsen mit – lieber größer)" "$CT_ROOTFS" CT_ROOTFS
    if [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] && (( CT_ROOTFS >= 8 )); then break; fi
    warn "Disk: Zahl >= 8 GB erwartet."
  done
  while true; do
    ask_value "Web-Port (Nozcast, HTTP)" "$APP_PORT" APP_PORT
    if [[ "$APP_PORT" =~ ^[0-9]+$ ]] && (( APP_PORT >= 1 && APP_PORT <= 65535 )); then break; fi
    warn "Port: Zahl 1–65535 erwartet."
  done
  if ask_yes_no "Unprivileged Container (empfohlen)?" j; then
    UNPRIV=1
  else
    UNPRIV=0
    warn "Privileged Container: mehr Rechte im Host-Kernel – nur wenn die App es zwingend braucht."
  fi
  local ip_in=""
  [[ "$CT_IP" != "dhcp" ]] && ip_in="$CT_IP"
  while true; do
    ask_value "Statische IP (CIDR, leer = DHCP)" "$ip_in" CT_IP
    if [[ -z "$CT_IP" ]]; then
      CT_IP="dhcp"
      break
    fi
    if [[ "$CT_IP" =~ ^[0-9a-fA-F:.]+/[0-9]+$ ]]; then break; fi
    warn "Ungültige IP-Angabe – CIDR wie 192.168.1.50/24 oder leer für DHCP."
    ip_in="$CT_IP"
  done
  if [[ "$CT_IP" != "dhcp" ]]; then
    while [[ -z "$CT_GATEWAY" ]]; do
      ask_value "Gateway (z. B. 192.168.1.1)" "${CT_GATEWAY:-}" CT_GATEWAY
      [[ -n "$CT_GATEWAY" ]] || warn "Gateway ist für eine statische IP erforderlich."
    done
  fi
  if [[ -z "$CT_PASSWORD" ]]; then
    local pw=""
    read -rsp "Root-Passwort für den Container (leer = automatisch generieren): " pw || pw=""
    echo
    CT_PASSWORD="$pw"
  fi
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den Container.
write_inner_script() {
  cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Nozcast In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, DATA_DIR, DOWNLOADS_DIR, BIN_PATH, ENV_DIR,
#                    ENV_FILE, UNIT_DIR, GO_ROOT, SERVICE_NAME, APP_PORT,
#                    TZ_IN, NOZCAST_VERSION_IN, PUBLIC_URL_IN, FORCE_PORT,
#                    MIN_FREE_GB_IN, EXPLORE_COUNTRIES_IN
# =============================================================================
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${DATA_DIR:?DATA_DIR fehlt (env)}"
: "${DOWNLOADS_DIR:?DOWNLOADS_DIR fehlt (env)}"
: "${BIN_PATH:?BIN_PATH fehlt (env)}"
: "${ENV_DIR:?ENV_DIR fehlt (env)}"
: "${ENV_FILE:?ENV_FILE fehlt (env)}"
: "${UNIT_DIR:?UNIT_DIR fehlt (env)}"
: "${GO_ROOT:?GO_ROOT fehlt (env)}"
: "${SERVICE_NAME:?SERVICE_NAME fehlt (env)}"
: "${APP_PORT:?APP_PORT fehlt (env)}"
TZ_IN="${TZ_IN:-Europe/Berlin}"
NOZCAST_VERSION_IN="${NOZCAST_VERSION_IN:-}"
PUBLIC_URL_IN="${PUBLIC_URL_IN:-}"
FORCE_PORT="${FORCE_PORT:-0}"
MIN_FREE_GB_IN="${MIN_FREE_GB_IN:-2}"
EXPLORE_COUNTRIES_IN="${EXPLORE_COUNTRIES_IN:-de}"
UPSTREAM_URL="https://github.com/Antemeri/nozcast"
SERVICE_UNIT="${SERVICE_NAME}.service"
SVC_USER="nozcast"
SVC_GROUP="nozcast"

echo ">>> Basis-Abhängigkeiten prüfen (ca-certificates, curl, git, jq) ..."
need_apt=0
for bin in curl git jq; do
  command -v "$bin" >/dev/null 2>&1 || need_apt=1
done
[ -f /etc/ssl/certs/ca-certificates.crt ] || need_apt=1
if [ "$need_apt" -eq 1 ]; then
  apt_ok=0
  for attempt in 1 2 3 4 5; do
    if apt-get update -qq -o Acquire::Retries=3 >/dev/null 2>&1 \
       && apt-get install -y -qq --no-install-recommends ca-certificates curl git jq >/dev/null 2>&1; then
      apt_ok=1
      break
    fi
    echo "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte 10 s" >&2
    sleep 10
  done
  [ "$apt_ok" -eq 1 ] || die "apt-Installation nach 5 Versuchen fehlgeschlagen"
  apt-get check >/dev/null 2>&1 || die "apt-get check meldet Probleme"
fi
for bin in curl git jq; do
  command -v "$bin" >/dev/null 2>&1 || die "$bin fehlt auch nach apt-Installation"
done
ok "curl, git, jq + CA-Zertifikate bereit"

echo ">>> Zeitzone setzen: ${TZ_IN}"
if [ -f "/usr/share/zoneinfo/${TZ_IN}" ]; then
  ln -sf "/usr/share/zoneinfo/${TZ_IN}" /etc/localtime
  echo "${TZ_IN}" > /etc/timezone
fi

echo ">>> Systemuser ${SVC_USER} anlegen/prüfen ..."
if ! id -u "$SVC_USER" >/dev/null 2>&1; then
  useradd --system --user-group --home-dir "$APP_DIR" --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
fi
mkdir -p "$APP_DIR" "$DATA_DIR" "$DOWNLOADS_DIR"
chown "$SVC_USER:$SVC_GROUP" "$APP_DIR" "$DATA_DIR" "$DOWNLOADS_DIR" 2>/dev/null || true
chmod 0750 "$APP_DIR" "$DATA_DIR" "$DOWNLOADS_DIR"
ok "Datenordner: ${APP_DIR} (data/, downloads/) – Besitzer ${SVC_USER}:${SVC_GROUP}"

echo ">>> Architektur erkennen ..."
case "$(uname -m)" in
  x86_64|amd64)  GO_ARCH="amd64" ;;
  aarch64|arm64) GO_ARCH="arm64" ;;
  *) die "Nicht unterstützte Architektur: $(uname -m) (amd64/arm64 erwartet)" ;;
esac

echo ">>> Zielversion ermitteln ..."
if [ -n "${NOZCAST_VERSION_IN}" ]; then
  VER="${NOZCAST_VERSION_IN#v}"
else
  VER=$(git ls-remote --tags --refs "$UPSTREAM_URL" 'server-v*' 2>/dev/null \
        | awk '{sub(/refs\/tags\/server-v/, "", $2); print $2}' \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tail -n1 || true)
fi
if ! printf '%s' "$VER" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-.+][A-Za-z0-9]+)*$'; then
  die "Nozcast-Version konnte nicht ermittelt werden (erhalten: '${VER:-leer}').
  Internetverbindung des Containers prüfen oder Version angeben: --version 0.15.2"
fi
ok "Zielversion: server-v${VER} (linux-${GO_ARCH})"

tmpd=$(mktemp -d)
cleanup_inner() { rm -rf "$tmpd" "$GO_ROOT"; }
trap cleanup_inner EXIT

echo ">>> Quellcode klonen (server-v${VER}) ..."
git clone --quiet --depth 1 --branch "server-v${VER}" "$UPSTREAM_URL" "$tmpd/src" \
  || die "git clone fehlgeschlagen: ${UPSTREAM_URL} (Tag server-v${VER})"
GO_MOD_VER=$(awk '$1 == "go" { print $2; exit }' "$tmpd/src/go.mod" 2>/dev/null || true)
if ! printf '%s' "$GO_MOD_VER" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$'; then
  die "go-Version aus go.mod nicht lesbar ('${GO_MOD_VER:-leer}')"
fi
ok "Quellcode geklont, go.mod verlangt Go ${GO_MOD_VER}"

echo ">>> Go ${GO_MOD_VER} (linux-${GO_ARCH}) laden + prüfen ..."
GO_FILE="go${GO_MOD_VER}.linux-${GO_ARCH}.tar.gz"
GO_JSON="$tmpd/godev.json"
curl -fsSL --retry 3 --connect-timeout 15 -o "$GO_JSON" "https://go.dev/dl/?mode=json&include=all" \
  || die "go.dev-Downloadliste nicht erreichbar"
GO_SHA=$(jq -r --arg f "$GO_FILE" '[.[] | .files[]? | select(.filename == $f)][0].sha256 // empty' "$GO_JSON" 2>/dev/null || true)
[ -n "$GO_SHA" ] || die "Go ${GO_MOD_VER} (${GO_FILE}) nicht in go.dev/dl gefunden"
curl -fsSL --retry 3 --connect-timeout 15 -o "$tmpd/go.tgz" "https://go.dev/dl/${GO_FILE}" \
  || die "Download fehlgeschlagen: https://go.dev/dl/${GO_FILE}"
actual_sha=$(sha256sum "$tmpd/go.tgz" | awk '{print $1}')
if [ "$GO_SHA" != "$actual_sha" ]; then
  die "SHA-256-Prüfung für ${GO_FILE} FEHLGESCHLAGEN (erwartet ${GO_SHA}, erhalten ${actual_sha}) – nichts installiert."
fi
ok "Go-Toolchain SHA-256 verifiziert: ${GO_FILE}"
rm -rf "$GO_ROOT"
mkdir -p "$GO_ROOT"
tar -C "$GO_ROOT" --strip-components=1 -xzf "$tmpd/go.tgz" || die "Go-Tarball konnte nicht entpackt werden"
[ -x "$GO_ROOT/bin/go" ] || die "$GO_ROOT/bin/go fehlt nach dem Entpacken"

echo ">>> Nozcast bauen (CGO_ENABLED=0, statisch) ..."
(
  cd "$tmpd/src"
  CGO_ENABLED=0 GOOS=linux GOARCH="$GO_ARCH" GOTOOLCHAIN=local \
  GOPATH="$tmpd/gopath" GOCACHE="$tmpd/gocache" GOMODCACHE="$tmpd/gopath/pkg/mod" \
  "$GO_ROOT/bin/go" build -trimpath -ldflags "-s -w -X main.version=${VER}" -o "$tmpd/nozcast.new" ./cmd/nozcast
) || die "go build fehlgeschlagen (go.mod verlangt Go ${GO_MOD_VER}; RAM/Disk prüfen)"
[ -x "$tmpd/nozcast.new" ] || die "Build lieferte kein Binary"
help_out=$("$tmpd/nozcast.new" help 2>&1 || true)
case "$help_out" in
  *"Usage:"*) ;;
  *) die "Neues Binary startet nicht (nozcast help ohne Usage-Ausgabe)" ;;
esac
ok "Binary gebaut und startet (nozcast help)"

echo ">>> Installiere Binary nach ${BIN_PATH} ..."
mkdir -p "$(dirname "$BIN_PATH")"
cp "$tmpd/nozcast.new" "${BIN_PATH}.new"
chmod 0755 "${BIN_PATH}.new"
mv -f "${BIN_PATH}.new" "$BIN_PATH"
ok "Binary installiert: ${BIN_PATH}"

echo ">>> Konfiguration schreiben (${ENV_FILE}) ..."
mkdir -p "$ENV_DIR"
if [ ! -f "$ENV_FILE" ]; then
  [ -n "$PUBLIC_URL_IN" ] || die "PUBLIC_URL_IN fehlt für die Erstkonfiguration"
  tmp_env="$tmpd/nozcast.env"
  cat > "$tmp_env" <<ENVEOF
# Nozcast-Konfiguration – geschrieben vom Nozcast-Proxmox-Installer.
# Nach Änderungen: systemctl restart ${SERVICE_NAME}
# Hinweis: NOZCAST_PUBLIC_URL muss auf die Adresse zeigen, die Clients nutzen
# (bei Reverse-Proxy die https-URL), NOZCAST_TRUSTED_PROXIES ggf. setzen.
NOZCAST_ADDR=:${APP_PORT}
NOZCAST_PUBLIC_URL=${PUBLIC_URL_IN}
NOZCAST_DATA_DIR=${DATA_DIR}
NOZCAST_DOWNLOADS_DIR=${DOWNLOADS_DIR}
NOZCAST_LOG_FORMAT=text
NOZCAST_LOG_LEVEL=info
NOZCAST_MIN_FREE_GB=${MIN_FREE_GB_IN}
NOZCAST_REFRESH_INTERVAL=1h
NOZCAST_BACKUP_KEEP=7
NOZCAST_EXPLORE_COUNTRIES=${EXPLORE_COUNTRIES_IN}
NOZCAST_FEED_ALERT_DAYS=3
NOZCAST_AUTO_DELETE=false
TZ=${TZ_IN}
ENVEOF
  chown "$SVC_USER:$SVC_GROUP" "$tmp_env" 2>/dev/null || true
  chmod 0600 "$tmp_env"
  mv -f "$tmp_env" "$ENV_FILE"
  chown "$SVC_USER:$SVC_GROUP" "$ENV_DIR" 2>/dev/null || true
  chmod 0750 "$ENV_DIR"
  ok "Konfiguration erstellt: ${ENV_FILE} (0600, ${SVC_USER})"
else
  chown "$SVC_USER:$SVC_GROUP" "$ENV_FILE" 2>/dev/null || true
  chmod 0600 "$ENV_FILE"
  if [ "$FORCE_PORT" = "1" ]; then
    sed -i "s|^NOZCAST_ADDR=.*|NOZCAST_ADDR=:${APP_PORT}|" "$ENV_FILE"
    ok "Port in ${ENV_FILE} auf ${APP_PORT} gesetzt (--port)"
  else
    ok "Bestehende Konfiguration bleibt erhalten: ${ENV_FILE}"
  fi
fi

echo ">>> systemd-Unit schreiben (${UNIT_DIR}/${SERVICE_UNIT}) ..."
mkdir -p "$UNIT_DIR"
cat > "${UNIT_DIR}/${SERVICE_UNIT}" <<UNIT
[Unit]
Description=Nozcast – self-hosted podcast server
Documentation=${UPSTREAM_URL}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_GROUP}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_PATH}
Restart=always
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
UNIT

echo ">>> Service aktivieren + (neu) starten ..."
systemctl daemon-reload
systemctl enable "${SERVICE_UNIT}" >/dev/null 2>&1 || true
systemctl restart "${SERVICE_UNIT}"
ok "Setup abgeschlossen. Log: /var/log/nozcast-setup.log"
INNEREOF
}

run_inner_setup() {
  local ct_id="$1"
  header "⚙️  Installiere Nozcast im Container $ct_id"

  local host_dns tz_in ct_ip public_url
  host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
             | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)

  tz_in="$TZ_NAME"
  if [[ -z "$tz_in" ]]; then
    if [[ -r /etc/timezone ]]; then
      tz_in=$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)
    elif [[ -L /etc/localtime ]]; then
      tz_in=$(readlink /etc/localtime | sed 's#.*/zoneinfo/##')
    fi
  fi
  [[ -n "$tz_in" ]] || tz_in="Europe/Berlin"
  if ! [[ "$tz_in" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]]; then
    warn "Host-Zeitzone '${tz_in}' ungültig – nutze Europe/Berlin"
    tz_in="Europe/Berlin"
  fi

  ct_ip=$(get_ct_ip "$ct_id")
  [[ -n "$ct_ip" ]] || die "Container-IP konnte nicht ermittelt werden."
  public_url="http://${ct_ip}:${APP_PORT}"
  FORCE_PORT_FLAG="0"
  $PORT_SET && FORCE_PORT_FLAG="1"

  write_inner_script
  pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
  if ! pct exec "$ct_id" -- env \
      APP_DIR="$APP_DIR" \
      DATA_DIR="$DATA_DIR" \
      DOWNLOADS_DIR="$DOWNLOADS_DIR" \
      BIN_PATH="$BIN_PATH" \
      ENV_DIR="$ENV_DIR" \
      ENV_FILE="$ENV_FILE" \
      UNIT_DIR="$UNIT_DIR" \
      GO_ROOT="$GO_ROOT" \
      SERVICE_NAME="$SERVICE_NAME" \
      APP_PORT="$APP_PORT" \
      TZ_IN="$tz_in" \
      NOZCAST_VERSION_IN="$NOZCAST_VERSION" \
      PUBLIC_URL_IN="$public_url" \
      FORCE_PORT="$FORCE_PORT_FLAG" \
      MIN_FREE_GB_IN="$MIN_FREE_GB" \
      EXPLORE_COUNTRIES_IN="$EXPLORE_COUNTRIES" \
      HOST_DNS="${host_dns:-1.1.1.1}" \
      bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/nozcast-setup.log'; then
    err "In-Container-Setup fehlgeschlagen – Details im Log oben (Setup-Log: ${SETUP_LOG_IN_CT})."
    return 1
  fi
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
  local ct_id="$1" tries=0 code="" body="" ver="" ct_ip="" host_code=""

  header "✅ Verifikation"

  local active=false
  for ((tries = 1; tries <= 30; tries++)); do
    if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=true
      break
    fi
    sleep 1
  done
  if $active; then
    ok "Service ${SERVICE_NAME} läuft (systemctl is-active)"
  else
    pct exec "$ct_id" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
    pct exec "$ct_id" -- journalctl -u "$SERVICE_NAME" -n 60 --no-pager || true
    pct exec "$ct_id" -- ss -ltnp 2>/dev/null || true
    die "Service ${SERVICE_NAME} läuft nicht.
  Debug: pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e && pct exec $ct_id -- systemctl status ${SERVICE_NAME}"
  fi

  INSTALLED_VERSION=""
  tries=0
  code="000"
  while true; do
    code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
      body=$(pct exec "$ct_id" -- curl -s --max-time 3 \
             "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
      ver=$(printf '%s' "$body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | tr -d '\n')
      [[ -n "$ver" ]] && INSTALLED_VERSION="$ver"
      ok "Health-Check im Container: HTTP 200 (${HEALTH_PATH}${INSTALLED_VERSION:+, Version ${INSTALLED_VERSION}})"
      break
    fi
    tries=$((tries + 1))
    if (( tries >= 45 )); then
      pct exec "$ct_id" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
      pct exec "$ct_id" -- journalctl -u "$SERVICE_NAME" -n 60 --no-pager || true
      die "Nozcast-Health-Check antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).
  Debug: pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e --no-pager | tail -50"
    fi
    sleep 2
  done

  ct_ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ct_ip" ]]; then
    host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                "http://${ct_ip}:${APP_PORT}${HEALTH_PATH}" || true)
    if [[ "$host_code" == "200" ]]; then
      ok "Vom Host erreichbar: http://${ct_ip}:${APP_PORT} (HTTP 200 auf ${HEALTH_PATH})"
    else
      warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${APP_PORT}${HEALTH_PATH})."
      info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
    fi
  else
    warn "Container-IP konnte nicht ermittelt werden."
  fi
}

# ── Admin-Konto per CLI anlegen (nur wenn noch kein Konto existiert) ───────
bootstrap_admin() {
  local ct_id="$1" code="" out=""
  ADMIN_CREATED=false
  ADMIN_EXISTS=false
  ADMIN_PASSWORD=""
  if $NO_ADMIN; then
    info "Admin-Konto wird nicht automatisch angelegt (--no-admin) – bitte beim ersten Besuch in der Web-UI einrichten."
    return 0
  fi
  # /connexion: 200 = Konto existiert (Login-Seite), 303 = Redirect nach /bienvenue (kein Konto)
  code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
         "http://127.0.0.1:${APP_PORT}/connexion" 2>/dev/null || true)
  case "$code" in
    200)
      ADMIN_EXISTS=true
      ok "Admin-Konto existiert bereits – bleibt unverändert (kein Reset)."
      return 0
      ;;
    302|303|307)
      ;;
    *)
      warn "Konto-Status nicht lesbar (HTTP ${code:-unbekannt} auf /connexion) – bitte in der Web-UI anlegen."
      return 0
      ;;
  esac
  out=$(pct exec "$ct_id" -- runuser -u "$APP_SLUG" -- env ENV_FILE="$ENV_FILE" BIN_PATH="$BIN_PATH" ADMIN_USER="$ADMIN_USER" \
        /bin/sh -c 'set -a; . "$ENV_FILE"; set +a; exec "$BIN_PATH" password "$ADMIN_USER"' 2>&1) || {
    warn "Admin-Konto konnte nicht automatisch angelegt werden:
  ${out:-<keine Ausgabe>}
  Manuell: pct exec $ct_id -- runuser -u nozcast -- env $(printf 'ENV_FILE=%s BIN_PATH=%s' "$ENV_FILE" "$BIN_PATH") /bin/sh -c 'set -a; . \"\$ENV_FILE\"; set +a; exec \"\$BIN_PATH\" password $ADMIN_USER'"
    return 0
  }
  ADMIN_PASSWORD=$(printf '%s\n' "$out" | sed -n 's/^Password: //p' | tr -d '\r' | sed -n '1p')
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    ADMIN_CREATED=true
    ok "Admin-Konto angelegt: ${ADMIN_USER}"
  else
    warn "Admin-Ausgabe ohne Passwortzeile: ${out:-<leer>}"
  fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
  header "🎙️  Nozcast ist bereit!"

  local ct_ip=""
  ct_ip=$(get_ct_ip "$CT_ID")
  [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"

  local rootfs storage_info disk_info
  rootfs=$(pct config "$CT_ID" 2>/dev/null | LC_ALL=C awk -F': ' '/^rootfs/ {print $2; exit}' || true)
  storage_info="${CT_STORAGE:-}"
  [[ -z "$storage_info" && -n "$rootfs" ]] && storage_info="${rootfs%%:*}"
  disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  [[ -n "$disk_info" ]] || disk_info="${CT_ROOTFS}G"

  echo ""
  echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo -e "  ${GREEN}  🌐 Web-UI:     http://${ct_ip}:${APP_PORT}${NC}"
  echo -e "  ${GREEN}  🩺 Health:     http://${ct_ip}:${APP_PORT}${HEALTH_PATH}${NC}"
  echo -e "  ${GREEN}  🖥️  Container: ${CT_ID} (${CT_HOSTNAME})${NC}"
  if [[ -n "$INSTALLED_VERSION" ]]; then
    echo -e "  ${GREEN}  📦 Version:    Nozcast ${INSTALLED_VERSION}${NC}"
  fi
  echo -e "  ${GREEN}  ⚙️  Ressourcen: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${disk_info} Disk${storage_info:+ (${storage_info})}${NC}"
  echo -e "  ${GREEN}  📁 Daten:      ${DATA_DIR} (SQLite) · ${DOWNLOADS_DIR} (Podcasts)${NC}"
  echo -e "  ${GREEN}  📝 Config:     ${ENV_FILE} (0600, User ${APP_SLUG})${NC}"
  if $ADMIN_CREATED; then
    echo -e "  ${GREEN}${BOLD}  👤 Login:      ${ADMIN_USER} / ${ADMIN_PASSWORD}   (Nozcast-Admin)${NC}"
  fi
  echo -e "  ${GREEN}  🐚 Terminal:   pct enter ${CT_ID}${NC}"
  if [[ -n "$CT_PASSWORD" ]]; then
    echo -e "  ${GREEN}  🔑 Container:  root / ${CT_PASSWORD}  (nur für die Container-Konsole)${NC}"
  fi
  echo -e "  ${GREEN}  🔧 Installer:  v${INSTALLER_VERSION} (Upstream: ${UPSTREAM_URL})${NC}"
  echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
  echo ""
  echo -e "  ${CYAN}Erste Schritte:${NC}"
  if $ADMIN_CREATED; then
    echo "  1. URL oben öffnen und mit dem Admin-Konto anmelden:"
    echo "       Benutzer: ${ADMIN_USER}   Passwort: ${ADMIN_PASSWORD}"
    echo "     (Das Konto wurde automatisch angelegt. Bitte das Passwort nach dem"
    echo "     ersten Login unter Réglages → Change password ändern.)"
    echo "     Weitere Personen legst du als Admin unter Utilisateurs → Users an."
  elif $ADMIN_EXISTS; then
    echo "  1. URL oben öffnen und mit dem bestehenden Admin-Konto anmelden"
    echo "     (Konto blieb unverändert – kein Passwort-Reset)."
  else
    echo "  1. URL oben öffnen → beim ersten Besuch das Administrator-Konto anlegen"
    echo "     (Name + Passwort). Es gibt keine offene Registrierung – weitere"
    echo "     Personen legst du als Admin unter Utilisateurs → Users an."
  fi
  echo "  2. Podcasts hinzufügen: RSS-URL, Apple-Podcasts-Seite, Website oder OPML-Import."
  echo "     Downloads liegen als normale Dateien unter ${DOWNLOADS_DIR}/<podcast>/<jahr>/."
  echo "  3. Android-App (APK, Obtainium-fähig): https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases"
  echo "     In der App Server-Adresse http://${ct_ip}:${APP_PORT} und einen API-Token"
  echo "     (Web-UI → Réglages → API tokens) eintragen."
  echo "  4. Eigene Einstellungen (ntfy-Benachrichtigung, Podcast-Index-Keys, öffentliche URL"
  echo "     hinter Reverse-Proxy): ${ENV_FILE} bearbeiten, dann:"
  echo "       pct exec ${CT_ID} -- systemctl restart ${SERVICE_NAME}"
  echo ""
  echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
  echo "  Status:    ${ONE_LINER} --status"
  echo "  Update:    ${ONE_LINER} --update"
  echo "  Deinstall: ${ONE_LINER} --uninstall"
  echo "  Installer: ${RAW_URL}"
  echo "  Logs:      pct exec ${CT_ID} -- journalctl -u ${SERVICE_NAME} -f"
  echo "  Konsole:   pct enter ${CT_ID}"
  echo ""
  warn "Kein HTTPS eingebaut: Port ${APP_PORT} nur im LAN/VPN nutzen – nicht ins Internet öffnen."
  warn "Für HTTPS/Zugriff von außen: Reverse-Proxy davorschalten und NOZCAST_PUBLIC_URL +"
  warn "  NOZCAST_TRUSTED_PROXIES in ${ENV_FILE} setzen (README → Sicherheit)."
  warn "Daten liegen im CT-Disk (${CT_ROOTFS} GB) und wachsen mit den Podcasts. Vergrößern:"
  warn "  pct resize ${CT_ID} rootfs +50G   |   Backups: vzdump ${CT_ID} – kein Backup, kein Mitleid."
  if [[ "$CT_IP" == "dhcp" ]]; then
    warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router, damit die URL stabil bleibt."
  fi
}

# ── Bestehende Env lesen (für --update: Port übernehmen) ───────────────────
read_existing_settings() {
  local ct_id="$1" addr="" listen_port=""
  addr=$(pct exec "$ct_id" -- sed -n 's/^NOZCAST_ADDR=//p' "$ENV_FILE" 2>/dev/null \
         | tr -d '\r' | awk 'NF { print; exit }' || true)
  if ! $PORT_SET && [[ -n "$addr" ]]; then
    listen_port="${addr##*:}"
    if [[ "$listen_port" =~ ^[0-9]+$ ]]; then
      APP_PORT="$listen_port"
    fi
  fi
}

read_health_version() {
  local ct_id="$1" body=""
  body=$(pct exec "$ct_id" -- curl -s --max-time 3 \
         "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
  printf '%s' "$body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' | tr -d '\n'
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
  header "🎙️  Installiere Nozcast (LXC)"
  info "Installer-Version: v${INSTALLER_VERSION}"

  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (auf dem Proxmox-Host)."
  fi
  if ! command -v pct >/dev/null 2>&1; then
    die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
  fi

  detect_interactive

  local existing
  existing=$(find_ct_id_by_hostname || true)
  if [[ -n "$existing" ]]; then
    if $FORCE_RECREATE; then
      warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
      warn "ALLE Daten in diesem Container (Podcasts unter ${DOWNLOADS_DIR}) gehen verloren!"
      pct stop "$existing" || true
      pct destroy "$existing" --purge
    elif $INTERACTIVE && ask_yes_no "Container $existing ($CT_HOSTNAME) existiert bereits – Update durchführen?" j; then
      UPDATE=true
      do_update
      exit 0
    else
      die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.
  Update:  ${ONE_LINER} --update
  Neu aufsetzen:  ${ONE_LINER} --force"
    fi
  fi

  prompt_ct_settings
  validate_settings

  CURRENT_STAGE="Template"
  header "🧱 Container-Template"
  local arch
  arch=$(host_arch)
  if [[ -z "$arch" ]]; then
    die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
  fi
  info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"
  local tpl="" tpl_ver tpl_candidate
  for tpl_ver in 13 12; do
    tpl_candidate=$(pveam available --section system 2>/dev/null \
      | LC_ALL=C awk -v p="^debian-${tpl_ver}-standard_" -v a="_${arch}.tar" \
          '$2 ~ p && index($2, a) { print $2 }' | sort -V | tail -n1 || true)
    if [[ -n "$tpl_candidate" ]]; then
      tpl="$tpl_candidate"
      break
    fi
    if (( tpl_ver == 13 )); then
      info "Kein Debian-13-Template (${arch}) gefunden – aktualisiere Liste ..."
      pveam update >/dev/null 2>&1 || true
      tpl_candidate=$(pveam available --section system 2>/dev/null \
        | LC_ALL=C awk -v p="^debian-13-standard_" -v a="_${arch}.tar" \
            '$2 ~ p && index($2, a) { print $2 }' | sort -V | tail -n1 || true)
      if [[ -n "$tpl_candidate" ]]; then
        tpl="$tpl_candidate"
        break
      fi
    fi
  done
  [[ -n "$tpl" ]] || die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available --section system)."

  local tpl_suffix="${tpl%.tar*}"
  tpl_suffix="${tpl_suffix##*_}"
  if [[ "$tpl_suffix" != "$arch" ]]; then
    die "Template '${tpl}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).
  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
  fi

  local tpl_storage="${TEMPLATE_STORAGE:-local}"
  TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }' || true)
  if [[ -z "$TEMPLATE_VOLID" ]]; then
    info "Lade Template ${tpl} nach ${tpl_storage}"
    pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true
    TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
      {
        line = $0
        sub(/^.*\//, "", line)
        sub(/[[:space:]].*$/, "", line)
        if (line == b) { print $1; exit }
      }' || true)
  fi
  [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."
  ok "Template: ${TEMPLATE_VOLID}"

  CURRENT_STAGE="Storage-Wahl"
  select_storage

  CURRENT_STAGE="Container-Erstellung"
  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_free_id)
    info "Nächste freie CT-ID: $CT_ID"
  fi
  if ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || (( CT_ID < 100 || CT_ID > 999999999 )); then
    die "Ungültige Container-ID: '$CT_ID' (100–999999999 erwartet)"
  fi
  if pct status "$CT_ID" &>/dev/null || { command -v qm >/dev/null 2>&1 && qm status "$CT_ID" &>/dev/null; }; then
    die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
  fi
  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null | tr -d '\n' || true)
    if [[ -z "$CT_PASSWORD" ]]; then
      CT_PASSWORD="${APP_SLUG}-$(date +%s)"
    fi
  fi

  header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
  local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
  if [[ -n "$CT_GATEWAY" ]]; then
    net0+=",gateway=${CT_GATEWAY}"
  fi
  net0+=",firewall=0"

  pct create "$CT_ID" "$TEMPLATE_VOLID" \
    --hostname "$CT_HOSTNAME" \
    --cores "$CT_CORES" \
    --memory "$CT_MEMORY" \
    --swap "$CT_SWAP" \
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
    --net0 "$net0" \
    --unprivileged "$UNPRIV" \
    --features "nesting=1,keyctl=1" \
    --onboot 1 \
    --start 1 \
    --password "$CT_PASSWORD" \
    --description "Nozcast - self-hosted podcast server - https://github.com/Antemeri/nozcast"
  verify_ct_started "$CT_ID"

  # PVE 9 setzt onboot nicht zuverlässig aus --onboot → explizit setzen und prüfen.
  pct set "$CT_ID" --onboot 1 >/dev/null
  local onboot_val
  onboot_val=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^onboot:/ { print $2; exit }' || true)
  if [[ "$onboot_val" != "1" ]]; then
    die "onboot konnte nicht auf 1 gesetzt werden (gelesen: '${onboot_val:-leer}')."
  fi
  ok "Container ${CT_ID} erstellt, gestartet, onboot=1"

  CURRENT_STAGE="Container-Start"
  wait_for_ct_network "$CT_ID"
  verify_ct_dns "$CT_ID"

  CURRENT_STAGE="App-Installation"
  run_inner_setup "$CT_ID"
  CURRENT_STAGE="Verifikation"
  verify_installation "$CT_ID"
  CURRENT_STAGE="Admin-Konto"
  bootstrap_admin "$CT_ID"
  CURRENT_STAGE="Zusammenfassung"
  print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  header "🔄 Update Nozcast (Daten in ${APP_DIR} bleiben erhalten)"

  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (auf dem Proxmox-Host)."
  fi

  local ct_id=""
  if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
  fi
  if [[ -z "$ct_id" ]]; then
    die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.
  Erst installieren:  ${ONE_LINER}"
  fi
  CT_ID="$ct_id"

  ensure_ct_running "$ct_id"
  verify_ct_dns "$ct_id"
  read_existing_settings "$ct_id"

  OLD_VERSION=$(read_health_version "$ct_id")
  if [[ -n "$OLD_VERSION" ]]; then
    info "Installierte Version: ${OLD_VERSION}"
  else
    warn "Konnte die installierte Version nicht lesen (Health-Check) – installiere neu."
  fi

  run_inner_setup "$ct_id"
  verify_installation "$ct_id"
  bootstrap_admin "$ct_id"

  if [[ -n "$OLD_VERSION" && -n "$INSTALLED_VERSION" && "$OLD_VERSION" != "$INSTALLED_VERSION" ]]; then
    ok "Update abgeschlossen: ${OLD_VERSION} → ${INSTALLED_VERSION} (Daten blieben erhalten)"
  else
    ok "Update abgeschlossen: ${INSTALLED_VERSION:-Nozcast ist aktuell} (Daten blieben erhalten)"
  fi
  print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
  CURRENT_STAGE="Uninstall"
  header "🗑️  Deinstalliere Nozcast"

  local ct_id
  if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
  fi
  if [[ -z "$ct_id" ]]; then
    warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
    return 0
  fi
  CT_ID="$ct_id"

  warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
  warn "ALLE Daten gehen verloren: Podcasts, Datenbank, Konten unter ${APP_DIR}!"
  if ! $ASSUME_YES; then
    if $NON_INTERACTIVE; then
      die "Uninstall im non-interactive Modus benötigt --yes.
  Erzwingen:  ${ONE_LINER} --uninstall --yes"
    fi
    local answer=""
    if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
      die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen:  ${ONE_LINER} --uninstall --yes"
    fi
    if [[ "$answer" != "ja" ]]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi
  pct stop "$ct_id" || true
  pct destroy "$ct_id" --purge
  ok "Container ${ct_id} (${APP_NAME}) entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
  CURRENT_STAGE="Status"
  header "📊 Status Nozcast"
  info "Installer-Version: v${INSTALLER_VERSION} | Upstream: ${UPSTREAM_OWNER}/${UPSTREAM_REPO}"

  local ct_id=""
  if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
  fi
  if [[ -z "$ct_id" ]]; then
    warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
    info "Installieren:  ${ONE_LINER}"
    return 0
  fi
  CT_ID="$ct_id"

  pct list 2>/dev/null | awk -v id="$ct_id" '$1==id { print "Container:  " $1 " (" $2 ") – " $NF }' || true

  local state
  state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" != "running" ]]; then
    warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Web-UI ohne Start nicht prüfbar."
    info "Starten:    pct start $ct_id"
    return 0
  fi

  read_existing_settings "$ct_id"

  if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    ok "Service:   ${SERVICE_NAME} läuft (systemctl is-active)"
  else
    err "Service:   ${SERVICE_NAME} läuft NICHT"
    info "Logs:      pct exec $ct_id -- journalctl -u ${SERVICE_NAME} -e"
  fi

  INSTALLED_VERSION=$(read_health_version "$ct_id")
  if [[ -n "$INSTALLED_VERSION" ]]; then
    info "Version:   Nozcast ${INSTALLED_VERSION}"
  else
    warn "Version:   nicht lesbar (/healthz)"
  fi

  local code=""
  code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
         "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
  if [[ "$code" == "200" ]]; then
    ok "Health:    im Container HTTP 200 (${HEALTH_PATH} auf Port ${APP_PORT})"
  else
    warn "Health:    im Container HTTP ${code:-unbekannt} (${HEALTH_PATH} auf Port ${APP_PORT})"
  fi

  local ip host_code=""
  ip=$(get_ct_ip "$ct_id")
  if [[ -n "$ip" ]]; then
    host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                "http://${ip}:${APP_PORT}${HEALTH_PATH}" || true)
    if [[ "$host_code" == "200" ]]; then
      ok "Web-UI:    http://${ip}:${APP_PORT}  (HTTP 200)"
    else
      warn "Web-UI:    HTTP-Code ${host_code:-unbekannt} von http://${ip}:${APP_PORT}"
    fi
    info "Daten:     ${APP_DIR} | Port: ${APP_PORT} | Config: ${ENV_FILE}"
  else
    warn "Container hat keine IP (läuft er?)."
  fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
: >> "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true
# Vollständiges Log mitschneiden (chmod 600 – enthält generierte Passwörter)
exec > >(tee -a "$LOG_FILE") 2>&1

if $UNINSTALL; then
  do_uninstall
elif $UPDATE; then
  do_update
elif $STATUS_CHECK; then
  do_status
else
  do_install
fi
