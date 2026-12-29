#!/usr/bin/env bash
# =============================================================================
#  🧪 Nozcast-Proxmox – Mock-Harness
#  Testet install/nozcast.sh End-to-End gegen gemockte Proxmox-/Container-
#  Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pveam/pvesm/pvesh/curl/dpkg/git/apt-get/systemctl/useradd/... als Mocks
#   - Inner-Script läuft ECHT im Sandbox-Baum (Pfade per Env umgeschrieben;
#     Fake-Go-Tarball von go.dev/dl wird entpackt und der Build gemockt)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install/nozcast.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/nozcast-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
ASSETS="$MK/assets"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
STASH="$ASSETS/stash"
CASES="$MK/cases"
mkdir -p "$MK/etc" "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/usr/local/bin" \
         "$HOSTBIN" "$INNERBIN" "$STASH" "$CASES" "$ASSETS/go-stub/go/bin"
CT_IP="10.120.5.42"

echo "$CT_IP" > "$MK/ct_ip_seed"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t() { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
  if [[ "$2" == "$1" ]]; then pass "exit=$2 (erwartet $1)"; else fail "exit=$2, erwartet $1"; dump_case; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; dump_case; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"; dump_case
  else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() { if [[ -e "$1" ]]; then pass "Datei: ${1##*/}"; else fail "Datei fehlt: $1"; dump_case; fi; }
assert_no_file() { if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1##*/}"; else fail "Datei existiert (sollte nicht): $1"; fi; }
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "${1##*/} enthält: $2"
  else fail "${1##*/} enthält NICHT: $2"; dump_case; fi
}
assert_no_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "${1##*/} enthält (sollte nicht): $2"
  else pass "${1##*/} enthält nicht (korrekt): $2"; fi
}
assert_calls() { # COUNT needle
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; dump_case; fi
}
assert_no_calls() {
  local needle="$1" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
  else fail "Calls >0 (unerwartet): $needle (ist $got)"; dump_case; fi
}
dump_case() {
  echo "---- out.log ($CUR_NAME) ----"; tail -n 50 "$CUR_DIR/out.log" 2>/dev/null
  echo "---- calls.log (letzte 25) ----"; tail -n 25 "$HS/calls.log" 2>/dev/null
}

realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}

link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
  stat id uname hostname wc sleep sha256sum ln base64 true false
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
  mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname tee \
  openssl wc ln base64 mktemp sha256sum tar gzip true false
ln -sf "$(realbin jq)" "$INNERBIN/jq"
ln -sf "$(realbin jq)" "$STASH/jq"

# ── Fake-Go-Tarball + go.dev-JSON (Assets, überleben State-Resets) ─────────
cat > "$ASSETS/go-stub/go/bin/go" <<'GOSTUB'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "build" ]; then
  [ -f "${HARNESS_STATE:-}/build_fail" ] && { echo "go mock: build fail" >&2; exit 1; }
  out=""; ver="0.15.2"; prev=""
  for a in "$@"; do
    [ "$prev" = "-o" ] && out="$a"
    case "$a" in *main.version=*) ver="${a##*main.version=}" ;; esac
    prev="$a"
  done
  [ -n "$out" ] || { echo "go mock: kein -o" >&2; exit 1; }
  [ -n "${HARNESS_STATE:-}" ] && echo "$ver" > "$HARNESS_STATE/installed_version"
  cat > "$out" <<BIN
#!/usr/bin/env bash
case "\${1:-}" in
  help) echo "Usage: nozcast ..."; exit 0 ;;
  password)
    echo "Name: \${2:-admin}"
    echo "Password: MockPass123456"
    [ -n "\${HARNESS_STATE:-}" ] && touch "\$HARNESS_STATE/account_exists"
    exit 0 ;;
  *) exit 0 ;;
esac
BIN
  chmod +x "$out"
  exit 0
fi
exit 0
GOSTUB
chmod +x "$ASSETS/go-stub/go/bin/go"
tar --owner=0 --group=0 -czf "$ASSETS/go_tarball.tgz" -C "$ASSETS/go-stub" go
TAR_SHA=$(sha256sum "$ASSETS/go_tarball.tgz" | awk '{print $1}')
cat > "$ASSETS/godev.json" <<JSON
[{"version":"go1.27.5","files":[
  {"filename":"go1.27.5.linux-amd64.tar.gz","os":"linux","arch":"amd64","sha256":"$TAR_SHA"},
  {"filename":"go1.27.5.linux-arm64.tar.gz","os":"linux","arch":"arm64","sha256":"$TAR_SHA"}
]}]
JSON

# ── Mock-Binaries (Host + Inner) ───────────────────────────────────────────
cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-m" ]]; then cat "$HS/uname_m"; exit 0; fi
if [[ "${1:-}" == "-a" ]]; then echo "Linux mock 6.8.0 $(cat "$HS/uname_m")"; exit 0; fi
exec /bin/uname "$@"
EOF

cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "dpkg $*" >> "$HS/calls.log"
if [[ "${1:-}" == "--print-architecture" ]]; then cat "$HS/arch"; exit 0; fi
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "curl $*" >> "$HS/calls.log"
url=""; outfile=""; wfmt=""; prev=""
for a in "$@"; do
  case "$prev" in -o) outfile="$a" ;; -w) wfmt="$a" ;; esac
  case "$a" in http://*|https://*) url="$a" ;; esac
  prev="$a"
done
ver() { cat "$HS/installed_version" 2>/dev/null || echo "0.15.2"; }
case "$url" in
  "https://go.dev/dl/?mode=json&include=all")
    [[ -n "$outfile" ]] || exit 1
    cp "$MK/assets/godev.json" "$outfile"; exit 0 ;;
  https://go.dev/dl/go*.tar.gz)
    [[ -n "$outfile" ]] || exit 1
    if [[ -f "$HS/go_sha_bad" ]]; then printf 'kaputt' > "$outfile"; exit 0; fi
    cp "$MK/assets/go_tarball.tgz" "$outfile"; exit 0 ;;
  http://127.0.0.1:*)
    if [[ "$url" == *"/healthz"* ]]; then
      if [[ -n "${MKROOT:-}" ]]; then
        if [[ -f "$HS/fail_web" || ! -f "$HS/svc_active" ]]; then
          [[ "$wfmt" == *http_code* ]] && echo "000"; exit 7
        fi
        if [[ "$wfmt" == *http_code* ]]; then echo 200; else printf '{"status":"ok","version":"%s"}' "$(ver)"; fi
        exit 0
      else
        if [[ -f "$HS/host_curl_fail" ]]; then [[ "$wfmt" == *http_code* ]] && echo 000; exit 7; fi
        if [[ "$wfmt" == *http_code* ]]; then echo 200; else printf '{"status":"ok","version":"%s"}' "$(ver)"; fi
        exit 0
      fi
    fi
    if [[ "$url" == *"/connexion"* ]]; then
      if [[ -f "$HS/fail_web" ]]; then [[ "$wfmt" == *http_code* ]] && echo 000; exit 7; fi
      if [[ -f "$HS/account_exists" ]]; then code=200; else code=303; fi
      [[ "$wfmt" == *http_code* ]] && echo "$code"
      exit 0
    fi
    ;;
  http://10.*|http://192.168.*)
    if [[ -f "$HS/host_curl_fail" ]]; then [[ "$wfmt" == *http_code* ]] && echo 000; exit 7; fi
    if [[ "$wfmt" == *http_code* ]]; then echo 200; else printf '{"status":"ok","version":"%s"}' "$(ver)"; fi
    exit 0 ;;
esac
echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "git $*" >> "$HS/calls.log"
case "${1:-}" in
  ls-remote)
    [[ -f "$HS/git_fail" ]] && exit 128
    printf '1111111111111111111111111111111111111111\trefs/tags/server-v0.15.1\n'
    printf '2222222222222222222222222222222222222222\trefs/tags/server-v0.15.2\n'
    exit 0 ;;
  clone)
    [[ -f "$HS/clone_fail" ]] && { echo "mock: clone fail" >&2; exit 128; }
    branch=""; dest=""; prev=""
    for a in "$@"; do
      [[ "$prev" == "--branch" ]] && branch="$a"
      prev="$a"; dest="$a"
    done
    [[ -n "$dest" ]] || exit 1
    mkdir -p "$dest/cmd/nozcast"
    printf 'module github.com/Antemeri/nozcast\n\ngo 1.27.5\n' > "$dest/go.mod"
    printf 'package main\n' > "$dest/cmd/nozcast/main.go"
    printf '%s\n' "$branch" > "$HS/cloned_branch"
    exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
  for b in curl git jq; do
    [[ -e "$MK/assets/stash/$b" ]] && ln -sf "$MK/assets/stash/$b" "$MK/bin-inner/$b"
  done
  touch "$HS/apt_installed"
fi
exit 0
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"; shift || true
svc=""
for a in "$@"; do [[ "$a" == -* ]] && continue; svc="$a"; break; done
norm_unit() { case "$1" in *.service) printf '%s' "$1" ;; "") printf '' ;; *) printf '%s.service' "$1" ;; esac; }
need_unit() {
  local u; u=$(norm_unit "$svc")
  if [[ -n "$u" && ! -f "$unitdir/$u" ]]; then echo "mock-systemctl: $unitdir/$u fehlt" >&2; return 1; fi
  return 0
}
case "$sub" in
  daemon-reload) exit 0 ;;
  enable) echo "${svc:-nozcast}.service" >> "$HS/enabled_units"; exit 0 ;;
  restart|start)
    need_unit || exit 1
    if [[ -f "$HS/svc_fail" ]]; then echo "mock: restart fehlgeschlagen" >&2; exit 1; fi
    touch "$HS/svc_active"; echo "restart $svc" >> "$HS/restarts.log"; exit 0 ;;
  stop) rm -f "$HS/svc_active"; exit 0 ;;
  is-active)
    u=$(norm_unit "$svc")
    if [[ "$u" == "nozcast.service" && -f "$HS/svc_active" ]]; then exit 0; fi
    exit 3 ;;
  is-enabled) exit 0 ;;
  status) echo "mock: ${svc:-nozcast}.service active (mock)"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "-- mock journalctl: keine Einträge --"
