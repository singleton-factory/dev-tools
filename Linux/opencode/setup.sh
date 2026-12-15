#!/usr/bin/env bash
#
# setup-opencode.sh
#
# Wird während dem Docker-Build-Prozess und als devcontainer-postCreateCommand
# durch
#     curl -fsSL <diese-URL> | bash
#   ausgeführt. Installiert opencode v2, installiert das Telegram-Plugin
#   (@grinev/opencode-telegram-bot), entfernt alle anderen vorhandenen
#   opencode-Versionen (z. B. v1) und legt im Projekt-Workspace die
#   Template-Dateien aus dem Ordner Linux/opencode an. Welche Dateien das
#   sind, wird ausschließlich aus der Ordnerauflösung von Linux/opencode über
#   die GitHub-Contents-API ermittelt (ein API-Aufruf pro Ordner, einzelne
#   Dateinamen sind nicht hinterlegt, da das Skript per 'curl | bash' ohne
#   lokalen Checkout ausgeführt wird). Regeln: reguläre Dateien dieses Ordners
#   -> gleicher Name im Workspace, repo-config.json -> opencode.json, alle
#   Dateien aus Linux/opencode/agents -> .opencode/agents/<dateiname>,
#   *.sh -> übersprungen; die Top-Level-Datei nach Muster global-*.json ->
#   ~/.config/opencode/opencode.json. Feste URLs enthält nur der Abruf des
#   Skripts selbst und des opencode-Installers.
#   Vorhandene Workspace- und Agent-Dateien werden NIEMALS überschrieben;
#   die globale Config (global-*.json) wird dagegen bei jedem Lauf ersetzt.
#   Wird das Skript als postCreateCommand ausgeführt (erkannt am ausführenden
#   User: der Docker-Build (RUN) läuft als root, die postCreateCommand als
#   Container-User (remoteUser, z. B. vscode)), startet es am Ende
#   zusätzlich das opencode service.
#
# Hinweis: Parameterübergabe ist nicht möglich, daher sind die URLs unten
# fest hinterlegt. Bei Änderungen diese Datei im Repository anpassen.
set -euo pipefail

# ---------------------------------------------------------------------------
# Konfiguration
# ---------------------------------------------------------------------------

# GitHub-Repo (raw.githubusercontent.com/<owner>/<name>/<ref>/<pfad>)
REPO_OWNER="singleton-factory"
REPO_NAME="dev-tools"
REPO_REF="main"

RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}"
API_BASE="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents"
# v2-Installer (installiert die Version aus dem v2-Channel, z. B. 2.0.x;
# der v1-Installer würde weiterhin nur die letzten v1-Releases liefern)
OPENCODE_INSTALL_URL="https://opencode.ai/v2/install"

# Ziel-User und Pfade (Standard: vscode-User, wie im devcontainer)
if id -u vscode >/dev/null 2>&1; then
  TARGET_USER="vscode"
else
  TARGET_USER="$(id -un)"
fi
TARGET_HOME="${TARGET_USER_HOME:-/home/${TARGET_USER}}"

