#!/bin/bash
# =============================================================================
# Lipa ICT - Datto RMM component: macOS update/upgrade naar de nieuwste versie
#
#   Starter (Datto-job, enkele seconden) -> eenmalige LaunchDaemon -> worker
#   De worker haalt de installer op, waarschuwt de gebruiker en installeert.
#   Datto "Completed" betekent: daemon gestart. Het resultaat staat in het log.
#   Uitgesteld of mislukt? De volgende run probeert opnieuw: plan de job terugkerend.
#
#   Live meekijken (SSH):   tail -f /var/log/lipa-macos-upgrade.log
#
# Datto-variabelen (alle optioneel):
#   ADMIN_USER / ADMIN_PASS  volume-owner, ALLEEN nodig op Apple Silicon [clientadmin / -]
#                            (ADMIN_PASS als gemaskeerde variabele)
#   MIN_FREE_GB              minimaal vrije schijfruimte in GB           [35]
#   INSTALLER_VERSION        vaste installerversie, bv. 26.7.3           [leeg = nieuwste]
#   RESTART_WARN_SEC         zo lang staat de herstart-melding open      [120]
#   MAX_DEFERRALS            maximaal aantal keren uitstellen            [2]
#   TEST_UI_ONLY             alleen meldingen testen, niets upgraden     [false]
#   TEST_UI_TIMEOUT          tijd per testmelding in seconden            [15]
#   TEST_LOW_DISK_MSG        melding te weinig opslagruimte tonen        [false]
#   TEST_NO_AC_MSG           melding laptop niet aan oplader tonen       [false]
#   TEST_NORMAL_RESTART_MSG  herstartmelding met uitstel tonen           [false]
#   TEST_FORCED_RESTART_MSG  verplichte herstartmelding tonen            [false]
#
# Exitcodes: 0 = gestart, test klaar of al bezig | 1 = daemon starten mislukt
#            2 = pre-flight of configuratie niet OK
# =============================================================================

ADMIN_USER="${ADMIN_USER:-clientadmin}"
MIN_FREE_GB="${MIN_FREE_GB:-35}"
INSTALLER_VERSION="${INSTALLER_VERSION:-}"
RESTART_WARN_SEC="${RESTART_WARN_SEC:-120}"
MAX_DEFERRALS="${MAX_DEFERRALS:-2}"
TEST_UI_ONLY="${TEST_UI_ONLY:-false}"
TEST_UI_TIMEOUT="${TEST_UI_TIMEOUT:-15}"
TEST_LOW_DISK_MSG="${TEST_LOW_DISK_MSG:-false}"
TEST_NO_AC_MSG="${TEST_NO_AC_MSG:-false}"
TEST_NORMAL_RESTART_MSG="${TEST_NORMAL_RESTART_MSG:-false}"
TEST_FORCED_RESTART_MSG="${TEST_FORCED_RESTART_MSG:-false}"
SUPPORT_TEL="011 462325"

LOG=/var/log/lipa-macos-upgrade.log
LABEL=com.lipaict.macos-upgrade
DIR=/Library/Management/lipa
WORKER=$DIR/worker.sh; PWFILE=$DIR/pw; PWKEY=""
DEFER_FILE=$DIR/restart-deferrals
APPS=/Applications
PATH=/usr/bin:/bin:/usr/sbin:/sbin

# ---- Functies (de worker gebruikt dezelfde) ----------------------------------
log()      { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }
fail()     { log "FOUT: $1"; [ -n "$2" ] && start_daemon "$LABEL.notice" notice "$2" 45; exit 2; }   # fail "<log>" ["<popup>"]
ac_ok()    { pmset -g batt | head -1 | grep -q 'AC Power'; }
run()      { "$@" >>"$LOG" 2>&1; }                   # uitvoer van commando's live naar het logbestand
find_app() {
  local app
  for app in "$APPS"/Install\ macOS*.app; do
    [ -d "$app" ] && { printf '%s\n' "$app"; return 0; }
  done
  return 1
}