exit 0
EOF

cat > "$MK/mock-useradd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "useradd $*" >> "$HS/calls.log"
touch "$HS/user_added"
exit 0
EOF

cat > "$MK/mock-id" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-u" ]]; then
  if [[ "${2:-}" == "nozcast" ]]; then
    if [[ -f "$HS/user_added" ]]; then echo 999; exit 0; else exit 1; fi
  fi
  echo 0; exit 0
fi
echo "uid=999(nozcast) gid=999(nozcast)"
exit 0
EOF

cat > "$MK/mock-chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-runuser" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "runuser $*" >> "$HS/calls.log"
if [[ -f "$HS/fail_admin" ]]; then echo "mock: runuser fail" >&2; exit 1; fi
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
exec "$@"
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "nozcast"
exit 0
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP\n'
printf '    inet %s/24 scope global eth0\n' "$IP"
exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
if [[ "${1:-}" == "hosts" ]]; then
  [[ -f "$HS/dns_hard_fail" ]] && exit 2
  if [[ -f "$HS/dns_fail" && ! -f "$MK/etc/resolv.conf" ]]; then exit 2; fi
  echo "2a03:2880:f10c:83:face:b00c:0:25de go.dev"
  exit 0
fi
exit 2
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-} ${2:-}" == "get /cluster/nextid" ]]; then
  printf '"%s"\n' "$(cat "$HS/nextid" 2>/dev/null || echo 125)"
  exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
  list) printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'; exit 0 ;;
  status)
    id="${2:-}"
    if /bin/grep -qw -- "$id" "$HS/qm_used" 2>/dev/null; then echo "status: running"; exit 0; fi
    exit 2 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ "${1:-}" == "status" ]]; then
  printf 'Name             Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %%\n'
  avail_lvm=939524096; avail_local=100663296
  [[ -f "$HS/thin_full" ]] && avail_lvm=8388608
  if [[ -f "$HS/all_full" ]]; then avail_lvm=8388608; avail_local=12582912; fi
  if [[ ! -f "$HS/no_thin" ]]; then
    printf 'local-lvm        lvmthin  active       1073741824       134217728       %s   12.50%%\n' "$avail_lvm"
  fi
  printf 'local            dir      active        134217728        33554432       %s   25.00%%\n' "$avail_local"
  exit 0
fi
exit 0
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
  list)
    printf 'NAME                                                         SIZE\n'
    for f in "$HS/templates"/*.tar.zst; do
      [[ -e "$f" ]] || continue
      printf 'local:vztmpl/%s    123.00MB\n' "${f##*/}"
    done
    exit 0 ;;
  available)
    if [[ ! -f "$HS/no_deb13" ]]; then
      printf 'system          debian-13-standard_13.6-1_amd64.tar.zst\n'
      printf 'system          debian-13-standard_13.6-1_arm64.tar.zst\n'
    fi
    printf 'system          debian-12-standard_12.12-1_amd64.tar.zst\n'
    exit 0 ;;
  update) exit 0 ;;
  download)
    mkdir -p "$HS/templates"
    touch "$HS/templates/${3:-template}"
    exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
