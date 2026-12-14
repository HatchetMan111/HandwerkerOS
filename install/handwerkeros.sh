#!/usr/bin/env bash
# shellcheck disable=SC2317  # Validator-Funktionen werden per Name (Callback) aufgerufen - keine echten Unreachable-Funde
# =============================================================================
#  HandwerkerOS – Proxmox-VE LXC-Installer (Host-Script, als root ausfuehren)
# =============================================================================
#  Erstellt einen UNPRIVILEGIERTEN LXC (Debian-Template per pveam) mit:
#    HandwerkerOS (FastAPI/uvicorn + SQLite, PWA-Frontend aus frontend/dist)
#    -> http://<CT-IP>:8080   (kein Docker, kein Node.js im CT noetig)
#
#  Geprueft am 2026-12-14:
#    * community-scripts/ProxmoxVE enthaelt KEINEN HandwerkerOS-Installer
#      (ct/handwerkeros.sh -> HTTP 404, kein Eintrag in der ct/-Liste).
#    * Das Upstream-Repo HatchetMan111/HandwerkerOS bringt selbst einen
#      Installer (install/handwerkeros.sh, nicht interaktiv, DHCP hart,
#      Login "admin/admin") – dieses Script baut darauf auf und ergaenzt:
#      interaktive Abfragen + Validierung, statische IP optional,
#      Template-/Rootfs-Storage getrennt, Zufalls-Adminpasswort,
#      Update mit Code-/Storage-Backup und automatischem Rollback bei
#      Fehler (alter Stand wird wiederhergestellt und neu gestartet),
#      Status- und Deinstall-Modus.
#    * Upstream hat KEINE Releases/Tags. Es wird der aktuelle main-HEAD
#      installiert; VERSION-Datei + Git-Commit des CTs werden am Ende
#      ausgegeben und im CT unter /opt/handwerkeros/.install-info vermerkt.
#      Stand bei Erstellung: VERSION 0.5.1 (Datei im Repo, kein Release).
#
#  WICHTIG ZUERST:
#    * Vor dem Ausfuehren auf dem Host ein Backup/Snapshot machen
#      (z. B. Datacenter-Backup oder Snapshot der betroffenen CTs).
#    * Kein "curl | bash" ohne Pruefung: lies dieses Script vorher.
#      Der empfohlene Aufruf unten laedt nur DIESES Script und fuehrt es
#      aus; die App selbst wird per git nur vom offiziellen Upstream
#      github.com/HatchetMan111/HandwerkerOS geladen (keine Spiegel).
#    * Das per Zufall generierte Admin-Passwort steht nur in der
#      Endausgabe und in der systemd-Override-Datei im CT (0600).
#      Bitte nach dem 1. Login im Admin-Bereich aendern.
#    * Nur im LAN/VLAN betreiben. Fuer PWA/HTTPS vor einen Reverse-Proxy
#      (z. B. Caddy/nginx) haengen – Service Worker brauchen einen
#      "secure context" (HTTPS oder localhost); reines LAN-HTTP kann die
#      Offline-PWA einschraenken. Die App selbst laeuft auch ueber HTTP.
#
#  Aufruf (stdin bleibt Terminal -> interaktive Abfragen moeglich):
#    bash handwerkeros-lxc-installer.sh                    (lokale Datei)
#    bash -c "$(curl -fsSL https://<DEINE-URL>/handwerkeros-lxc-installer.sh)"
#    CTID=150 STORAGE=local-lvm bash handwerkeros-lxc-installer.sh
#
#  Optionen (nicht-interaktiv / fuer Skripte):
#    --install | --update | --status | --uninstall
#    --id N --cores N --memory MB --ram MB --disk GB --swap MB
#    --storage NAME --template-storage NAME --bridge vmbr0
#    --dhcp | --static-ip CIDR --gateway IP
#    --privileged          (NICHT empfohlen, s. Warnung im Script)
#    --admin-password PW   (sonst wird ein Zufalls-Passwort generiert)
#    --password PW         (CT-root-Passwort, sonst Zufalls-Passwort)
#    --ref BRANCHODERTAG   (Upstream-Ref, Default: main)
#    --yes --help
#  Ohne Optionen und mit Terminal erscheint ein Menue:
#    1) Installieren  2) Update  3) Status  4) Deinstallieren  0) Abbruch
# =============================================================================

set -Eeuo pipefail

APP_NAME="HandwerkerOS"
APP_ID="handwerkeros"
REPO_URL="${REPO_URL:-https://github.com/HatchetMan111/HandwerkerOS.git}"
APP_REF="${APP_REF:-main}"
WEB_PORT=8080
APP_DIR="/opt/handwerkeros"
TS="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$(mktemp "/tmp/${APP_ID}-install-XXXXXX" 2>/dev/null || echo "/tmp/${APP_ID}-install-${TS}.log")"
chmod 600 "$LOG_FILE" 2>/dev/null || true

# Defaults (ueber Prompt/Flags aenderbar)
CT_HOSTNAME="handwerkeros"
CORES="${CORES:-2}"
MEMORY="${RAM:-2048}"
DISK="${DISK:-16}"
SWAP="${SWAP:-512}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
NET_MODE="dhcp"          # dhcp | static
STATIC_IP=""
GATEWAY=""
UNPRIVILEGED=1
CT_PASSWORD=""
ADMIN_PASSWORD=""
FORCE_ID="${CTID:-}"
MODE=""                  # install|update|status|uninstall (leer = Menue/Default)
ASSUME_YES=0
FLAGS_GIVEN=0
GENERATED_ADMIN_PW=""

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi
info(){ printf '%s[i]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok(){ printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err(){ printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
header(){ printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die(){ err "$*"; exit 1; }
exec 9>/var/lock/handwerkeros-installer.lock
flock -n 9 || die "Ein anderer handwerkeros-Installer laeuft bereits (Lock /var/lock/handwerkeros-installer.lock)."

is_tty(){ [ -t 0 ] || { [ -r /dev/tty ] && ( : < /dev/tty ) 2>/dev/null; }; }
interactive(){ [ "$ASSUME_YES" -eq 0 ] && is_tty; }

# --------------------------------------------------------------- Eingaben
ask(){
  local var="$1" prompt="$2" def="${3:-}" validator="${4:-}" ans="" tries=0
  if ! interactive; then printf -v "$var" '%s' "$def"; return 0; fi
  while :; do
    # Prompt auf stdout: gleicher Kanal wie alle Infos (Reihenfolge bleibt
    # erhalten, kein Verrutschen mehr). Die Log-Pipeline (tee -o0, s. u.)
    # schreibt Teilzeilen sofort aufs Terminal. Gelesen wird von /dev/tty.
    printf '%s [%s]: ' "$prompt" "$def"
    IFS= read -r ans < /dev/tty || ans=""
    ans="${ans:-$def}"
    if [ -n "$validator" ] && ! "$validator" "$ans"; then
      tries=$((tries+1)); warn "Ungueltige Eingabe ($tries/5). Bitte erneut versuchen."
      [ "$tries" -ge 5 ] && die "Zu viele fehlerhafte Eingaben - Abbruch."
      continue
    fi
    printf -v "$var" '%s' "$ans"; return 0
  done
}
ask_secret(){
  local var="$1" prompt="$2" ans=""
  if ! interactive; then printf -v "$var" '%s' ""; return 0; fi
  printf '%s (leer = Zufalls-Passwort generieren): ' "$prompt"
  IFS= read -rs ans < /dev/tty || ans=""
  printf '\n'
  printf -v "$var" '%s' "$ans"
}
ask_yesno(){
  local var="$1" prompt="$2" def="${3:-j}" ans=""
  # Nicht-interaktiv: Default in denselben 1/0-Wert uebersetzen wie interaktiv.
  # (Frueher wurde "j"/"n" woertlich zurueckgegeben -> jeder != "1"-Vergleich
  # schlug fehl und --yes-Laeufe brachen faelschlich als "privilegiert" ab.)
  if ! interactive; then
    case "$def" in
      j|J|y|Y|ja|Ja|JA|1) printf -v "$var" '1' ;;
      *) printf -v "$var" '0' ;;
    esac
    return 0
  fi
  while :; do
    printf '%s [%s]: ' "$prompt" "$def"
    IFS= read -r ans < /dev/tty || ans=""
    case "${ans:-$def}" in
      j|J|y|Y|ja|Ja|JA) printf -v "$var" '1'; return 0 ;;
      n|N|nein|Nein|NEIN) printf -v "$var" '0'; return 0 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