# macOS-versie in een installer. Eerst exact (uit SharedSupport.dmg), anders uit Info.plist.
app_version() {
  local mnt xml v=""
  if mnt=$(mktemp -d /private/tmp/lipa-ss.XXXXXX 2>/dev/null); then
    if hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mnt" "$1/Contents/SharedSupport/SharedSupport.dmg" >/dev/null 2>&1; then
      xml="$mnt/com_apple_MobileAsset_MacSoftwareUpdate/com_apple_MobileAsset_MacSoftwareUpdate.xml"
      [ -f "$xml" ] && v=$(/usr/libexec/PlistBuddy -c 'Print :Assets:0:OSVersion' "$xml" 2>/dev/null)
      hdiutil detach -quiet "$mnt" >/dev/null 2>&1
    fi
    rmdir "$mnt" 2>/dev/null
  fi
  if [ -z "$v" ] && [ -f "$1/Contents/Info.plist" ]; then
    v=$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformVersion' "$1/Contents/Info.plist" 2>/dev/null)
  fi
  printf '%s\n' "$v"
}

version_gt() {
  awk -v a="$1" -v b="$2" '
    BEGIN {
      split(a, av, "."); split(b, bv, ".")
      for (i = 1; i <= 4; i++) {
        if (av[i] + 0 > bv[i] + 0) exit 0
        if (av[i] + 0 < bv[i] + 0) exit 1
      }
      exit 1
    }'
}

# Een al gedownloade installer die nog bruikbaar is: find_reusable <huidige versie> <nieuwste major>
find_reusable() {
  local app v
  for app in "$APPS"/Install\ macOS*.app; do
    [ -d "$app" ] || continue
    v=$(app_version "$app")
    [ -n "$v" ] && version_gt "$v" "$1" || continue
    if [ -n "$INSTALLER_VERSION" ]; then
      version_gt "$v" "$INSTALLER_VERSION" && continue
      version_gt "$INSTALLER_VERSION" "$v" && continue
    else
      [ "${v%%.*}" -ge "$2" ] || continue
    fi
    printf '%s\n' "$app"; return 0
  done
  return 1
}

# Popup in de GUI-sessie van de ingelogde gebruiker; geeft zichzelf op na <sec> seconden.
notify() {   # notify "<tekst>" <sec>
  local u uid out
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|_mbsetupuser) log "Melding overgeslagen: niemand ingelogd."; return;; esac
  uid=$(id -u "$u")
  out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e \
    "display dialog \"$1\" with title \"Lipa ICT - macOS update\" buttons {\"OK\"} default button \"OK\" with icon caution giving up after $2" 2>&1)
  log "Melding aan '$u' (max $2 s): ${out:-geen uitvoer}"
}

# Wacht tot de lader zit; vraagt de gebruiker er pas om als het echt nodig is (max ~6 min).
wait_for_power() {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    ac_ok && return 0
    if [ "$i" -eq 1 ] || [ "$i" -eq 7 ]; then
      notify "Sluit uw laptop aan op netstroom zodat de macOS-update kan doorgaan." 60
    fi
    sleep 30
  done
  return 1
}

# Vraagt bij herstart om bevestiging met max $MAX_DEFERRALS keer uitstellen.
# Geen reactie telt als uitstellen. Return 0 = nu doorgaan | 1 = uitgesteld
ask_restart() {
  local u uid count rem out
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|_mbsetupuser)
    log "Geen actieve GUI-gebruiker; herstart gaat door."
    rm -f "$DEFER_FILE"
    return 0
    ;;
  esac

  count=0
  [ -f "$DEFER_FILE" ] && count=$(cat "$DEFER_FILE" 2>/dev/null || echo 0)
  case "$count" in ''|*[!0-9]*) count=0;; esac
  uid=$(id -u "$u")

  if [ "$count" -lt "$MAX_DEFERRALS" ]; then
    rem=$((MAX_DEFERRALS - count))
    out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e \
      "display dialog \"Er staat een macOS-update klaar waarvoor een herstart nodig is. Sla uw werk op voor u op Nu herstarten klikt. U kunt nog $rem keer uitstellen.\" with title \"Lipa ICT - macOS update\" buttons {\"Uitstellen\", \"Nu herstarten\"} default button \"Uitstellen\" with icon caution giving up after $RESTART_WARN_SEC" 2>&1)
    log "Keuze aan '$u' (uitstel $count/$MAX_DEFERRALS): ${out:-geen uitvoer}"

    if echo "$out" | grep -q "Nu herstarten"; then
      rm -f "$DEFER_FILE"
      return 0
    fi

    count=$((count + 1))
    printf '%s\n' "$count" > "$DEFER_FILE"
    log "Herstart uitgesteld ($count/$MAX_DEFERRALS)."
    return 1
  fi

  out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e \
    "display dialog \"Maximaal aantal keer uitgesteld. Sla uw werk nu op; uw Mac wordt bijgewerkt en herstart.\" with title \"Lipa ICT - Verplichte herstart\" buttons {\"Nu herstarten\"} default button \"Nu herstarten\" with icon caution giving up after $RESTART_WARN_SEC" 2>&1)
  log "Verplichte herstartmelding aan '$u': ${out:-geen uitvoer}"
  rm -f "$DEFER_FILE"
  return 0
}