[[ $# -gt 0 ]] && shift
[[ $# -gt 0 ]] && shift
case "$cmd" in
  list)
    printf 'VMID       Status     Lock  Name\n'
    [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
    exit 0 ;;
  status)
    f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(cat "$f")"; exit 0 ;;
  create)
    if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
    tmpl="$1"; shift
    { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
    base="${tmpl##*/}"
    if [[ ! -f "$HS/templates/$base" ]]; then echo "mock: Template $base fehlt" >&2; exit 2; fi
    hostname="ct-$id"; rootfs="local:16"; prev=""
    for a in "$@"; do
      [[ "$prev" == "--hostname" ]] && hostname="$a"
      [[ "$prev" == "--rootfs" ]] && rootfs="$a"
      prev="$a"
    done
    printf '%s\n' "$rootfs" > "$HS/ct_${id}.rootfs"
    echo "$id running $hostname" >> "$HS/ct_list"
    echo running > "$HS/ct_${id}.status"
    echo "$hostname" > "$HS/ct_${id}.hostname"
    if [[ -f "$HS/spawn_fail" ]]; then
      echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
      sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
      echo stopped > "$HS/ct_${id}.status"
      exit 0
    fi
    exit 0 ;;
  start)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    if [[ -f "$HS/spawn_fail" ]]; then echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2; exit 1; fi
    echo running > "$HS/ct_${id}.status"
    sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  stop)
    [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo stopped > "$HS/ct_${id}.status"
    sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  destroy)
    sed -i "/^$id /d" "$HS/ct_list"
    rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname "$HS/ct_${id}.rootfs
    rm -f "$HS/account_exists" "$HS/svc_active"
    exit 0 ;;
  set) exit 0 ;;
  push)
    src="$1"; dst="$2"
    mkdir -p "$MK$(dirname "$dst")"
    cp "$src" "$MK$dst"
    if [[ "$(basename "$dst")" == "setup-inner.sh" ]]; then
      sed -i "s|^export PATH=.*|export PATH=\"$MK/bin-inner\"|" "$MK$dst"
      sed -i "s|/etc/localtime|$MK/etc/localtime|g; s|/etc/timezone|$MK/etc/timezone|g" "$MK$dst"
    fi
    exit 0 ;;
  config)
    hn=$(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)
    rarg=$(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo "local:16")
    rsize="${rarg##*:}"
    echo "hostname: $hn"
    echo "onboot: 1"
    echo "unprivileged: 1"
    echo "rootfs: ${rarg},size=${rsize}G"
    exit 0 ;;
  exec)
    [[ "${1:-}" == "--" ]] && shift
    envs=()
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ $# -gt 0 && "$1" == *=* && "$1" != -* ]]; do envs+=("$1"); shift; done
    fi
    if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2; exit 255
    fi
    rewrite_path() {
      local a="$1"
      case "$a" in *"$MK"*) printf '%s' "$a"; return ;; esac
      a="${a//\/var\/lib\/nozcast/$MK/var/lib/nozcast}"
      a="${a//\/usr\/local\/go/$MK/usr/local/go}"
      a="${a//\/usr\/local\/bin/$MK/usr/local/bin}"
      a="${a//\/etc\//$MK/etc/}"
      a="${a//\/root\//$MK/root/}"
      a="${a//\/var\/log/$MK/var/log}"
      printf '%s' "$a"
    }
    newargs=()
    for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
    newenvs=()
    for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
    exec env -i PATH="$MK/bin-inner" HARNESS_STATE="$HS" MKROOT="$MK" TMPDIR="$MK/tmp" \
      HOME="$MK/root" TERM=dumb LANG=C.UTF-8 \
      ${newenvs[@]+"${newenvs[@]}"} "${newargs[@]}"
    ;;
  *) exit 0 ;;
esac
EOF

chmod +x "$MK"/mock-* "$ASSETS/go-stub/go/bin/go"
ln -sf "$MK/mock-uname"    "$HOSTBIN/uname"
ln -sf "$MK/mock-uname"    "$INNERBIN/uname"
ln -sf "$MK/mock-curl"     "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"      "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam"    "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"    "$HOSTBIN/pvesm"
ln -sf "$MK/mock-pvesh"    "$HOSTBIN/pvesh"
ln -sf "$MK/mock-qm"       "$HOSTBIN/qm"
ln -sf "$MK/mock-dpkg"     "$HOSTBIN/dpkg"
ln -sf "$MK/mock-sleep"    "$HOSTBIN/sleep"
ln -sf "$MK/mock-curl"     "$INNERBIN/curl"
ln -sf "$MK/mock-git"      "$INNERBIN/git"
ln -sf "$MK/mock-sleep"    "$INNERBIN/sleep"
ln -sf "$MK/mock-aptget"   "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"
ln -sf "$MK/mock-useradd"  "$INNERBIN/useradd"
ln -sf "$MK/mock-id"       "$INNERBIN/id"
ln -sf "$MK/mock-chown"    "$INNERBIN/chown"
ln -sf "$MK/mock-runuser"  "$INNERBIN/runuser"
ln -sf "$MK/mock-getent"   "$INNERBIN/getent"
ln -sf "$MK/mock-hostname" "$INNERBIN/hostname"
ln -sf "$MK/mock-ip"       "$INNERBIN/ip"
ln -sf "$MK/mock-curl"     "$STASH/curl"
ln -sf "$MK/mock-git"      "$STASH/git"

seed_state() {
  rm -rf "${MK:?}/state" "${MK:?}/var" "${MK:?}/etc" "${MK:?}/usr" "${MK:?}/root" "${MK:?}/tmp"
  mkdir -p "$HS" "$MK/var/lib/nozcast" "$MK/etc/ssl/certs" "$MK/etc/systemd/system" \
           "$MK/usr/local/bin" "$MK/usr/local/go" "$MK/root" "$MK/tmp" "$MK/var/log"
  echo "$CT_IP" > "$HS/ct_ip"
  echo "x86_64" > "$HS/uname_m"
  echo "amd64" > "$HS/arch"
  echo "125" > "$HS/nextid"
  : > "$HS/ct_list"
  : > "$HS/qm_used"
  : > "$HS/calls.log"
  touch "$MK/etc/ssl/certs/ca-certificates.crt"
}