# --------------------------------------------------------------- Validierung
v_uint(){ [[ "${1:-}" =~ ^[0-9]+$ ]]; }
v_range(){ local v="$1" min="$2" max="$3"; v_uint "$v" && [ "$v" -ge "$min" ] && [ "$v" -le "$max" ]; }
v_cores(){ v_range "$1" 1 64; }
v_memory(){ v_range "$1" 512 1048576; }
v_disk(){ v_range "$1" 5 2000; }
v_swap(){ v_range "$1" 0 16384; }
v_id(){ v_range "$1" 100 999999999; }
v_hostname(){ [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
v_storage(){ [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]]; }
v_ref(){ [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$1" != *".."* ]]; }
v_repo_url(){
  # Nur https-URLs mit Whitelist-Zeichen: keine Shell-/sed-Sonderzeichen
  # (| & \ $ ` " ' ; Leerzeichen), weil die URL per sed ins Inner-Script
  # eingesetzt und dort in Doppelquotes ausgefuehrt wird.
  [[ "${1:-}" =~ ^https://[A-Za-z0-9._~:/?#@%+=,-]+$ ]]
}
v_password(){ [[ "${1:-}" =~ ^[A-Za-z0-9._\!@#%+=,\-]+$ ]] && [ "${#1}" -ge 8 ]; }
v_ip(){
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -ra _o <<<"$ip"
  for o in "${_o[@]}"; do [ "$o" -le 255 ] || return 1; done
  return 0
}
v_cidr(){
  local v="$1" ip pre
  [[ "$v" =~ ^[^/]+/[0-9]+$ ]] || return 1
  ip="${v%%/*}"; pre="${v##*/}"
  v_ip "$ip" && v_range "$pre" 1 32
}
validate_or_die(){
  # $1 = Funktion, $2 = Wert, $3 = Feldname
  "$1" "$2" || die "Ungueltiger Wert fuer $3: '$2'."
}

gen_password(){
  # 32 Hex-Zeichen (128 Bit) - nur [0-9a-f], sicher fuer systemd-Override, sed und Shell-Deploy.
  # Bewusst ohne nachfolgende head-Kette (SIGPIPE/Pipefail-Race vermieden).
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-32
}

# --------------------------------------------------------------- Proxmox-Helfer
check_prerequisites(){
  [ "$(id -u)" -eq 0 ] || die "Nicht root. Bitte als root in der Proxmox-Shell ausfuehren."
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden - kein Proxmox VE Host? Abbruch."
  command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden - kein Proxmox VE Host? Abbruch."
  local pv
  pv="$(pveversion 2>/dev/null | head -n1)" || die "pveversion fehlgeschlagen - kein Proxmox VE Host? Abbruch."
  info "Proxmox gefunden: $pv"
  warn "Empfehlung: Vorher Host-Backup/Snapshot machen (Datacenter -> Backup)."
}

storages_list(){
  pvesm status 2>/dev/null | awk 'NR>1 {print $1}' || true
}
have_storage(){
  storages_list | grep -qx -- "$1"
}
have_vztmpl_storage(){
  # pvesm status --content vztmpl listet nur Storage mit Template-Inhalt.
  local out
  out="$(pvesm status --content vztmpl 2>/dev/null)" && {
    printf '%s\n' "$out" | awk 'NR>1 {print $1}' | grep -qx -- "$1" && return 0
    return 1
  }
  # Fallback, falls diese pvesm-Option auf der Version nicht existiert:
  pveam list "$1" >/dev/null 2>&1
}
storages_with_content(){
  # $1 = Content-Typ (rootdir | vztmpl | ...); nur aktive Storages, 1 pro Zeile.
  pvesm status --content "$1" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}' || true
}
storage_valid_for(){
  # $1 = Storage-Name, $2 = benoetigter Content-Typ
  local list
  list="$(storages_with_content "$2")"
  if [ -n "$list" ]; then
    printf '%s\n' "$list" | grep -qx -- "$1"
    return $?
  fi
  # Fallback, falls pvesm --content auf dieser Version leer bleibt:
  if [ "$2" = "vztmpl" ]; then have_vztmpl_storage "$1"; else have_storage "$1"; fi
}
default_storage_for(){
  # $1 = Content-Typ, $2 = Preset (Env/Flag, darf leer sein) -> Preset,
  # sonst local-lvm > local > templates aus der gueltigen Liste, sonst erste Zeile.
  local list cand
  list="$(storages_with_content "$1")"
  [ -z "$list" ] && list="$(storages_list)"
  if [ -n "${2:-}" ] && printf '%s\n' "$list" | grep -qx -- "$2"; then printf '%s' "$2"; return 0; fi
  for cand in local-lvm local templates; do
    if printf '%s\n' "$list" | grep -qx -- "$cand"; then printf '%s' "$cand"; return 0; fi
  done
  printf '%s' "$(printf '%s\n' "$list" | head -n1)"
}
ask_storage_choice(){
  # $1 = Zielvariable, $2 = Prompt-Label, $3 = Content-Typ, $4 = Preset (Env/Flag)
  # Interaktiv: nummerierte Auswahl NUR gueltiger Storages (Nummer oder Name
  # eingebbar), ungueltige Eingabe -> Warnung + erneute Abfrage statt spaeterer
  # Abbruch nach allen folgenden Fragen. Nicht-interaktiv: Preset/Default,
  # ungueltiges Preset -> sofortiger Abbruch mit gueltiger Liste.
  local var="$1" prompt="$2" content="$3" preset="${4:-}"
  local list def ans="" chosen="" tries=0 i=0 idx=-1 def_idx=1 name=""
  local options=()
  list="$(storages_with_content "$content")"
  if [ -z "$list" ]; then
    # Keine Content-Liste moeglich (alte pvesm-Version?): freie Eingabe wie bisher.
    def="$(default_storage_for "$content" "$preset")"
    ask "$var" "$prompt" "${preset:-$def}" v_storage
    return 0
  fi
  mapfile -t options <<< "$list"
  def="$(default_storage_for "$content" "$preset")"
  for i in "${!options[@]}"; do
    [ "${options[$i]}" = "$def" ] && def_idx=$((i + 1))
  done
  if ! interactive; then
    if [ -n "$preset" ] && ! printf '%s\n' "$list" | grep -qx -- "$preset"; then
      die "${prompt} '${preset}' ist fuer Content '${content}' ungueltig. Gueltige Storages (${content}): $(printf '%s ' "${options[@]}")"
    fi
    printf -v "$var" '%s' "${preset:-$def}"
    return 0
  fi
  if [ -n "$preset" ] && ! printf '%s\n' "$list" | grep -qx -- "$preset"; then
    warn "${prompt} '${preset}' kann kein '${content}' - bitte aus der gueltigen Liste unten waehlen."
  fi
  while [ "$tries" -lt 5 ]; do
    i=1
    for name in "${options[@]}"; do
      if [ "$name" = "$def" ]; then
        printf '  %d) %s  (Standard)\n' "$i" "$name"
      else
        printf '  %d) %s\n' "$i" "$name"
      fi
      i=$((i + 1))
    done
    printf '%s [%s] (Nummer oder Name): ' "$prompt" "$def_idx"
    IFS= read -r ans < /dev/tty || ans=""
    ans="${ans:-$def_idx}"
    if v_uint "$ans"; then
      idx=$((ans - 1))
      if [ "$idx" -ge 0 ] && [ "$idx" -lt "${#options[@]}" ]; then
        chosen="${options[$idx]}"
        break
      fi
    elif printf '%s\n' "$list" | grep -qx -- "$ans"; then
      chosen="$ans"
      break
    fi
    tries=$((tries + 1))
    warn "Ungueltige Auswahl '${ans}' fuer ${prompt} (braucht '${content}'). Gueltig: $(printf '%s ' "${options[@]}")"
  done
  [ -n "$chosen" ] || die "${prompt}: keine gueltige Auswahl nach 5 Versuchen - Abbruch."
  printf -v "$var" '%s' "$chosen"
}
id_taken(){
  # Clusterweit pruefen: pct/qm status sind node-lokal und sehen CTs/VMs
  # auf anderen Nodes (und frisch angelegte, noch nicht im lokalen Cache
  # sichtbare IDs) nicht. /cluster/resources listet alle VMs/CTs im Cluster.
  if pvesh get /cluster/resources --type vm --output-format json 2>/dev/null \
       | grep -qE "\"vmid\"[[:space:]]*:[[:space:]]*$1[,}]"; then
    return 0
  fi
  pct status "$1" >/dev/null 2>&1 || qm status "$1" >/dev/null 2>&1
}
get_next_ctid(){
  local next=""
  next="$(pvesh get /cluster/nextid 2>/dev/null || true)"
  if ! v_id "${next:-}"; then next=100; fi
  while id_taken "$next"; do next=$((next + 1)); done
  printf '%s' "$next"
}
ensure_id_free(){
  # Erneute Pruefung direkt vor dem Erstellen: Zwischen der Abfrage und
  # pct create kann die ID vergeben worden sein (parallele Erstellung im
  # Web-UI, anderes Cluster-Node, anderer Installer-Lauf). Interaktiv wird
  # einfach die naechste freie ID vorgeschlagen statt abzubrechen.
  local free_id=""
  while id_taken "$CTID"; do
    free_id="$(get_next_ctid)"
    warn "CTID ${CTID} ist bereits belegt (evtl. parallel vergeben oder auf anderem Node vorhanden)."
    if interactive; then
      ask CTID "Neue Container-ID" "$free_id" v_id
      validate_or_die v_id "$CTID" "Container-ID"
    else
      die "CTID ${CTID} bereits belegt. Naechste freie ID: ${free_id} - erneut mit --id ${free_id} starten."
    fi
  done
}
find_existing_ct(){
  local ct conf
  for ct in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
    conf="$(pct config "$ct" 2>/dev/null || true)"
    if grep -q "^hostname: ${APP_ID}$" <<<"$conf"; then
      printf '%s' "$ct"; return 0
    fi
  done
  return 1
}
download_template(){
  header "Debian-Template (pveam)"
  info "Aktualisiere Template-Liste (pveam update) ..."
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen (offline?) - nutze lokales Template, falls vorhanden."
  local pv_major tmpl sorted arch
  arch="$(dpkg --print-architecture)"
  pv_major="$(pveversion 2>/dev/null | grep -o 'pve-manager/[0-9]*' | grep -o '[0-9]*$' || echo 8)"
  # PVE 8 -> debian-12-standard, PVE >= 9 -> debian-13-standard, sonst neueste verfuegbare
  if [ "$pv_major" -ge 9 ] 2>/dev/null; then
    tmpl="$(pveam available --section system 2>/dev/null | awk -v a="_${arch}" '/debian-13-standard/ && index($0,a) {print $2}' | sort -rV | head -n1 || true)"
  else
    tmpl="$(pveam available --section system 2>/dev/null | awk -v a="_${arch}" '/debian-12-standard/ && index($0,a) {print $2}' | sort -rV | head -n1 || true)"
  fi
  if [ -z "$tmpl" ]; then
    sorted="$(pveam available --section system 2>/dev/null | awk -v a="_${arch}" '/debian-[0-9]+-standard/ && index($0,a) {print $2}' | sort -rV || true)"
    tmpl="$(printf '%s\n' "$sorted" | head -n1)"
  fi
  [ -n "$tmpl" ] || die "Kein debian-*-standard Template in 'pveam available' gefunden. Bitte 'pveam update' manuell pruefen."
  if pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "${tmpl}"; then
    info "Template bereits lokal vorhanden: $tmpl (Storage: $TEMPLATE_STORAGE)"
  else
    info "Lade Template $tmpl auf Storage $TEMPLATE_STORAGE ..."
    pveam download "$TEMPLATE_STORAGE" "$tmpl"
  fi
  TEMPLATE_FILE="${tmpl}"
  info "Template: ${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}"
}

# --------------------------------------------------------------- Inner-Script (im CT)
write_inner_script(){
  local target="$1"
  cat >"$target" <<'INNER'
#!/usr/bin/env bash
# shellcheck disable=SC2317  # rollback_on_exit wird per EXIT-Trap aufgerufen
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true
export LC_ALL=C LANG=C
APP_DIR="/opt/handwerkeros"
APP_PORT="8080"
REPO_URL="__REPO_URL__"
APP_REF="__APP_REF__"
MODE="__MODE__"
ADMIN_PASSWORD="__ADMIN_PASSWORD__"
TS="$(date +%Y%m%d-%H%M%S)"

step(){ printf '\n=== %s ===\n' "$*"; }

# --- Update-Rollback -------------------------------------------------------
# Vor dem Code-Austausch werden Code (ohne storage/ und .venv) sowie die
# systemd-Unit gesichert. Schlaegt ein Update danach fehl (Clone, pip,
# Neustart oder Health-Check), stellt der EXIT-Trap den alten Stand wieder
# her: Code + Unit + Storage aus dem Pre-Update-Backup, venv neu gebaut,
# Dienst neu gestartet. Gilt nur im Update-Modus; bei Neuinstallation gibt
# es keinen alten Stand, den man wiederherstellen koennte.
SRC_TMP=""
CODE_BACKUP=""
STORAGE_BACKUP=""
UNIT_BACKUP=""
cleanup_tmp(){ [ -n "$SRC_TMP" ] && rm -rf "$SRC_TMP"; SRC_TMP=""; }

rollback_on_exit(){
  local rc=$?
  trap - EXIT
  cleanup_tmp
  if [ "$rc" -eq 0 ] || [ "$MODE" != "update" ] || [ -z "$CODE_BACKUP" ] || [ ! -f "$CODE_BACKUP" ]; then
    exit "$rc"
  fi
  printf '\n=== FEHLER (Exit %s) - Rollback auf den Stand vor dem Update ===\n' "$rc"
  systemctl stop handwerkeros >/dev/null 2>&1 || true
  find "$APP_DIR" -mindepth 1 -maxdepth 1 ! -name storage -exec rm -rf {} + || true
  if tar -xzf "$CODE_BACKUP" -C "$APP_DIR"; then
    echo "Code wiederhergestellt: $CODE_BACKUP"
  else
    echo "WARNUNG: Code-Rollback fehlgeschlagen - manuell aus $CODE_BACKUP wiederherstellen!"
  fi
  if [ -n "$STORAGE_BACKUP" ] && [ -f "$STORAGE_BACKUP" ]; then
    rm -rf "$APP_DIR/storage" || true
    if tar -xzf "$STORAGE_BACKUP" -C "$APP_DIR"; then
      echo "Storage wiederhergestellt: $STORAGE_BACKUP"
    else
      echo "WARNUNG: Storage-Rollback fehlgeschlagen - manuell aus $STORAGE_BACKUP wiederherstellen!"
    fi
  fi
  if [ -n "$UNIT_BACKUP" ] && [ -f "$UNIT_BACKUP" ]; then
    install -m 644 "$UNIT_BACKUP" /etc/systemd/system/handwerkeros.service || true
  fi
  cd "$APP_DIR" || true
  if [ -f requirements-runtime.txt ]; then
    python3 -m venv .venv >/dev/null 2>&1 || true
    ./.venv/bin/pip install -q -r requirements-runtime.txt || echo "WARNUNG: venv im Rollback nicht vollstaendig - bitte pruefen."
  fi
  chown -R handwerkeros:handwerkeros "$APP_DIR/storage" || true
  systemctl daemon-reload || true
  systemctl restart handwerkeros || true
  local i
  for i in $(seq 1 10); do
    if curl -sf "http://127.0.0.1:${APP_PORT}/health" >/dev/null 2>&1; then
      echo "Rollback erfolgreich: alter Dienst wieder gesund nach ${i}s."
      break
    fi
    sleep 1
    [ "$i" = "10" ] && echo "WARNUNG: Dienst nach Rollback nicht gesund - journalctl -u handwerkeros.service pruefen."
  done
  exit "$rc"
}
trap rollback_on_exit EXIT

step "Systempakete"
apt-get update -qq
apt-get install -yqq python3 python3-venv git curl ca-certificates >/dev/null
python3 --version

step "Benutzer & Verzeichnisse"
id -u handwerkeros >/dev/null 2>&1 || useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin handwerkeros
mkdir -p "$APP_DIR/storage/data" "$APP_DIR/storage/files"

step "Dienst stoppen (falls aktiv) + Backup vor dem Code-Austausch"
systemctl stop handwerkeros >/dev/null 2>&1 || true
STORAGE_BACKUP=""
if [ -f "$APP_DIR/storage/data/handwerkeros.db" ]; then
  STORAGE_BACKUP="/opt/handwerkeros-storage-pre-${MODE}-${TS}.tar.gz"
  tar -czf "$STORAGE_BACKUP" -C "$APP_DIR" storage
  echo "Storage-Backup: $STORAGE_BACKUP"
fi
CODE_BACKUP=""
UNIT_BACKUP=""
if [ "$MODE" = "update" ]; then
  CODE_BACKUP="/opt/handwerkeros-code-pre-update-${TS}.tar.gz"
  tar -czf "$CODE_BACKUP" --exclude=storage --exclude=.venv -C "$APP_DIR" .
  echo "Code-Backup (fuer Rollback): $CODE_BACKUP"
  if [ -f /etc/systemd/system/handwerkeros.service ]; then
    UNIT_BACKUP="/opt/handwerkeros.service-pre-update-${TS}.bak"
    cp /etc/systemd/system/handwerkeros.service "$UNIT_BACKUP"
  fi
fi

step "Anwendungscode von $REPO_URL (Ref: $APP_REF)"
SRC_TMP="$(mktemp -d)"
git clone --quiet "$REPO_URL" "$SRC_TMP/src"
git -C "$SRC_TMP/src" checkout --quiet "$APP_REF"
APP_VERSION="$(cat "$SRC_TMP/src/VERSION" 2>/dev/null || echo unbekannt)"
APP_COMMIT="$(git -C "$SRC_TMP/src" rev-parse --short HEAD 2>/dev/null || echo unbekannt)"
# Code ersetzen (Staging nach app.prev; storage/ bleibt immer unangetastet)
rm -rf "$APP_DIR/app.prev"; mkdir -p "$APP_DIR/app.prev"
shopt -s dotglob nullglob
for entry in "$APP_DIR"/*; do
  [ -e "$entry" ] || continue
  case "$(basename "$entry")" in
    storage|app.prev) ;;
    *) mv "$entry" "$APP_DIR/app.prev/" ;;
  esac
done
shopt -u dotglob nullglob
cp -a "$SRC_TMP/src/." "$APP_DIR/"
rm -rf "$APP_DIR/app.prev"
printf 'version=%s\ncommit=%s\nref=%s\nmode=%s\ninstalled_at=%s\n' \
  "$APP_VERSION" "$APP_COMMIT" "$APP_REF" "$MODE" "$TS" > "$APP_DIR/.install-info"
cleanup_tmp
cd "$APP_DIR"

step "Python-Umgebung (venv + requirements-runtime.txt)"
[ -d .venv ] || python3 -m venv .venv
./.venv/bin/pip install -q --upgrade pip
./.venv/bin/pip install -q -r requirements-runtime.txt

step "systemd-Unit"
install -m 644 systemd/handwerkeros.service /etc/systemd/system/handwerkeros.service
OVERRIDE_DIR="/etc/systemd/system/handwerkeros.service.d"
OVERRIDE_FILE="$OVERRIDE_DIR/override.conf"
mkdir -p "$OVERRIDE_DIR"
# Admin-Bootstrap-Passwort nur setzen, wenn noch keine Override existiert.
# ensure_bootstrap() im Upstream legt den Admin nur beim allerersten Start
# an (sonst Default "admin", falls HANDWERK_ADMIN_PASSWORD leer ist).
if [ -n "$ADMIN_PASSWORD" ] && [ ! -f "$OVERRIDE_FILE" ]; then
  printf '[Service]\nEnvironment=HANDWERK_ADMIN_PASSWORD=%s\n' "$ADMIN_PASSWORD" > "$OVERRIDE_FILE"
  chmod 600 "$OVERRIDE_FILE"
  echo "Admin-Bootstrap-Passwort in systemd-Override gesetzt (0600)."
fi
chown -R handwerkeros:handwerkeros "$APP_DIR/storage"
chmod 700 "$APP_DIR/storage/data" 2>/dev/null || true
systemctl daemon-reload
systemctl enable handwerkeros >/dev/null 2>&1
systemctl restart handwerkeros

step "Health-Check (bis zu 30s)"
for i in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:${APP_PORT}/health" >/dev/null 2>&1; then
    echo "Gesund nach ${i}s: $(curl -sf "http://127.0.0.1:${APP_PORT}/health")"
    echo "Version: $(curl -sf "http://127.0.0.1:${APP_PORT}/version" 2>/dev/null || echo '?')"
    [ -n "$STORAGE_BACKUP" ] && echo "Pre-Update-Storage-Backup: $STORAGE_BACKUP"
    [ -n "$CODE_BACKUP" ] && echo "Pre-Update-Code-Backup (Rollback): $CODE_BACKUP"
    exit 0
  fi
  sleep 1
done
echo "Dienst nicht gesund - letzte Logzeilen:"
journalctl -u handwerkeros.service -n 60 --no-pager || true
exit 1
INNER
  sed -i \
    -e "s|__REPO_URL__|${REPO_URL}|g" \
    -e "s|__APP_REF__|${APP_REF}|g" \
    -e "s|__MODE__|${MODE}|g" \
    -e "s|__ADMIN_PASSWORD__|${ADMIN_PASSWORD}|g" \
    "$target"
  bash -n "$target"
}

run_inner(){
  local inner="/tmp/${APP_ID}-inner-${TS}.sh"
  write_inner_script "$inner"
  chmod 600 "$inner"
  pct push "$CTID" "$inner" "/tmp/${APP_ID}-inner.sh" --perms 0700 >/dev/null
  rm -f "$inner"
  pct exec "$CTID" -- chmod +x "/tmp/${APP_ID}-inner.sh"
  if ! pct exec "$CTID" -- "/tmp/${APP_ID}-inner.sh"; then
    pct exec "$CTID" -- rm -f "/tmp/${APP_ID}-inner.sh" >/dev/null 2>&1 || true
    die "Inner-Installation im CT ${CTID} fehlgeschlagen (siehe Log oben)."
  fi
  pct exec "$CTID" -- rm -f "/tmp/${APP_ID}-inner.sh" >/dev/null 2>&1 || true
}

ensure_started(){
  local state
  state="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
  if [ "$state" != "running" ]; then
    info "Starte CT ${CTID} ..."
    pct start "$CTID"
    sleep 3
  fi
}
wait_for_network(){
  local i
  for i in $(seq 1 30); do
    if pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then
      info "Netzwerk im CT OK (nach ${i}s)."; return 0
    fi
    sleep 1
  done
  die "Kein Netzwerk im CT ${CTID} nach 30s (Bridge ${BRIDGE} / IP-Einstellung pruefen). Abbruch."
}
ct_ip(){
  local ip=""
  if [ "$NET_MODE" = "static" ] && [ -n "$STATIC_IP" ]; then
    printf '%s' "${STATIC_IP%%/*}"; return 0
  fi
  ip="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
  printf '%s' "${ip:-<CT-IP unbekannt - pct exec $CTID -- hostname -I>}"
}

# --------------------------------------------------------------- Modi
collect_install_params(){
  header "${APP_NAME} - Installationsparameter"
  local def_id def_net def_priv ans_priv net_ans
  def_id="$(get_next_ctid)"
  [ -n "$FORCE_ID" ] && def_id="$FORCE_ID"
  ask CTID "Container-ID" "$def_id" v_id
  validate_or_die v_id "$CTID" "Container-ID"
  if id_taken "$CTID"; then
    die "CTID ${CTID} ist bereits belegt (pct-Fremd-CT oder VM). Bitte andere ID waehlen; fuer ein Update: --update ohne --id."
  fi
  ask CORES "CPU-Kerne" "$CORES" v_cores
  ask MEMORY "RAM in MB (2048 = 2 GB empfohlen)" "$MEMORY" v_memory
  ask DISK "Disk-Groesse in GB (16 empfohlen, Fotos wachsen)" "$DISK" v_disk
  ask SWAP "Swap in MB" "$SWAP" v_swap

  # Storage-Auswahl: nur Storages mit dem jeweils benoetigten Content werden
  # angeboten (rootdir fuer die CT-Disk, vztmpl fuer pveam-Templates) und
  # die Auswahl wird sofort geprueft - ein Vertipper (z. B. local-lvm als
  # Template-Storage) fuehrt zur Wiederholung, nicht zum spaeteren Abbruch.
  ask_storage_choice STORAGE "Rootfs-Storage" "rootdir" "$STORAGE"
  ask_storage_choice TEMPLATE_STORAGE "Template-Storage" "vztmpl" "$TEMPLATE_STORAGE"

  info "Vorhandene Bridges: $(ip -br link show type bridge 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
  ask BRIDGE "Netzwerk-Bridge" "$BRIDGE" v_storage
  # Defaults spiegeln bereits per Flag gesetzte Werte (z. B. --static-ip / --privileged),
  # damit Abfragen gesetzte Werte nicht stillschweigend mit dem Standard ueberschreiben.
  def_net="n"; [ "$NET_MODE" = "static" ] && def_net="j"
  if interactive; then
    ask_yesno net_ans "Statische IP statt DHCP vergeben?" "$def_net"
    if [ "$net_ans" = "1" ]; then NET_MODE="static"; else NET_MODE="dhcp"; fi
  fi
  if [ "$NET_MODE" = "static" ]; then
    ask STATIC_IP "Statische IP mit Praefix (z. B. 192.168.1.150/24)" "$STATIC_IP" v_cidr
    ask GATEWAY "Gateway" "$GATEWAY" v_ip
  fi

  def_priv="j"; [ "$UNPRIVILEGED" != "1" ] && def_priv="n"
  ask_yesno ans_priv "Unprivilegierter Container (Standard, empfohlen)?" "$def_priv"
  UNPRIVILEGED="$ans_priv"
  if [ "$UNPRIVILEGED" != "1" ]; then
    warn "PRIVILEGIERT gewaehlt: HandwerkerOS braucht KEINE Privilegien"
    warn "(kein Docker/Kernel-Modul/Geraetezugriff - FastAPI+SQLite in einem"
    warn "unprivilegierten Debian-CT). Das schwächt die Host-Isolation."
    if interactive; then
      # Interaktiv: explizite Rueckfrage. Nicht-interaktiv zaehlt das --privileged-Flag selbst als Zustimmung.
      ask_yesno ans_priv "Wirklich privilegiert fortfahren?" "n"
      [ "$ans_priv" = "1" ] || die "Abgebrochen. Empfehlung: unprivilegiert installieren."
    fi
    UNPRIVILEGED=0
  fi

  if interactive && [ -z "$ADMIN_PASSWORD" ]; then
    ask_secret ADMIN_PASSWORD "Admin-Passwort fuer HandwerkerOS (User: admin)"
    [ -n "$ADMIN_PASSWORD" ] && validate_or_die v_password "$ADMIN_PASSWORD" "Admin-Passwort (min. 8, Zeichen A-Za-z0-9._!@#%+=,-)"
  fi
  [ -n "$CT_PASSWORD" ] || CT_PASSWORD="$(gen_password)"
  if [ -z "$ADMIN_PASSWORD" ]; then
    ADMIN_PASSWORD="$(gen_password)"; GENERATED_ADMIN_PW=1
  fi

  validate_or_die v_cores "$CORES" "CPU-Kerne"
  validate_or_die v_memory "$MEMORY" "RAM"
  validate_or_die v_disk "$DISK" "Disk-Groesse"
  validate_or_die v_swap "$SWAP" "Swap"
  validate_or_die v_storage "$STORAGE" "Rootfs-Storage"
  validate_or_die v_storage "$TEMPLATE_STORAGE" "Template-Storage"
  validate_or_die v_storage "$BRIDGE" "Bridge"
  validate_or_die v_ref "$APP_REF" "Upstream-Ref"
  [ "$NET_MODE" = "dhcp" ] || { validate_or_die v_cidr "$STATIC_IP" "statische IP"; validate_or_die v_ip "$GATEWAY" "Gateway"; }
}

validate_host_targets(){
  have_storage "$STORAGE" || die "Rootfs-Storage '${STORAGE}' existiert nicht. Verfuegbar: $(storages_list | tr '\n' ' ')"
  have_vztmpl_storage "$TEMPLATE_STORAGE" || die "Template-Storage '${TEMPLATE_STORAGE}' kann kein 'vztmpl' (pveam). Fuer Templates meist 'local' waehlen. Verfuegbar (vztmpl): $(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1}' | tr '\n' ' ')"
  if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    die "Bridge '${BRIDGE}' auf diesem Host nicht gefunden (ip link show). Vorhandene Bridges z. B. mit 'ip -br link' oder im Web-UI unter Datacenter > Node > Network pruefen."
  fi
  ok "Storage/Bridge geprueft: rootfs=${STORAGE}, templates=${TEMPLATE_STORAGE}, bridge=${BRIDGE}"
}

show_summary_confirm(){
  header "Zusammenfassung - bitte pruefen"
  cat <<EOF
  CT-ID           : ${CTID}
  Hostname        : ${CT_HOSTNAME}
  CPU / RAM / Disk: ${CORES} Kerne / ${MEMORY} MB / ${DISK} GB (Swap ${SWAP} MB)
  Rootfs-Storage  : ${STORAGE}   Template-Storage: ${TEMPLATE_STORAGE}
  Bridge / Netz   : ${BRIDGE} / ${NET_MODE}$([ "$NET_MODE" = "static" ] && printf ' (%s, GW %s)' "$STATIC_IP" "$GATEWAY")
  Unprivilegiert  : ${UNPRIVILEGED} (1 = ja)
  Upstream        : ${REPO_URL} (Ref: ${APP_REF})
  Admin-Login     : admin / ${GENERATED_ADMIN_PW:+<wird generiert und am Ende angezeigt>}
EOF
  local go=""
  ask_yesno go "Jetzt erstellen?" "j"
  [ "$go" = "1" ] || die "Abgebrochen auf Nutzer-Eingabe."
}

create_container(){
  header "Erstelle LXC ${CTID}"
  local net0="name=net0,bridge=${BRIDGE},firewall=0"
  if [ "$NET_MODE" = "static" ]; then
    net0="name=net0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY},firewall=0"
  else
    net0="name=net0,bridge=${BRIDGE},ip=dhcp,firewall=0"
  fi
  ensure_id_free
  local create_log="/tmp/${APP_ID}-pct-create-${TS}.log"
  local attempt=1 free_id=""
  while [ "$attempt" -le 5 ]; do
    if pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_FILE}" \
      --hostname "$CT_HOSTNAME" \
      --description "${APP_NAME} - lokale Handwerker-Dokumentationsplattform" \
      --unprivileged "$UNPRIVILEGED" \
      --cores "$CORES" \
      --memory "$MEMORY" \
      --swap "$SWAP" \
      --rootfs "${STORAGE}:${DISK}" \
      --net0 "$net0" \
      --onboot 1 \
      --start 1 \
      --password "$CT_PASSWORD" >"$create_log" 2>&1; then
      break
    fi
    cat "$create_log" >&2
    if grep -qi "already exists" "$create_log"; then
      free_id="$(get_next_ctid)"
      if interactive && [ "$attempt" -lt 5 ]; then
        warn "CTID ${CTID} existiert bereits auf diesem Node - es geht mit einer freien ID weiter, kein Neustart nötig."
        ask CTID "Neue Container-ID" "$free_id" v_id
        validate_or_die v_id "$CTID" "Container-ID"
        attempt=$((attempt + 1))
        continue
      fi
      die "pct create: CTID ${CTID} bereits vergeben. Naechste freie ID: ${free_id} - Skript erneut mit --id ${free_id} starten (interaktiv fragt es die neue ID direkt ab)."
    fi
    die "pct create fehlgeschlagen (Details oben). Ggf. halb erzeugten CT loeschen: pct destroy ${CTID} --purge (danach pct list pruefen)."
  done
  [ "$attempt" -le 5 ] || die "pct create nach 5 Versuchen nicht erfolgreich (IDs belegt?)."
  ok "CT ${CTID} erstellt und gestartet."
  local _try
  for _try in $(seq 1 30); do
    [ "$(pct status "$CTID" 2>/dev/null | awk '{print $2}')" = "running" ] && break
    sleep 1
  done
}

resolve_existing_ct(){
  if [ -n "$FORCE_ID" ]; then
    CTID="$FORCE_ID"
    id_taken "$CTID" || die "CTID ${CTID} existiert nicht (kein pct/qm-Container mit dieser ID)."
  else
    CTID="$(find_existing_ct || true)"
    [ -n "$CTID" ] || die "Keine bestehende '${APP_ID}'-CT gefunden (Hostname-Check). Fuer Neuinstallation Modus 'Install' waehlen oder --id setzen."
  fi
  NET_MODE="dhcp"
  local conf
  conf="$(pct config "$CTID" 2>/dev/null || true)"
  if grep -q "ip=${STATIC_IP:-__none__}" <<<"$conf" && [ -n "$STATIC_IP" ]; then NET_MODE="static"; fi
  info "Bestehende CT gefunden: ${CTID}"
}

do_install(){
  MODE="install"
  collect_install_params
  validate_host_targets
  show_summary_confirm
  download_template
  create_container
  wait_for_network
  run_inner
  verify_and_summarize
}

do_update(){
  MODE="update"
  resolve_existing_ct
  header "${APP_NAME} - Update (CT ${CTID})"
  local go=""
  ask_yesno go "Update ausfuehren? (Code wird ersetzt, storage/DB bleibt; vorher wird im CT ein tgz-Backup von storage/ gezogen)" "j"
  [ "$go" = "1" ] || die "Abgebrochen auf Nutzer-Eingabe."
  ensure_started
  wait_for_network
  # Admin-Passwort nicht neu setzen: leeres ADMIN_PASSWORD im Inner-Script
  ADMIN_PASSWORD=""
  run_inner
  verify_and_summarize
}

do_status(){
  resolve_existing_ct
  header "${APP_NAME} - Status (CT ${CTID})"
  pct status "$CTID" || true
  pct config "$CTID" 2>/dev/null || true
  pct exec "$CTID" -- systemctl --no-pager --lines=15 status handwerkeros 2>/dev/null || true
  pct exec "$CTID" -- sh -c 'cat /opt/handwerkeros/.install-info 2>/dev/null; curl -sf http://127.0.0.1:8080/health; echo; curl -sf http://127.0.0.1:8080/version; echo' || true
}

do_uninstall(){
  resolve_existing_ct
  header "${APP_NAME} - Deinstallieren (CT ${CTID})"
  warn "pct destroy loescht Container UND Daten (/opt/handwerkeros inkl. SQLite + Dateien)."
  local go=""
  if interactive; then
    printf 'Zum Bestaetigen "yes" eingeben: '
    IFS= read -r go < /dev/tty || go=""
    [ "$go" = "yes" ] || die "Abgebrochen (Eingabe war nicht 'yes')."
  else
    [ "$ASSUME_YES" = "1" ] || die "Nicht-interaktiv: Deinstallation nur mit --yes."
  fi
  pct stop "$CTID" >/dev/null 2>&1 || true
  pct destroy "$CTID"
  ok "CT ${CTID} geloescht. Template auf ${TEMPLATE_STORAGE} bleibt erhalten."
}

verify_and_summarize(){
  header "Verifikation"
  local rc=0
  if pct exec "$CTID" -- systemctl is-active --quiet handwerkeros; then ok "systemd-Dienst handwerkeros: aktiv"; else err "systemd-Dienst handwerkeros NICHT aktiv"; rc=1; fi
  if pct exec "$CTID" -- curl -sf "http://127.0.0.1:${WEB_PORT}/health" >/dev/null; then ok "Health-Endpoint erreichbar"; else err "Health-Endpoint NICHT erreichbar"; rc=1; fi
  [ "$rc" -eq 0 ] || die "Verifikation fehlgeschlagen - kein Erfolgs-Summary. Logs: pct exec $CTID -- journalctl -u handwerkeros -n 60 --no-pager"
  local ip install_info
  ip="$(ct_ip)"
  install_info="$(pct exec "$CTID" -- cat "$APP_DIR/.install-info" 2>/dev/null || true)"
  echo
  echo "============================================================"
  echo " ${APP_NAME} erfolgreich ${MODE} (CT ${CTID})"
  echo "============================================================"
  echo " Web-UI      : http://${ip}:${WEB_PORT}"
  echo " API-Doku    : http://${ip}:${WEB_PORT}/docs"
  echo " Health      : http://${ip}:${WEB_PORT}/health"
  if [ "$MODE" = "install" ]; then
    echo " Login       : Benutzername admin"
    # Passwoerter nur aufs Terminal schreiben, nie ins Log (LOG_FILE wird
    # von tee aus stdout gespeist). Ohne Terminal (z. B. Cron/Redirect)
    # Fallback auf stdout, damit sie nicht verloren gehen.
    if { printf '' > /dev/tty; } 2>/dev/null; then
      sleep 0.15
      { printf ' Passwort    : %s\n' "$ADMIN_PASSWORD"
        printf ' CT-root-PW  : %s  (Konsole/SSH im CT)\n' "$CT_PASSWORD"; } > /dev/tty
      echo " Passwort/PW : stehen nur oben im Terminal (bewusst nicht im Log)"
    else
      echo " Passwort    : ${ADMIN_PASSWORD}"
      echo " CT-root-PW  : ${CT_PASSWORD}  (Konsole/SSH im CT)"
    fi
    echo " >>> Admin-Passwort nach 1. Login unbedingt aendern!"
  fi
  [ -n "$install_info" ] && { echo " Install-Info:"; printf '%s\n' "$install_info" | sed 's/^/   /'; }
  echo " Update      : dieses Script erneut ausfuehren -> Menuepunkt 2 / --update"
  echo " Status      : dieses Script erneut ausfuehren -> Menuepunkt 3 / --status"
  echo " Deinstall   : pct stop ${CTID} && pct destroy ${CTID} (oder Menuepunkt 4)"
  echo " Log (Host)  : ${LOG_FILE}"
  echo " Daten (CT)  : ${APP_DIR}/storage (SQLite + Dateien, fuer Backup sichern)"
  echo "============================================================"
}

# --------------------------------------------------------------- Argumente / Menue
usage(){
  cat <<'EOF'
HandwerkerOS LXC-Installer (Proxmox VE, als root auf dem Host ausfuehren)

  bash handwerkeros-lxc-installer.sh [Optionen]

Modus:    --install | --update | --status | --uninstall
Ressourcen:--id N --cores N --memory MB (--ram MB) --disk GB --swap MB
Storage:  --storage NAME --template-storage NAME  (Default rootfs: local-lvm falls vorhanden)
Netz:     --bridge vmbr0  --dhcp | --static-ip CIDR --gateway IP
Sicherheit:--privileged (nicht empfohlen) --admin-password PW --password PW (CT-root)
Sonst:    --ref BRANCHODERTAG --yes --help

Ohne Optionen (mit Terminal): Menue Installieren/Update/Status/Deinstallieren.
Env-Alternativen: CTID CORES RAM DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE APP_REF REPO_URL

Beispiele:
  CTID=150 STORAGE=local-lvm bash handwerkeros-lxc-installer.sh
  bash handwerkeros-lxc-installer.sh --static-ip 192.168.1.150/24 --gateway 192.168.1.1 --memory 2048 --disk 16 --yes
  bash handwerkeros-lxc-installer.sh --update
EOF
}

parse_args(){
  while [ $# -gt 0 ]; do
    case "$1" in
      --install) MODE="install" ;;
      --update) MODE="update" ;;
      --status) MODE="status" ;;
      --uninstall|--deinstall) MODE="uninstall" ;;
      --id) shift; FORCE_ID="${1:?--id braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --cores) shift; CORES="${1:?--cores braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --memory|--ram) shift; MEMORY="${1:?--memory braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --disk) shift; DISK="${1:?--disk braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --swap) shift; SWAP="${1:?--swap braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --storage) shift; STORAGE="${1:?--storage braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --template-storage) shift; TEMPLATE_STORAGE="${1:?--template-storage braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --bridge) shift; BRIDGE="${1:?--bridge braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --dhcp) NET_MODE="dhcp"; FLAGS_GIVEN=1 ;;
      --static-ip) shift; NET_MODE="static"; STATIC_IP="${1:?--static-ip braucht CIDR, z. B. 192.168.1.150/24}"; FLAGS_GIVEN=1 ;;
      --gateway) shift; GATEWAY="${1:?--gateway braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --privileged) UNPRIVILEGED=0; FLAGS_GIVEN=1; warn "--privileged gesetzt: HandwerkerOS braucht das NICHT (FastAPI/SQLite, kein Docker/Geraet). Nur mit Bedacht nutzen." ;;
      --admin-password) shift; ADMIN_PASSWORD="${1:?--admin-password braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --password) shift; CT_PASSWORD="${1:?--password braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --ref) shift; APP_REF="${1:?--ref braucht einen Wert}"; FLAGS_GIVEN=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unbekannte Option: $1 (mit --help anzeigen)." ;;
    esac
    shift
  done
  # Flag-Werte sofort validieren (fail fast, auch nicht-interaktiv)
  [ -z "$FORCE_ID" ] || validate_or_die v_id "$FORCE_ID" "Container-ID"
  validate_or_die v_cores "$CORES" "CPU-Kerne"
  validate_or_die v_memory "$MEMORY" "RAM"
  validate_or_die v_disk "$DISK" "Disk-Groesse"
  validate_or_die v_swap "$SWAP" "Swap"
  [ -z "$STORAGE" ] || validate_or_die v_storage "$STORAGE" "Rootfs-Storage"
  validate_or_die v_storage "$TEMPLATE_STORAGE" "Template-Storage"
  validate_or_die v_storage "$BRIDGE" "Bridge"
  validate_or_die v_ref "$APP_REF" "Upstream-Ref"
  validate_or_die v_repo_url "$REPO_URL" "REPO_URL (nur https-URL ohne | & \\ \$ \` \" ' ; Leerzeichen)"
  [ -z "$ADMIN_PASSWORD" ] || validate_or_die v_password "$ADMIN_PASSWORD" "Admin-Passwort"
  if [ "$NET_MODE" = "static" ]; then
    validate_or_die v_cidr "$STATIC_IP" "statische IP (CIDR)"
    validate_or_die v_ip "$GATEWAY" "Gateway"
  fi
  [ "$UNPRIVILEGED" = "0" ] && [ "$FLAGS_GIVEN" = "1" ] && \
    warn "Privilegierter CT per Flag - HandwerkerOS braucht keine Privilegien; unprivilegiert ist der sichere Default."
  return 0
}

choose_menu(){
  if [ -n "$MODE" ]; then return 0; fi
  if interactive && [ "$FLAGS_GIVEN" = "0" ]; then
    header "${APP_NAME} - Proxmox LXC Installer"
    echo " 1) Installieren (neuer LXC)"
    echo " 2) Update (bestehende HandwerkerOS-CT aktualisieren)"
    echo " 3) Status anzeigen"
    echo " 4) Deinstallieren (pct destroy - Daten gehen verloren!)"
    echo " 0) Abbruch"
    local choice=""
    ask choice "Auswahl" "1" v_uint
    case "$choice" in
      1) MODE="install" ;;
      2) MODE="update" ;;
      3) MODE="status" ;;
      4) MODE="uninstall" ;;
      0) die "Abgebrochen auf Nutzer-Eingabe." ;;
      *) die "Ungueltige Auswahl: $choice" ;;
    esac
  else
    [ "$FLAGS_GIVEN" -eq 0 ] && die "Nicht-interaktiv und kein Modus angegeben - bitte --install/--update/--status/--uninstall setzen (kein stiller Install mit Defaults)."
    MODE="install"
  fi
}

main(){
  parse_args "$@"
  check_prerequisites
  choose_menu
  case "$MODE" in
    install) do_install ;;
    update) do_update ;;
    status) do_status ;;
    uninstall) do_uninstall ;;
    *) die "Unbekannter Modus: $MODE" ;;
  esac
  ok "Fertig. Log: ${LOG_FILE}"
}

# Logging via Pipeline (statt exec >(tee ...), damit Fehlermeldungen +
# Exit-Code am Ende nicht durch den Prozess-Substitution-Puffer verloren gehen).
# WICHTIG: Einzige Stufe "tee" mit -o0 (unbuffered): schreibt auch
# Teilzeilen (Prompts ohne Newline) sofort aufs Terminal. Eine
# vorgeschaltete sed-Stufe wuerde Teilzeilen bis zum Newline puffern
# (Prompt unsichtbar = scheinbarer Haenger) und hat ausserdem Passwoerter
# auf dem Terminal mit-redacted. Passwortschutz daher an der Quelle:
# verify_and_summarize() schreibt Passwoerter nur auf /dev/tty, nie ins Log.
# Prompt-Eingaben lesen aus /dev/tty und bleiben interaktiv nutzbar.
set -o pipefail
main "$@" 2>&1 | stdbuf -o0 tee -a "$LOG_FILE"
exit "${PIPESTATUS[0]}"