# ---- Worker: draait als LaunchDaemon, los van de Datto-job -------------------
worker() {
  local arch osver cur newest="" app="" name rc list agreed=0 pass="" old_app
  local fetch auth
  fetch=(--fetch-full-installer); auth=()
  [ "${1:-}" = notice ] && { notify "$2" "$3"; return 0; }     # alleen een popup tonen (voor pre-flight fouten)
  arch=$(uname -m); osver=$(sw_vers -productVersion); cur=${osver%%.*}
  log "=== Worker gestart: macOS $osver ($arch) ==="
  caffeinate -i -m -s -w $$ >/dev/null 2>&1 &         # Mac niet laten slapen tijdens download/installatie
  if [ "$arch" = arm64 ]; then
    if ! IFS= read -r pass; then
      log "FOUT: volume-owner wachtwoord kon niet worden gelezen."
      return 1
    fi
    rm -f "$PWFILE"
    auth=(--user "$ADMIN_USER" --stdinpass)
  fi
  [ -n "$INSTALLER_VERSION" ] && fetch+=(--full-installer-version "$INSTALLER_VERSION")

  # 1) Volledige installer nodig? (nieuwe major, of een hogere vaste versie)
  if [ -n "$INSTALLER_VERSION" ]; then
    version_gt "$INSTALLER_VERSION" "$osver" && newest=${INSTALLER_VERSION%%.*}
  else
    newest=$(softwareupdate --list-full-installers 2>/dev/null | sed -n 's/.*Version: \([0-9]*\).*/\1/p' | sort -n | tail -1)
    log "Huidige major: $cur | nieuwste major in catalogus: ${newest:-onbekend}"
    [ "${newest:-0}" -gt "$cur" ] || newest=""
  fi

  if [ -n "$newest" ]; then
    if app=$(find_reusable "$osver" "$newest"); then
      log "Installer staat al klaar: $app"
    else
      for old_app in "$APPS"/Install\ macOS*.app; do
        [ -d "$old_app" ] && rm -rf "$old_app"
      done
      log "Installer ophalen: softwareupdate ${fetch[*]}  (duurt lang, voortgang hieronder)"
      if run softwareupdate "${fetch[@]}"; then
        app=$(find_app)
      else
        log "FOUT: ophalen van de macOS-installer is mislukt."
        app=""
      fi
    fi

    if [ -n "$app" ]; then
      name=$(basename "$app" .app); name=${name#Install }
      log "Installer klaar: $name."
      wait_for_power || { log "FOUT: geen netstroom; upgrade uitgesteld (installer blijft staan)."; return 1; }
      ask_restart || { log "Upgrade uitgesteld door gebruiker."; return 0; }
      agreed=1
      run "$app/Contents/Resources/startosinstall" --agreetolicense --nointeraction "${auth[@]}" < <(printf '%s\n' "$pass"); rc=$?
      log "startosinstall eindigde met code $rc"
      [ "$rc" -eq 0 ] && { log "Upgrade gestart; de Mac herstart zo."; return 0; }
      log "WAARSCHUWING: startosinstall mislukt; terugval op kleine updates."
    else
      log "Geen installer beschikbaar; verder met kleine updates."
    fi
  fi

  # 2) Geen nieuwe major (of upgrade mislukt): gewone updates
  list=$(softwareupdate --list 2>&1); rc=$?
  printf '%s\n' "$list" >> "$LOG"
  [ "$rc" -eq 0 ] || { log "FOUT: softwareupdate --list mislukt (code $rc)."; return "$rc"; }
  echo "$list" | grep -q 'Label:' || { log "=== Geen updates beschikbaar ==="; return 0; }

  if echo "$list" | grep -qi 'action: restart'; then     # herstart nodig? dan pas een melding
    wait_for_power || { log "FOUT: geen netstroom; updates uitgesteld tot de volgende run."; return 1; }
    log "Updates eerst downloaden, daarna pas de gebruiker storen."
    run softwareupdate --download --all || log "WAARSCHUWING: vooraf downloaden mislukt."
    if [ "$agreed" -eq 0 ]; then
      ask_restart || { log "Update uitgesteld door gebruiker."; return 0; }
    fi
  fi
  log "Kleine updates: softwareupdate --install --all --restart"
  run softwareupdate --install --all --restart "${auth[@]}" < <(printf '%s\n' "$pass"); rc=$?
  log "softwareupdate eindigde met code $rc"
  log "=== Worker klaar ==="
  return "$rc"
}

# ---- Eenmalige LaunchDaemon: draait de worker los van de Datto-job -------------
# start_daemon <label> [worker-argumenten]
# De plist staat bewust NIET in /Library/LaunchDaemons en wordt direct verwijderd: geen herstart-lus.
# (Argumenten komen onbewerkt in de plist: gebruik er geen < > & in.)
start_daemon() {
  local label="$1" a args="" plist="$DIR/$1.plist"; shift
  for a in "$@"; do args="$args<string>$a</string>"; done
  { echo '#!/bin/bash'                          # worker = dezelfde functies + variabelen, als scriptbestand
    declare -p LOG LABEL APPS ADMIN_USER INSTALLER_VERSION RESTART_WARN_SEC PATH PWFILE MAX_DEFERRALS DEFER_FILE
    declare -f log ac_ok run find_app app_version version_gt find_reusable notify wait_for_power ask_restart worker
    echo 'worker "$@"'; } > "$WORKER.new"
  chmod 700 "$WORKER.new"; mv -f "$WORKER.new" "$WORKER"
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$WORKER</string>$args</array>
  <key>RunAtLoad</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$LOG</string>
  $PWKEY
</dict></plist>
EOF
  chown root:wheel "$plist"; chmod 600 "$plist"
  launchctl bootout "system/$label" >/dev/null 2>&1
  if ! launchctl bootstrap system "$plist" >>"$LOG" 2>&1; then
    rm -f "$plist" "$PWFILE"; log "FOUT: launchctl bootstrap is mislukt (zie $LOG)."; return 1
  fi
  sleep 3
  log "Daemon $label: $(launchctl print "system/$label" 2>/dev/null | grep -E 'state =|last exit code' | tr -s ' \n' ' ')"
  rm -f "$plist"                                # worker verwijdert het wachtwoord na het lezen
}

# ---- Controle van root en configuratie ----------------------------------------
[ "$(id -u)" -eq 0 ] || { echo "Dit script moet als root draaien."; exit 2; }
for v in MIN_FREE_GB RESTART_WARN_SEC MAX_DEFERRALS TEST_UI_TIMEOUT; do
  case "${!v}" in ''|*[!0-9]*) echo "FOUT: $v moet een geheel getal zijn (nu: '${!v}')."; exit 2;; esac