host_run() {
  ( unshare -rm env -i PATH="$HOSTBIN" HARNESS_STATE="$HS" NOZCAST_LOG_FILE="$CUR_DIR/install.log" \
      TERM=dumb LANG=C.UTF-8 bash "$SCRIPT" "$@" )
}
bash_c_run() { # "$code" dann args wie bash -c
  local code="$1"; shift
  ( unshare -rm env -i PATH="$HOSTBIN" HARNESS_STATE="$HS" NOZCAST_LOG_FILE="$CUR_DIR/install.log" \
      TERM=dumb LANG=C.UTF-8 bash -c "$code" "$@" )
}

run_case() { # name expected_exit cmd...
  local name="$1" expected="$2"; shift 2
  local rc
  "$@" > "$CUR_DIR/out.log" 2>&1
  rc=$?
  CUR_NAME="$name"
  assert_exit "$expected" "$rc"
}

# ═══════════════════════════════ Cases ═════════════════════════════════════

# 1) --help
t "help"; seed_state
run_case "help" 0 host_run --help
assert_out "--non-interactive"
assert_out "--update"
assert_out "--version"
assert_out "--explore-countries"

# 2) Validierungsfehler
t "validierung"; seed_state
run_case "ungültiger Port" 1 host_run --non-interactive --port 99999
assert_out "Ungültiger Port"
run_case "Disk zu klein" 1 host_run --non-interactive --rootfs 4
assert_out "Ungültige Disk-Größe"
run_case "unbekannte Option" 1 host_run --gibtwirklichnicht
assert_out "Unbekannte Option"
run_case "Option ohne Wert" 1 host_run --non-interactive --id
assert_out "braucht einen Wert"
run_case "statische IP ohne Gateway" 1 host_run --non-interactive --ip 192.168.1.50/24
assert_out "verlangt --gateway"
run_case "ungültige Version" 1 host_run --non-interactive --version "abc"
assert_out "Ungültige Nozcast-Version"
run_case "ungültiger Admin-User" 1 host_run --non-interactive --admin-user "bad user!"
assert_out "Ungültiger Admin-Benutzername"
run_case "ungültige countries" 1 host_run --non-interactive --explore-countries "deutsch"
assert_out "Ungültige --explore-countries"
run_case "zwei Modi" 1 host_run --update --status
assert_out "nur einen Modus"

# 3) Install Default (Thin-Pool gesund)
t "install default"; seed_state
run_case "install default" 0 host_run --non-interactive
assert_out "http://${CT_IP}:8080"
assert_out "Nozcast 0.15.2"
assert_out "Login:"
assert_out "admin / MockPass123456"
assert_out "Installer:  v1.0.0"
assert_out "Vom Host erreichbar: http://${CT_IP}:8080"
create_log="$HS/ct_125.create"
assert_file "$create_log"
assert_fcontains "$create_log" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$create_log" "--hostname nozcast"
assert_fcontains "$create_log" "--unprivileged 1"
assert_fcontains "$create_log" "--features nesting=1,keyctl=1"
assert_fcontains "$create_log" "--rootfs local-lvm:16"
assert_fcontains "$create_log" "--onboot 1"
assert_fcontains "$create_log" "--start 1"
assert_fcontains "$create_log" "--description Nozcast - self-hosted podcast server"
assert_fcontains "$HS/calls.log" "pct set 125 --onboot 1"
assert_fcontains "$HS/calls.log" "git clone --quiet --depth 1 --branch server-v0.15.2"
assert_fcontains "$HS/calls.log" "https://go.dev/dl/go1.27.5.linux-amd64.tar.gz"
envf="$MK/etc/nozcast/nozcast.env"
assert_file "$envf"
assert_fcontains "$envf" "NOZCAST_ADDR=:8080"
assert_fcontains "$envf" "NOZCAST_PUBLIC_URL=http://${CT_IP}:8080"
assert_fcontains "$envf" "NOZCAST_DATA_DIR=$MK/var/lib/nozcast/data"
assert_fcontains "$envf" "NOZCAST_DOWNLOADS_DIR=$MK/var/lib/nozcast/downloads"
assert_fcontains "$envf" "NOZCAST_MIN_FREE_GB=2"
assert_fcontains "$envf" "NOZCAST_EXPLORE_COUNTRIES=de"
assert_fcontains "$envf" "NOZCAST_AUTO_DELETE=false"
assert_fcontains "$envf" "TZ="
if [[ "$(stat -c %a "$envf" 2>/dev/null)" == "600" ]]; then pass "env-Datei 0600"; else fail "env-Datei Rechte: $(stat -c %a "$envf" 2>/dev/null)"; fi
unit="$MK/etc/systemd/system/nozcast.service"
assert_file "$unit"
assert_fcontains "$unit" "User=nozcast"
assert_fcontains "$unit" "EnvironmentFile=$envf"
assert_fcontains "$unit" "ExecStart=$MK/usr/local/bin/nozcast"
assert_fcontains "$unit" "ReadWritePaths=$MK/var/lib/nozcast"
assert_fcontains "$unit" "After=network-online.target"
assert_fcontains "$unit" "Restart=always"
assert_fcontains "$unit" "ProtectSystem=strict"
assert_file "$MK/usr/local/bin/nozcast"
assert_no_file "$MK/usr/local/go/bin/go"
assert_fcontains "$HS/calls.log" "runuser -u nozcast"
assert_file "$HS/account_exists"
assert_file "$HS/svc_active"