# Workspace-Verzeichnis ermitteln:
#   1. WORKSPACE_DIR-Umgebungsvariable (wenn gesetzt)
#   2. erstes Subverzeichnis von /workspaces (Muster /workspaces/<Projektname>)
#   3. VSCODE_FOLDER_URI (steht in postCreateCommand zur Verfügung,
#      /workspace wird explizit ausgeschlossen)
#   4. sonst leere Variable -> Workspace-Installation wird übersprungen
resolve_workspace_dir() {
  if [[ -n "${WORKSPACE_DIR:-}" && -d "${WORKSPACE_DIR}" ]]; then
    printf '%s' "${WORKSPACE_DIR}"
    return
  fi
  local dir
  for dir in /workspaces/*/; do
    [[ -d "${dir}" ]] || continue
    printf '%s' "${dir%/}"
    return
  done
  if [[ -n "${VSCODE_FOLDER_URI:-}" ]]; then
    local path="${VSCODE_FOLDER_URI#file://}"
    path="${path%%\?*}"
    if [[ -d "${path}" && "${path}" != /workspace ]]; then
      printf '%s' "${path}"
      return
    fi
  fi
  printf ''
}
WORKSPACE_DIR="$(resolve_workspace_dir)"

# ---------------------------------------------------------------------------
# Helfer
# ---------------------------------------------------------------------------

log() { printf '[setup-opencode] %s\n' "$*"; }

# Datei herunterladen; schlägt weich fehl (return 1), da alle
# Workspace-Downloads optional sind
download() {
  local url="$1"
  local dest="$2"
  log "GET ${url}"
  if ! curl -fsSL --retry 3 --retry-delay 2 -o "${dest}" "${url}"; then
    log "WARNUNG: Download von ${url} fehlgeschlagen"
    rm -f "${dest}"
    return 1
  fi
  if [[ ! -s "${dest}" ]]; then
    log "WARNUNG: Download von ${url} ist leer"
    rm -f "${dest}"
    return 1
  fi
}

# Reguläre Dateien eines Repo-Ordners über die GitHub-Contents-API auflisten
# (je Dateiname eine Zeile auf Standardausgang, ohne Rekursion in Unterordner);
# das Skript läuft per 'curl | bash' ohne lokalen Checkout, die Liste kann
# daher nicht aus dem Repository gelesen werden. Meldungen gehen auf
# Standardfehler, damit die Ausgabe ausgewertet werden kann. Schlägt weich
# fehl (Warnung, leere Ausgabe), da alle Template-Dateien optional sind.
list_repo_files() {
  local path="$1" tmp
  if ! tmp="$(mktemp)"; then
    log "WARNUNG: mktemp fehlgeschlagen, ${path} übersprungen" >&2
    return 0
  fi
  # download() meldet auf Standardausgang, hier wird aber Standardausgang für
  # die Dateinamen benutzt, daher die Meldungen umleiten
  if ! download "${API_BASE}/${path}?ref=${REPO_REF}" "${tmp}" >&2; then
    rm -f "${tmp}"
    return 0
  fi

  if command -v jq >/dev/null 2>&1; then
    if ! jq -r '.[] | select(.type == "file") | .name' "${tmp}"; then
      log "WARNUNG: JSON für ${path} konnte nicht gelesen werden" >&2
    fi
  else
    # Fallback ohne jq (jq ist im Container oft nicht installiert): Antwort in
    # Objekte aufteilen und nur reguläre Dateien ausgeben; funktioniert für
    # die kompakte und die pretty-printed Form der API-Antwort. Begrenzung des
    # einfachen Parsers: Dateinamen mit "}{" oder escapeden Anführungszeichen
    # werden nicht erkannt.
    tr -d '\n' < "${tmp}" \
      | sed 's/}[[:space:]]*,*[[:space:]]*{/}\n{/g' \
      | grep '"type":[[:space:]]*"file"' \
      | grep -oE '"name":[[:space:]]*"[^"]*"' \
      | sed 's/^"name":[[:space:]]*"//; s/"$//' || true
  fi
  rm -f "${tmp}"
  return 0
}

# Workspace-Einträge für alle Agent-Dateien aus Linux/opencode/agents im
# Format "<Quellpfad im Repo>|<Zielpfad relativ zum Workspace>", je einer pro
# Zeile; Agent-Namen werden nicht einzeln aufgeführt
agent_workspace_entries() {
  local dir="Linux/opencode/agents" name
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    printf '%s/%s|%s/%s\n' "${dir}" "${name}" ".opencode/agents" "${name}"
  done < <(list_repo_files "${dir}")
  return 0
}

# Zwischenspeicher der Ordnerauflösung von Linux/opencode: die Liste wird pro
# Lauf nur EINMAL über die Contents-API geholt und sowohl für die
# Workspace-Dateien (4a) als auch für die globale Config (4b) benutzt
OPENCODE_DIR_NAMES=""
OPENCODE_DIR_LISTED=0

# Namen der Einträge von Linux/opencode (je einer pro Zeile; nur reguläre
# Dateien, Unterordner werden von list_repo_files gefiltert); wiederholt die
# zwischengespeicherte Auflistung, ohne erneut die API anzusprechen. Meldungen
# gehen auf Standardfehler.
list_opencode_dir() {
  if [[ "${OPENCODE_DIR_LISTED:-0}" -eq 0 ]]; then
    OPENCODE_DIR_NAMES="$(list_repo_files "Linux/opencode")"
    OPENCODE_DIR_LISTED=1
  fi
  if [[ -n "${OPENCODE_DIR_NAMES:-}" ]]; then
    printf '%s\n' "${OPENCODE_DIR_NAMES}"
  fi
  return 0
}

# Workspace-Einträge aus der Ordnerauflösung von Linux/opencode ableiten, im
# Format "<Quellpfad im Repo>|<Zielpfad relativ zum Workspace>", je einer pro
# Zeile. Die Dateien werden nicht einzeln aufgeführt, sondern nach Regeln
# zugeordnet:
#   repo-config.json -> opencode.json
#   global-*.json    -> übersprungen (kommt global an ~/.config/opencode,
#                        siehe Abschnitt 4b)
#   *.sh             -> übersprungen (setup.sh und Testskripte gehören nicht
#                        in den Workspace)
#   sonst            -> gleicher Dateiname im Workspace
workspace_entries_from_dir() {
  local name dest
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    dest=""
    case "${name}" in
      repo-config.json) dest="opencode.json" ;;
      global-*.json) continue ;;
      *.sh) continue ;;
      *) dest="${name}" ;;
    esac
    if [[ -n "${dest}" ]]; then
      printf '%s|%s\n' "Linux/opencode/${name}" "${dest}"
    fi
  done < <(list_opencode_dir)
  return 0
}

# Minimalversion (Major) von Node.js, die verfügbar sein muss
NODE_MAJOR_MIN=22

# nodejs + npm sicherstellen: falls kein node >= ${NODE_MAJOR_MIN}
# installiert ist, wird Node.js ${NODE_MAJOR_MIN} über den NodeSource-APT-
# Repository installiert (das Distro-Paket 'nodejs' ist oft zu alt, z. B.
# Node 18 in Debian 12); schlägt NodeSource fehl, wird auf das APT-Paket
# nodejs/npm (wie in Linux/setupCodex.sh) zurückgefallen. Schlägt weich
# fehl (Warnung), da das Telegram-Plugin optional ist.
install_nodejs() {
  local apt sudo_bin
  if [[ "$(id -un)" == "root" ]]; then
    apt="apt-get"
    sudo_bin=""
  elif command -v sudo >/dev/null 2>&1; then
    apt="sudo apt-get"
    sudo_bin="sudo"
  else
    log "WARNUNG: weder root noch sudo verfügbar, nodejs/npm können nicht installiert werden"
    return 1
  fi

  # Ist node bereits mindestens ${NODE_MAJOR_MIN}, nichts tun
  local v major
  v="$(node --version 2>/dev/null || true)"
  v="${v#v}"
  major="${v%%.*}"
  if [[ "${major}" =~ ^[0-9]+$ ]] && (( 10#${major} >= NODE_MAJOR_MIN )); then
    log "node ${v} ist bereits installiert (>= ${NODE_MAJOR_MIN}), Installation übersprungen"
    return 0
  fi

  # In manchen Basen-Images fehlt /var/lib/apt/lists/partial, und APT
  # legt es nicht selbst an (sonst 'List directory ... missing')
  mkdir -p /var/lib/apt/lists/partial 2>/dev/null || \
    sudo mkdir -p /var/lib/apt/lists/partial 2>/dev/null || true

  # Node.js ${NODE_MAJOR_MIN} über NodeSource
  local setup_script setup_ok
  setup_script="$(mktemp)"
  if curl -fsSL -o "${setup_script}" "https://deb.nodesource.com/setup_${NODE_MAJOR_MIN}.x"; then
    log "Installiere Node.js ${NODE_MAJOR_MIN} via NodeSource ..."
    setup_ok=0
    if [[ -z "${sudo_bin}" ]]; then
      bash "${setup_script}" && setup_ok=1
    else
      "${sudo_bin}" bash "${setup_script}" && setup_ok=1
    fi
    if [[ "${setup_ok}" -eq 1 ]] && "${apt}" install -y nodejs; then
      log "nodejs ${NODE_MAJOR_MIN} installiert"
      rm -f "${setup_script}"
      return 0
    fi
  fi
  rm -f "${setup_script}"

  # Fallback: Distro-Pakete (können älter als ${NODE_MAJOR_MIN} sein)
  log "installiere nodejs/npm via APT ..."
  if "${apt}" update && "${apt}" install -y nodejs npm; then
    log "nodejs/npm installiert"
    return 0
  fi
  log "WARNUNG: nodejs/npm konnten nicht installiert werden"
  return 1
}

# Datei installieren und owner auf TARGET_USER setzen (je nach aktuellem User)
install_as() {
  local src="$1"
  local dest="$2"
  if [[ "$(id -un)" == "root" ]]; then
    install -m 0644 -o "${TARGET_USER}" -g "${TARGET_USER}" "${src}" "${dest}"
  else
    install -m 0644 "${src}" "${dest}"
  fi
}

# Eine Template-Datei aus Linux/opencode an einen (absoluten) Zielort legen;
# schlägt nicht hart fehl. Standardmäßig wird eine vorhandene Zieldatei nicht
# überschrieben; mit dem dritten Argument "overwrite" wird sie ersetzt – der
# Download erfolgt vorher, bei einem Fehler bleibt die vorhandene Zieldatei
# erhalten.
deploy_file() {
  local src="$1"
  local dest="$2"
  local mode="${3:-}"
  local destdir tmp writable label
  label="$(basename "${src}")"
  destdir="$(dirname "${dest}")"

  if [[ -e "${dest}" && "${mode}" != "overwrite" ]]; then
    log "${label} existiert bereits (${dest}), Download übersprungen"
    return 0
  fi

  if ! tmp="$(mktemp)"; then
    log "WARNUNG: mktemp fehlgeschlagen, ${label} übersprungen"
    return 0
  fi
  if ! download "${RAW_BASE}/${src}" "${tmp}"; then
    rm -f "${tmp}"
    return 0
  fi

  writable=0
  if [[ -d "${destdir}" ]]; then
    if [[ -w "${destdir}" ]]; then
      writable=1
    fi
  elif [[ "$(id -un)" == "root" ]]; then
    # Als root neu angelegte Verzeichnisse sind root-eigen; das
    # Zielverzeichnis direkt dem Ziel-User zuordnen ('install -d', wie
    # beim Telegram-Config-Verzeichnis), damit dieser später hinein
    # schreiben kann (z. B. ~/.config/opencode)
    if install -d -m 0755 -o "${TARGET_USER}" -g "${TARGET_USER}" "${destdir}" 2>/dev/null; then
      writable=1
    fi
  else
    if mkdir -p "${destdir}" 2>/dev/null; then
      writable=1
    fi
  fi

  if [[ "${writable}" -eq 1 ]]; then
    if install_as "${tmp}" "${dest}"; then
      log "${label} nach ${dest} installiert"
    else
      log "WARNUNG: ${label} konnte nicht installiert werden (weiterhin ohne Fehler)"
    fi
  elif command -v sudo >/dev/null 2>&1; then
    log "${destdir} nicht schreibbar, versuche mit sudo ..."
    local sudo_bin
    sudo_bin="$(command -v sudo)"
    if { [[ -d "${destdir}" ]] || \
         "${sudo_bin}" install -d -m 0755 -o "${TARGET_USER}" -g "${TARGET_USER}" \
           "${destdir}" 2>/dev/null; } && \
       "${sudo_bin}" install -m 0644 -o "${TARGET_USER}" -g "${TARGET_USER}" \
         "${tmp}" "${dest}" 2>/dev/null; then
      log "${label} (via sudo) nach ${dest} installiert"
    else
      log "WARNUNG: ${label} konnte nicht installiert werden, auch nicht mit sudo"
    fi
  else
    log "HINWEIS: ${destdir} nicht schreibbar und sudo nicht verfügbar, ${label} übersprungen"
  fi
  rm -f "${tmp}"
  return 0
}

# ---------------------------------------------------------------------------
# 1) opencode v2 installieren (überspringen, falls v2 bereits vorhanden;
#    ältere Versionen, z. B. v1, werden durch den v2-Installer ersetzt,
#    da dieser das Binär in $HOME/.opencode/bin überschreibt)
# ---------------------------------------------------------------------------
OPENCODE_BIN="${TARGET_HOME}/.opencode/bin/opencode"
if [[ "$(id -un)" == "root" && "$(id -un)" != "${TARGET_USER}" ]]; then
  OPENCODE_VERSION="$(su -s /bin/bash "${TARGET_USER}" -c "'${OPENCODE_BIN}' --version" 2>/dev/null || true)"
else
  OPENCODE_VERSION="$("${OPENCODE_BIN}" --version 2>/dev/null || true)"
fi
# Letztes Wort (Versionsnummer) herausnehmen und evtl. führendes 'v' entfernen,
# z. B. "opencode v2.0.23" -> "2.0.23"
OPENCODE_VERSION="${OPENCODE_VERSION##* }"
OPENCODE_VERSION="${OPENCODE_VERSION#v}"
if [[ "${OPENCODE_VERSION}" == 2.* ]]; then
  log "opencode v${OPENCODE_VERSION} ist bereits installiert (${OPENCODE_BIN}), Installation übersprungen"
else
  if [[ -n "${OPENCODE_VERSION}" ]]; then
    log "opencode v${OPENCODE_VERSION} vorhanden, installiere v2 für '${TARGET_USER}' ..."
  else
    log "Installiere opencode v2 für '${TARGET_USER}' ..."
  fi
  if [[ "$(id -un)" == "${TARGET_USER}" ]]; then
    curl -fsSL "${OPENCODE_INSTALL_URL}" | bash
  else
    su -s /bin/bash "${TARGET_USER}" -c "curl -fsSL ${OPENCODE_INSTALL_URL} | bash"
  fi
fi

# PATH sicherstellen (opencode-Installer erkennt Shell-Config bei curl|bash
# manchmal nicht – wir ergänzen den Eintrag daher explizit)
OPENCODE_BIN_DIR="${TARGET_HOME}/.opencode/bin"
for rc_file in "${TARGET_HOME}/.bashrc" "${TARGET_HOME}/.profile"; do
  if [[ -f "${rc_file}" ]] && ! grep -qF "${OPENCODE_BIN_DIR}" "${rc_file}"; then
    {
      echo ""
      echo "# opencode"
      echo "export PATH=\"${OPENCODE_BIN_DIR}:\$PATH\""
    } >> "${rc_file}"
    log "PATH-Eintrag für ${OPENCODE_BIN_DIR} in ${rc_file} ergänzt"
    break
  fi
done

# ---------------------------------------------------------------------------
# 2) Telegram-Plugin installieren (@grinev/opencode-telegram-bot, Binary
#    'opencode-telegram'; idempotent – wird übersprungen, wenn das Binary
#    bereits auf dem PATH des Ziel-Users verfügbar ist; falls nodejs/npm
#    fehlen oder Node älter als ${NODE_MAJOR_MIN} ist, wird Node.js
#    ${NODE_MAJOR_MIN} nachinstalliert (NodeSource, Fallback APT))
# ---------------------------------------------------------------------------
if [[ "$(id -un)" == "root" && "$(id -un)" != "${TARGET_USER}" ]]; then
  TELEGRAM_BIN="$(su -s /bin/bash "${TARGET_USER}" -c 'command -v opencode-telegram' 2>/dev/null || true)"
else
  TELEGRAM_BIN="$(command -v opencode-telegram 2>/dev/null || true)"
fi
if [[ -n "${TELEGRAM_BIN}" ]]; then
  log "Telegram-Plugin ist bereits installiert (${TELEGRAM_BIN}), Installation übersprungen"
else
  # node (>= ${NODE_MAJOR_MIN}) und npm für die Plugin-Installation
  # sicherstellen (install_nodejs ist idempotent und überspringt die
  # Installation, wenn node bereits neu genug ist)
  install_nodejs || true
  if ! command -v npm >/dev/null 2>&1; then
    log "WARNUNG: npm nicht verfügbar, Telegram-Plugin-Installation übersprungen"
  else
    log "Installiere Telegram-Plugin (@grinev/opencode-telegram-bot) für '${TARGET_USER}' ..."
    TELEGRAM_OK=0
    if [[ "$(id -un)" == "root" ]]; then
      # als root: in den geteilten globalen npm-Prefix installieren
      if npm install -g "@grinev/opencode-telegram-bot@latest"; then
        TELEGRAM_OK=1
      fi
    else
      if npm install -g "@grinev/opencode-telegram-bot@latest"; then
        TELEGRAM_OK=1
      elif command -v sudo >/dev/null 2>&1; then
        # globaler npm-Prefix nicht schreibbar, erneut mit sudo versuchen
        if sudo npm install -g "@grinev/opencode-telegram-bot@latest"; then
          TELEGRAM_OK=1
        fi
      fi
    fi
    if [[ "${TELEGRAM_OK}" -eq 1 ]]; then
      log "Telegram-Plugin installiert"
    else
      log "WARNUNG: Telegram-Plugin konnte nicht installiert werden"
    fi
  fi
fi

# Config-Verzeichnis anlegen (Owner: TARGET_USER)
TELEGRAM_CONFIG_DIR="${TARGET_HOME}/.config/opencode-telegram-bot"
if [[ -d "${TELEGRAM_CONFIG_DIR}" ]]; then
  :
elif [[ "$(id -un)" == "root" ]]; then
  if install -d -m 0755 -o "${TARGET_USER}" -g "${TARGET_USER}" "${TELEGRAM_CONFIG_DIR}" 2>/dev/null; then
    log "Config-Verzeichnis ${TELEGRAM_CONFIG_DIR} angelegt"
  else
    log "WARNUNG: Config-Verzeichnis ${TELEGRAM_CONFIG_DIR} konnte nicht angelegt werden"
  fi
else
  if mkdir -p "${TELEGRAM_CONFIG_DIR}" 2>/dev/null; then
    log "Config-Verzeichnis ${TELEGRAM_CONFIG_DIR} angelegt"
  else
    log "WARNUNG: Config-Verzeichnis ${TELEGRAM_CONFIG_DIR} konnte nicht angelegt werden"
  fi
fi

# ---------------------------------------------------------------------------
# 3) Alle vorhandenen opencode-Versionen außer der aktuellen v2 (in
#    ${OPENCODE_BIN}) deinstallieren (z. B. v1 oder ältere Instanzen, die
#    über npm global, /usr/local/bin, ~/.local/bin, ... installiert wurden)
# ---------------------------------------------------------------------------

# Prüfen, ob ein Pfad ein ausführbares opencode-Binary ist (gleiches Muster
# wie der v2-Installer: '--version' ausführen und die Ausgabe auswerten)
is_opencode_binary() {
  local bin="$1" out
  [[ -f "${bin}" && -x "${bin}" ]] || return 1
  if command -v timeout >/dev/null 2>&1; then
    out="$(timeout 10 "${bin}" --version 2>/dev/null || true)"
  else
    out="$("${bin}" --version 2>/dev/null || true)"
  fi
  [[ "${out}" == *opencode* ]] && return 0
  [[ "${out}" =~ ^v?[0-9]+\.[0-9]+ ]] && return 0
  return 1
}

# Alle opencode-Installationen finden, die NICHT die aktuelle v2
# (${OPENCODE_BIN}) sind; gibt deren echte Pfade aus, je einer pro Zeile
find_stale_opencode() {
  local canonical
  canonical="$(readlink -f "${OPENCODE_BIN}" 2>/dev/null || printf '%s' "${OPENCODE_BIN}")"

  local candidates=()
  local line found
  # alle 'opencode' auf dem PATH des Ziel-Users (Login-Shell)
  if [[ "$(id -un)" == "root" && "$(id -un)" != "${TARGET_USER}" ]]; then
    found="$(su - -s /bin/bash "${TARGET_USER}" -c 'type -a opencode 2>/dev/null' || true)"
  else
    found="$(type -a opencode 2>/dev/null || true)"
  fi
  while IFS= read -r line; do
    line="${line#*is }"
    [[ "${line}" == /* && -e "${line}" ]] || continue
    candidates+=("${line}")
  done <<< "${found}"

  # übliche feste Installationsorte
  candidates+=(
    "${OPENCODE_BIN}"
    "${TARGET_HOME}/.local/bin/opencode"
    "${TARGET_HOME}/.bun/bin/opencode"
    "/usr/local/bin/opencode"
    "/usr/bin/opencode"
  )
  # npm-Globalinstallation (z. B. v1 via 'npm install -g opencode-ai')
  local npm_prefix
  npm_prefix="$(npm prefix -g 2>/dev/null || true)"
  if [[ -n "${npm_prefix}" ]]; then
    candidates+=("${npm_prefix}/bin/opencode")
  fi

  local path real_path seen=" "
  for path in "${candidates[@]}"; do
    [[ -e "${path}" ]] || continue
    real_path="$(readlink -f "${path}" 2>/dev/null || printf '%s' "${path}")"
    [[ -f "${real_path}" ]] || continue
    # die aktuelle v2-Installation behalten
    [[ "${real_path}" == "${canonical}" ]] && continue
    [[ "${seen}" == *" ${real_path} "* ]] && continue
    is_opencode_binary "${real_path}" || continue
    seen+=" ${real_path} "
    printf '%s\n' "${real_path}"
  done
  return 0
}

# Eine erkannte Installation entfernen (bei npm-Globalinstallationen das
# gesamte Paket-Verzeichnis); schlägt weich fehl (Warnung)
remove_stale_opencode() {
  local path="$1"
  local targets=("${path}")
  local npm_prefix pkg target ok binlink binlink_target
  npm_prefix="$(npm prefix -g 2>/dev/null || true)"
  if [[ -n "${npm_prefix}" && "${path}" == "${npm_prefix}"/lib/node_modules/* ]]; then
    # .../lib/node_modules/<paket>/<rest> -> .../lib/node_modules/<paket>
    pkg="${path#"${npm_prefix}"/lib/node_modules/}"
    pkg="${npm_prefix}/lib/node_modules/${pkg%%/*}"
    [[ "${pkg}" == "${path}" ]] || targets+=("${pkg}")
    # zugehörige Bin-Link im npm-Prefix entfernen
    binlink="${npm_prefix}/bin/opencode"
    if [[ "${binlink}" != "${path}" && -e "${binlink}" ]]; then
      binlink_target="$(readlink -f "${binlink}" 2>/dev/null || true)"
      [[ "${binlink_target}" == "${pkg}"/* ]] && targets+=("${binlink}")
    fi
  fi

  ok=1
  for target in "${targets[@]}"; do
    if [[ "$(id -un)" == "root" || -w "$(dirname "${target}")" ]]; then
      rm -rf -- "${target}" || ok=0
    elif command -v sudo >/dev/null 2>&1; then
      local sudo_bin
      sudo_bin="$(command -v sudo)"
      "${sudo_bin}" rm -rf -- "${target}" 2>/dev/null || ok=0
    else
      ok=0
    fi
  done
  if [[ "${ok}" -eq 1 ]]; then
    log "veraltete opencode-Installation entfernt: ${path}"
  else
    log "WARNUNG: ${path} konnte nicht entfernt werden"
  fi
  return 0
}

STALE_OPENCODES="$(find_stale_opencode)"
if [[ -n "${STALE_OPENCODES}" ]]; then
  while IFS= read -r STALE_PATH; do
    [[ -n "${STALE_PATH}" ]] || continue
    remove_stale_opencode "${STALE_PATH}"
  done <<< "${STALE_OPENCODES}"
else
  log "keine weiteren opencode-Installationen gefunden"
fi

# ---------------------------------------------------------------------------
# 4) Template-Dateien aus dem Repo legen (optional – schlagen nicht hart
#    fehl; Workspace-/Agent-Dateien werden NIEMALS überschrieben, die
#    globale Config in 4b wird dagegen bei jedem Lauf ersetzt)
# ---------------------------------------------------------------------------
# 4a) Projekt-Dateien in den Workspace (falls ein Workspace existiert); die
#     vollständige Liste kommt aus der Ordnerauflösung von Linux/opencode
if [[ -z "${WORKSPACE_DIR}" || ! -d "${WORKSPACE_DIR}" ]]; then
  log "HINWEIS: kein Workspace-Verzeichnis gefunden, Workspace-Installation übersprungen"
else
  log "Workspace: ${WORKSPACE_DIR}"
  # Ordnerauflösung genau einmal pro Lauf: der Zwischenspeicher wird hier
  # gefüllt und von 4a und 4b benutzt (die Schleifen laufen in Subshells)
  list_opencode_dir >/dev/null
  while IFS= read -r entry; do
    [[ -n "${entry}" ]] || continue
    deploy_file "${entry%%|*}" "${WORKSPACE_DIR}/${entry#*|}"
  done < <(
    workspace_entries_from_dir
    agent_workspace_entries
  )
fi

# 4b) Globale opencode-Config nach ~/.config/opencode/opencode.json
#     (unabhängig vom Workspace; die Quelldatei wird aus derselben
#     Ordnerauflösung nach Muster global-*.json bestimmt, kein fester
#     Dateipfad; wird bei jedem Lauf überschrieben)
GLOBAL_CONFIG_DEST="${TARGET_HOME}/.config/opencode/opencode.json"
GLOBAL_CONFIG_SRC=""
while IFS= read -r name; do
  [[ -n "${name}" ]] || continue
  case "${name}" in
    global-*.json) GLOBAL_CONFIG_SRC="Linux/opencode/${name}"; break ;;
  esac
done < <(list_opencode_dir)
if [[ -z "${GLOBAL_CONFIG_SRC}" ]]; then
  log "HINWEIS: keine global-*.json in Linux/opencode gefunden (oder Auflistung fehlgeschlagen), globale Config übersprungen"
else
  deploy_file "${GLOBAL_CONFIG_SRC}" "${GLOBAL_CONFIG_DEST}" overwrite
fi

# ---------------------------------------------------------------------------
# 5) opencode service starten (nur im postCreate-Fall; der Docker-Build
#    (RUN) läuft als root, die postCreateCommand als Container-User
#    (remoteUser, z. B. vscode); wird die postCreateCommand als root
#    ausgeführt (remoteUser: root), wird der Service nicht gestartet)
# ---------------------------------------------------------------------------
if [[ "$(id -un)" != "root" ]]; then
  log "postCreate erkannt (ausgeführt als '$(id -un)'), starte opencode service ..."
  nohup "${OPENCODE_BIN}" service start >/dev/null 2>&1 &
else
  log "Docker-Build erkannt (root), opencode service wird nicht gestartet"
fi

log "Fertig."