done
case "$INSTALLER_VERSION" in *[!0-9.]*) echo "FOUT: ongeldige INSTALLER_VERSION '$INSTALLER_VERSION'."; exit 2;; esac
mkdir -p "$DIR" "$(dirname "$LOG")"; chmod 755 "$DIR"; touch "$LOG"; chmod 644 "$LOG"

# ---- Veilige UI-testmodus -----------------------------------------------------
is_true() { case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in true|1|yes|on) return 0;; *) return 1;; esac; }
case "${1:-}" in --test-ui|test-ui) TEST_UI_ONLY=true ;; esac

if is_true "$TEST_UI_ONLY"; then
  RESTART_WARN_SEC="$TEST_UI_TIMEOUT"
  DEFER_FILE="$DEFER_FILE.test"                # echte uitstelteller niet aanraken
  log "=== UI-test: geen download, installatie of herstart ==="

  is_true "$TEST_LOW_DISK_MSG" && \
    notify "TEST: Er is te weinig opslagruimte om de macOS-update te installeren. Maak ruimte vrij of bel Lipa support op $SUPPORT_TEL." "$TEST_UI_TIMEOUT"
  is_true "$TEST_NO_AC_MSG" && \
    notify "TEST: Sluit uw laptop aan op netstroom zodat de macOS-update kan doorgaan." "$TEST_UI_TIMEOUT"
  if is_true "$TEST_NORMAL_RESTART_MSG"; then
    rm -f "$DEFER_FILE"
    ask_restart
  fi
  if is_true "$TEST_FORCED_RESTART_MSG"; then
    printf '%s\n' "$MAX_DEFERRALS" > "$DEFER_FILE"
    ask_restart
  fi
  rm -f "$DEFER_FILE"

  log "=== UI-test afgerond: alles ongewijzigd ==="
  exit 0