# 4) Storage-Wahl
t "storage thin zu voll → local"; seed_state; touch "$HS/thin_full"
run_case "thin zu voll" 0 host_run --non-interactive
assert_out "Storage automatisch gewählt: local (96.0 GB frei)"
assert_fcontains "$HS/ct_125.create" "--rootfs local:16"

t "storage alles voll → Abbruch"; seed_state; touch "$HS/all_full"
run_case "alles voll" 1 host_run --non-interactive
assert_out "Kein Storage hat genug freien Platz"
assert_no_file "$HS/ct_125.create"

t "storage kein thin"; seed_state; touch "$HS/no_thin"
run_case "kein thin-pool" 0 host_run --non-interactive
assert_out "Storage automatisch gewählt: local (96.0 GB frei)"

t "storage explizit"; seed_state
run_case "storage explizit gültig" 0 host_run --non-interactive --storage local
assert_no_out "Storage automatisch gewählt"
assert_fcontains "$HS/ct_125.create" "--rootfs local:16"

t "storage explizit ungültig"; seed_state
run_case "storage explizit ungültig" 1 host_run --non-interactive --storage gibt-es-nicht
assert_out "existiert nicht oder unterstützt kein rootdir"

# 5) Template-Varianten
t "template debian13 fehlt → 12"; seed_state; touch "$HS/no_deb13"
run_case "fallback debian 12" 0 host_run --non-interactive
assert_fcontains "$HS/ct_125.create" "debian-12-standard_12.12-1_amd64.tar.zst"

t "template arm64"; seed_state; echo "aarch64" > "$HS/uname_m"; echo "arm64" > "$HS/arch"
run_case "arm64-Install" 0 host_run --non-interactive
assert_fcontains "$HS/ct_125.create" "debian-13-standard_13.6-1_arm64.tar.zst"
assert_fcontains "$HS/calls.log" "https://go.dev/dl/go1.27.5.linux-arm64.tar.gz"

t "template bereits vorhanden"; seed_state; mkdir -p "$HS/templates"; touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
run_case "template vorhanden" 0 host_run --non-interactive
assert_no_calls "pveam download"

# 6) One-Liner-Formen
t "one-liner mit --"; seed_state
run_case "one-liner mit --" 0 bash_c_run "$(cat "$SCRIPT")" -- --non-interactive
assert_out "http://${CT_IP}:8080"

t "one-liner ohne Trenner"; seed_state
run_case "one-liner ohne Trenner" 0 bash_c_run "$(cat "$SCRIPT")" --non-interactive
assert_out "Nozcast 0.15.2"

t "one-liner mit Quote"; seed_state
run_case "one-liner mit Quote" 0 bash_c_run "$(cat "$SCRIPT")" -- --non-interactive '"'
assert_out "Nozcast 0.15.2"

t "one-liner mit --id"; seed_state
run_case "one-liner mit --id 150" 0 bash_c_run "$(cat "$SCRIPT")" --id 150 --non-interactive
assert_file "$HS/ct_150.create"

# 7) Optionen + statische IP + Version-Pin + Stale-Flags
t "alle Optionen statisch"; seed_state
run_case "alle Optionen" 0 host_run --non-interactive --id 150 --ip 192.168.1.50/24 --gateway 192.168.1.1 \
  --port 8090 --rootfs 32 --cores 4 --memory 4096 --swap 1024 --version 0.15.1 --admin-user phil \
  --min-free-gb 5 --explore-countries de,at --hostname nozcast-test --password Geheim123
assert_out "http://192.168.1.50:8090"
assert_out "Nozcast 0.15.1"
create_log="$HS/ct_150.create"
assert_fcontains "$create_log" "--hostname nozcast-test"
assert_fcontains "$create_log" "--rootfs local-lvm:32"
assert_fcontains "$create_log" "--cores 4"
assert_fcontains "$create_log" "--memory 4096"
assert_fcontains "$create_log" "--swap 1024"
assert_fcontains "$create_log" "ip=192.168.1.50/24"
assert_fcontains "$create_log" "gateway=192.168.1.1"
assert_fcontains "$create_log" "--password Geheim123"
assert_fcontains "$HS/calls.log" "git clone --quiet --depth 1 --branch server-v0.15.1"
assert_fcontains "$HS/cloned_branch" "server-v0.15.1"
envf="$MK/etc/nozcast/nozcast.env"
assert_fcontains "$envf" "NOZCAST_ADDR=:8090"
assert_fcontains "$envf" "NOZCAST_PUBLIC_URL=http://192.168.1.50:8090"
assert_fcontains "$envf" "NOZCAST_MIN_FREE_GB=5"
assert_fcontains "$envf" "NOZCAST_EXPLORE_COUNTRIES=de,at"
assert_fcontains "$HS/calls.log" "runuser -u nozcast"
assert_fcontains "$HS/calls.log" "phil"

t "ID-Kollision mit VM"; seed_state; echo "125" > "$HS/qm_used"
run_case "ID 125 als VM belegt" 0 host_run --non-interactive
assert_out "Nächste freie CT-ID: 126"
assert_file "$HS/ct_126.create"

t "explizite ID als VM belegt"; seed_state; echo "125" > "$HS/qm_used"
run_case "explizite ID belegt" 1 host_run --non-interactive --id 125
assert_out "ID 125 ist bereits belegt"

# 8) Idempotenz / Update / Force
t "bestehender CT"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
run_case "bestehender CT ohne force" 1 host_run --non-interactive
assert_out "existiert bereits"
assert_out "--update"

t "update"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
envf="$MK/etc/nozcast/nozcast.env"
echo "NOZCAST_NOTIFY_URL=https://ntfy.example/secret" >> "$envf"
hash_before=$(sha256sum "$envf" | awk '{print $1}')
echo "0.15.1" > "$HS/installed_version"
: > "$HS/calls.log"
run_case "update" 0 host_run --update
assert_out "Update abgeschlossen: 0.15.1 → 0.15.2"
assert_out "Admin-Konto existiert bereits"
assert_out "Bestehende Konfiguration bleibt erhalten"
hash_after=$(sha256sum "$envf" | awk '{print $1}')
if [[ "$hash_before" == "$hash_after" ]]; then pass "Update erhält Config (Hash gleich)"; else fail "Config-Hash geändert"; fi
assert_no_calls "runuser -u nozcast"
assert_fcontains "$HS/restarts.log" "restart nozcast"

t "update port aus env"; seed_state
host_run --non-interactive --port 8091 >/dev/null 2>&1 || true
: > "$HS/calls.log"
run_case "update liest Port aus env" 0 host_run --update
assert_out "http://${CT_IP}:8091"
assert_no_out "http://${CT_IP}:8080"

t "update --port überschreibt"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
run_case "update --port 8092" 0 host_run --update --port 8092
assert_fcontains "$MK/etc/nozcast/nozcast.env" "NOZCAST_ADDR=:8092"
assert_out "http://${CT_IP}:8092"
assert_out "Port in"

t "update gestoppter CT"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
echo stopped > "$HS/ct_125.status"
sed -i 's/^125 .*/125 stopped nozcast/' "$HS/ct_list"
: > "$HS/calls.log"
run_case "update startet gestoppten CT" 0 host_run --update
assert_calls 1 "pct start 125"
assert_out "Update abgeschlossen"

t "force"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
run_case "force recreated" 0 host_run --non-interactive --force
assert_fcontains "$HS/calls.log" "pct destroy 125 --purge"
assert_file "$HS/ct_125.create"

# 9) Admin-Konto-Varianten
t "no-admin"; seed_state
run_case "no-admin" 0 host_run --non-interactive --no-admin
assert_no_out "Login:"
assert_out "nicht automatisch angelegt"
assert_no_calls "runuser -u nozcast"

t "admin existiert"; seed_state; touch "$HS/account_exists"
run_case "admin existiert" 0 host_run --non-interactive
assert_out "Admin-Konto existiert bereits"
assert_no_calls "runuser -u nozcast"

t "admin anlegen schlägt fehl"; seed_state; touch "$HS/fail_admin"
run_case "admin anlegen fehlschlägt" 0 host_run --non-interactive
assert_out "konnte nicht automatisch angelegt werden"
assert_no_out "Login:"

# 10) Status
t "status"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
run_case "status" 0 host_run --status
assert_out "Service:   nozcast läuft"
assert_out "Version:   Nozcast 0.15.2"
assert_out "Health:    im Container HTTP 200"
assert_out "Web-UI:    http://${CT_IP}:8080"
seed_state
run_case "status ohne CT (leer)" 0 host_run --status
assert_out "Kein Container mit Hostname 'nozcast' gefunden"
seed_state
host_run --non-interactive >/dev/null 2>&1 || true
echo stopped > "$HS/ct_125.status"
sed -i 's/^125 .*/125 stopped nozcast/' "$HS/ct_list"
run_case "status gestoppt" 0 host_run --status
assert_out "ist nicht gestartet"