fi

# ---- Starter: pre-flight, daemon starten, afsluiten --------------------------
OS=$(sw_vers -productVersion)
log "=== Starter: macOS $OS ($(uname -m)) op $(scutil --get ComputerName 2>/dev/null) ==="
IFS=. read -r MAJ MIN _ <<< "$OS"
[ "$MAJ" -gt 13 ] || { [ "$MAJ" -eq 13 ] && [ "${MIN:-0}" -ge 3 ]; } || fail "macOS $OS is ouder dan 13.3: niet ondersteund."

if launchctl print "system/$LABEL" 2>/dev/null | grep -q 'state = running' || pgrep -x startosinstall >/dev/null; then
  log "Er loopt al een upgrade op deze Mac; niets te doen."; exit 0
fi

ac_ok || fail "Mac hangt niet aan netstroom (AC Power)." "Sluit uw laptop aan op netstroom zodat de macOS-update kan doorgaan."
# Staat de installer al op schijf, dan is die ruimte (ongeveer 15 GB) niet opnieuw nodig.
NEED_GB=$MIN_FREE_GB
find_app >/dev/null && [ "$NEED_GB" -gt 15 ] && NEED_GB=$((NEED_GB - 15))
FREE=$(df -Pk /System/Volumes/Data | awk 'NR==2{printf "%d", $4/1048576}')
[ "$FREE" -ge "$NEED_GB" ] || fail "Slechts ${FREE} GB vrij; minimaal ${NEED_GB} GB nodig." \
  "Er is te weinig opslagruimte om de macOS-update te installeren. Maak ruimte vrij of bel Lipa support op $SUPPORT_TEL."
log "Pre-flight OK: netstroom aangesloten, ${FREE} GB vrij."

if [ "$(uname -m)" = arm64 ]; then
  [ -n "$ADMIN_PASS" ] || fail "Apple Silicon vereist ADMIN_PASS (volume-owner: $ADMIN_USER)."
  dscl . -authonly "$ADMIN_USER" "$ADMIN_PASS" >/dev/null 2>&1 || fail "Wachtwoord van '$ADMIN_USER' is onjuist."
  UUID=$(dscl . -read "/Users/$ADMIN_USER" GeneratedUID | awk '{print $2}')
  diskutil apfs listUsers / | grep -A2 "$UUID" | grep -q 'Volume Owner: Yes' || fail "'$ADMIN_USER' is geen volume-owner."
  rm -f "$PWFILE"
  ( umask 077; printf '%s\n' "$ADMIN_PASS" > "$PWFILE" )           # wordt via stdin aan de daemon gegeven
  PWKEY="<key>StandardInPath</key><string>$PWFILE</string>"
fi

start_daemon "$LABEL" || exit 1
log "Gestart: de Mac werkt op de achtergrond verder. Live volgen: tail -f $LOG"
exit 0