# 11) Uninstall
t "uninstall"; seed_state
host_run --non-interactive >/dev/null 2>&1 || true
run_case "uninstall ohne --yes non-interactive" 1 host_run --uninstall --non-interactive
assert_out "benötigt --yes"
assert_file "$HS/ct_125.status"
run_case "uninstall mit --yes" 0 host_run --uninstall --yes
assert_fcontains "$HS/calls.log" "pct destroy 125 --purge"
assert_no_file "$HS/ct_125.status"

t "uninstall kein CT"; seed_state
run_case "uninstall ohne CT" 0 host_run --uninstall --yes
assert_out "nichts zu tun"

# 12) Fehlerfälle
t "clone fehlgeschlagen"; seed_state; touch "$HS/clone_fail"
run_case "git clone fail" 1 host_run --non-interactive
assert_out "git clone fehlgeschlagen"
assert_no_file "$MK/usr/local/bin/nozcast"

t "go sha mismatch"; seed_state; touch "$HS/go_sha_bad"
run_case "go sha mismatch" 1 host_run --non-interactive
assert_out "SHA-256-Prüfung"
assert_no_file "$MK/usr/local/bin/nozcast"

t "go build fail"; seed_state; touch "$HS/build_fail"
run_case "go build fail" 1 host_run --non-interactive
assert_out "go build fehlgeschlagen"
assert_no_file "$MK/usr/local/bin/nozcast"

t "service start fail"; seed_state; touch "$HS/svc_fail"
run_case "service restart fail" 1 host_run --non-interactive
assert_out "Setup-Fehler"

t "health fail"; seed_state; touch "$HS/fail_web"
run_case "health check fail" 1 host_run --non-interactive
assert_out "Health-Check antwortet nicht"
assert_calls 1 "journalctl -u nozcast"
assert_calls 1 "systemctl status nozcast"

t "create fail"; seed_state; touch "$HS/create_fail"
run_case "pct create fail" 255 host_run --non-interactive
assert_out "Exit-Code"
assert_out "pct create"

t "spawn fail"; seed_state; touch "$HS/spawn_fail"
run_case "spawn fail" 1 host_run --non-interactive
assert_out "startet nicht"

t "host curl fail nur Warnung"; seed_state; touch "$HS/host_curl_fail"
run_case "host nicht erreichbar → Warnung" 0 host_run --non-interactive
assert_out "Im CT OK, aber vom Proxmox-Host nicht erreichbar"

# 13) DNS
t "dns fallback"; seed_state; touch "$HS/dns_fail"
run_case "DNS-Fallback" 0 host_run --non-interactive
assert_out "DNS-Fallback aktiv"
assert_file "$MK/etc/resolv.conf"

t "dns hard fail"; seed_state; touch "$HS/dns_fail" "$HS/dns_hard_fail"
run_case "DNS hart defekt" 1 host_run --non-interactive
assert_out "DNS im Container weiterhin ohne Funktion"

# 14) Debian 13 fehlt + apt-Bootstrap (jq fehlt im Inner-PATH)
t "apt bootstrap"; seed_state; rm -f "$INNERBIN/jq"
run_case "apt installiert jq nach" 0 host_run --non-interactive
assert_calls 1 "apt-get install"
assert_out "curl, git, jq + CA-Zertifikate bereit"
ln -sf "$(realbin jq)" "$INNERBIN/jq"

# 15) --debug
t "debug"; seed_state
run_case "debug trace" 0 host_run --debug --help
if /bin/grep -qE '^\+' "$CUR_DIR/out.log"; then pass "bash -x Trace sichtbar"; else fail "kein Trace sichtbar"; fi

# 16) Env-Variablen
t "env vars"; seed_state
( unshare -rm env -i PATH="$HOSTBIN" HARNESS_STATE="$HS" NOZCAST_LOG_FILE="$CUR_DIR/install.log" \
    CTID=160 CPU=4 RAM=4096 DISK=24 bash "$SCRIPT" --non-interactive ) > "$CUR_DIR/out.log" 2>&1
rc=$?
run_case "env-variablen" 0 true
assert_file "$HS/ct_160.create"
assert_fcontains "$HS/ct_160.create" "--cores 4"
assert_fcontains "$HS/ct_160.create" "--memory 4096"
assert_fcontains "$HS/ct_160.create" "--rootfs local-lvm:24"

# ═══════════════════════════════ Ergebnis ══════════════════════════════════
echo ""
if (( FAILED > 0 )); then
  echo "ERGEBNIS: $PASSED bestanden, $FAILED fehlgeschlagen"
  exit 1
fi
echo "ERGEBNIS: $PASSED bestanden, 0 fehlgeschlagen"
