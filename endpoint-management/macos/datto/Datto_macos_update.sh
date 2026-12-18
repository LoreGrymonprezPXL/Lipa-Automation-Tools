#!/bin/bash
# =============================================================================
# Lipa ICT - Datto RMM component: macOS update/upgrade naar de nieuwste versie
#
#   Starter (Datto-job, enkele seconden) -> eenmalige LaunchDaemon -> worker
#   De worker wacht zo nodig op netstroom, haalt de installer op en installeert.
#   Datto "Completed" betekent: daemon gestart. Het resultaat staat in het log.
#   Uitgesteld of mislukt? De volgende run probeert opnieuw: plan de job terugkerend.
#
#   Live meekijken (SSH):   tail -f /var/log/lipa-macos-upgrade.log
#
# Datto-variabelen (alle optioneel):
#   ADMIN_USER / ADMIN_PASS  volume-owner, alleen Apple Silicon [clientadmin / -]
#                            (ADMIN_PASS verplicht als gemaskeerde variabele)
#   MIN_FREE_GB              minimaal vrije schijfruimte in GB           [35]
#   INSTALLER_VERSION        vaste installerversie, bv. 26.7.3           [leeg = nieuwste]
#   RESTART_WARN_SEC         zo lang staat de herstart-melding open      [120]
#   MAX_DEFERRALS            maximaal aantal keren uitstellen            [2]
#   TEST_UI_ONLY             alleen meldingen testen, niets upgraden     [false]
#   TEST_UI_TIMEOUT          tijd per testmelding in seconden            [15]
#   TEST_LOW_DISK_MSG        melding te weinig opslagruimte tonen        [false]
#   TEST_NO_AC_MSG           niet-blokkerende netstroommelding tonen     [false]
#   TEST_NORMAL_RESTART_MSG  herstartmelding met uitstel tonen           [false]
#   TEST_FORCED_RESTART_MSG  verplichte herstartmelding tonen            [false]
#
# macOS 12 en hoger wordt ondersteund; oudere versies worden stil overgeslagen.
# Exitcodes: 0 = gestart, test klaar, al bezig of niet ondersteund | 1 = daemonfout
#            2 = configuratie of pre-flight niet OK
# =============================================================================

ADMIN_USER="${ADMIN_USER:-clientadmin}"
ADMIN_PASS="${ADMIN_PASS:-}"
export -n ADMIN_PASS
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
WORKER_LOCKDIR=$DIR/worker.lock
UI_LOCKDIR=$DIR/ui-popup.lock
INSTALLER_READY=$DIR/installer-ready
START_LOCKDIR=/var/run/lipa-macos-upgrade-start.lock
APPS=/Applications
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

# ---- Functies (de worker gebruikt dezelfde) ----------------------------------
log()      { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }
run()      { "$@" >>"$LOG" 2>&1; }                   # uitvoer van commando's live naar het logbestand
version_valid() {
  [[ "$1" =~ ^[0-9]+([.][0-9]+){0,3}$ ]]
}

ac_ok() {
  local batt_info
  batt_info=$(pmset -g batt 2>/dev/null) || batt_info=""
  case "$batt_info" in
    *"No batteries found"*|*"No battery found"*) return 0 ;;
  esac
  printf '%s\n' "$batt_info" | grep -q 'AC Power'
}

# Read installer version from metadata without mounting SharedSupport.dmg.
app_version() {
  local app="$1" v="" info="$1/Contents/SharedSupport/InstallInfo.plist"
  [ -d "$app" ] || return 1
  if [ -s "$info" ]; then
    v=$(/usr/libexec/PlistBuddy -c 'Print :System Image Info:version' "$info" 2>/dev/null) || v=""
  fi
  if ! version_valid "$v"; then
    v=$(printf '%s\n' "$v" | sed -nE 's/^[^0-9]*([0-9]+([.][0-9]+){0,3}).*/\1/p')
  fi
  if ! version_valid "$v" && [ -s "$app/Contents/Info.plist" ]; then
    v=$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformVersion' "$app/Contents/Info.plist" 2>/dev/null) || v=""
  fi
  if ! version_valid "$v"; then
    v=$(printf '%s\n' "$v" | sed -nE 's/^([0-9]+([.][0-9]+){0,3}).*/\1/p')
  fi
  version_valid "$v" || return 1
  printf '%s\n' "$v"
}

installer_complete() {
  local app="$1"
  [ -d "$app" ] &&
    [ -x "$app/Contents/Resources/startosinstall" ] &&
    app_version "$app" >/dev/null
}

has_complete_installer() {
  local app version
  for app in "$APPS"/Install\ macOS*.app; do
    installer_complete "$app" || continue
    version=$(app_version "$app") || continue
    installer_ready_matches "$app" "$version" && return 0
  done
  return 1
}

free_gb() {
  local target="/System/Volumes/Data" free
  [ -d "$target" ] || target="/"
  free=$(df -Pk "$target" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')
  case "$free" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$free"
}

volume_owner_ok() {
  local uuid users
  uuid=$(dscl . -read "/Users/$ADMIN_USER" GeneratedUID 2>/dev/null |
    awk '$1 == "GeneratedUID:" {print $2; exit}')
  if ! [[ "$uuid" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
    log "FOUT: GeneratedUID voor '$ADMIN_USER' ontbreekt of is ongeldig."
    return 1
  fi

  users=$(diskutil apfs listUsers / 2>/dev/null) || {
    log "FOUT: diskutil apfs listUsers is mislukt."
    return 1
  }
  if [ -z "$users" ]; then
    log "FOUT: diskutil apfs listUsers gaf geen uitvoer."
    return 1
  fi

  printf '%s\n' "$users" | awk -v uuid="$uuid" '
    /^\+--/ {
      if (in_user && owner) found = 1
      in_user = index($0, uuid) > 0
      owner = 0
      next
    }
    in_user && /Volume Owner: Yes/ { owner = 1 }
    END {
      if (in_user && owner) found = 1
      exit !found
    }'
}

write_password_file() {
  local tmp="${PWFILE}.tmp.$$" old
  for old in "$PWFILE".tmp.*; do
    [ -f "$old" ] && rm -f "$old"
  done
  ( umask 077; printf '%s\n' "$ADMIN_PASS" > "$tmp" ) || {
    rm -f "$tmp"
    return 1
  }
  if ! chown root:wheel "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$PWFILE"; then
    rm -f "$tmp"
    return 1
  fi
  unset ADMIN_PASS
}

version_gt() {
  awk -v a="$1" -v b="$2" '
    BEGIN {
      split(a, av, /[.]/); split(b, bv, /[.]/)
      for (i = 1; i <= 4; i++) {
        if (av[i] + 0 > bv[i] + 0) exit 0
        if (av[i] + 0 < bv[i] + 0) exit 1
      }
      exit 1
    }'
}

installer_version_eligible() {
    local version="$1" current="$2"
    local version_major="${version%%.*}" current_major="${current%%.*}"
    version_gt "$version" "$current" || return 1
    version_gt "$version_major" "$current_major" || return 1
    [ -z "$INSTALLER_VERSION" ] || [ "$version" = "$INSTALLER_VERSION" ]
}

# Een al gedownloade installer die nog bruikbaar is: find_reusable <huidige versie> <nieuwste major>
installer_signature() {
  local app="$1" dmg="$1/Contents/SharedSupport/SharedSupport.dmg"
  local start="$1/Contents/Resources/startosinstall" info="$1/Contents/SharedSupport/InstallInfo.plist"
  local dmg_signature start_signature info_signature
  if [ -e "$dmg" ]; then
    dmg_signature=$(stat -f '%z:%m' "$dmg" 2>/dev/null) || return 1
  else
    dmg_signature=missing
  fi
  start_signature=$(stat -f '%z:%m' "$start" 2>/dev/null) || return 1
  if [ -s "$info" ]; then
    info_signature=$(stat -f '%z:%m' "$info" 2>/dev/null) || return 1
  else
    info_signature=$(stat -f '%z:%m' "$1/Contents/Info.plist" 2>/dev/null) || return 1
  fi
  printf 'dmg=%s;start=%s;info=%s\n' "$dmg_signature" "$start_signature" "$info_signature"
}

installer_ready_matches() {
  local app="$1" version="$2" signature ready_app ready_version ready_signature
  local dmg="$app/Contents/SharedSupport/SharedSupport.dmg"
  signature=$(installer_signature "$app") || return 1
  if IFS='|' read -r ready_app ready_version ready_signature < "$INSTALLER_READY" 2>/dev/null &&
      [ "$ready_app" = "$app" ] &&
      [ "$ready_version" = "$version" ] &&
      [ "$ready_signature" = "$signature" ]; then
    return 0
  fi

  log "Bestaande installer gevonden; volledigheid wordt gecontroleerd."
  if [ -s "$dmg" ]; then
    if ! hdiutil verify -quiet "$dmg" >>"$LOG" 2>&1; then
      log "WAARSCHUWING: bestaande installer is onvolledig of beschadigd."
      return 1
    fi
  elif ! codesign --verify --deep --strict "$app" >>"$LOG" 2>&1; then
    log "WAARSCHUWING: bestaande installer is onvolledig of beschadigd."
    return 1
  fi
  if ! mark_installer_ready "$app" "$version"; then
    log "WAARSCHUWING: installerstatus kon niet worden bijgewerkt."
  fi
  return 0
}

mark_installer_ready() {
  local app="$1" version="$2" signature tmp="${INSTALLER_READY}.tmp.$$"
  signature=$(installer_signature "$app") || return 1
  printf '%s|%s|%s\n' "$app" "$version" "$signature" > "$tmp" || {
    rm -f "$tmp"
    return 1
  }
  if ! chown root:wheel "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$INSTALLER_READY"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

find_installer_candidate() {
  local app v target="${INSTALLER_VERSION:-$2}" require_ready="${3:-false}"
  for app in "$APPS"/Install\ macOS*.app; do
    installer_complete "$app" || continue
    v=$(app_version "$app") || continue
    installer_version_eligible "$v" "$1" || continue
    version_gt "$v" "$target" && continue
    version_gt "$target" "$v" && continue
    if [ "$require_ready" = true ]; then
      installer_ready_matches "$app" "$v" || continue
    fi
    printf '%s\n' "$app"; return 0
  done
  return 1
}

find_reusable() {
  find_installer_candidate "$1" "$2" true
}

find_local_installer() {
  local current="$1" app version best="" best_version=""
  for app in "$APPS"/Install\ macOS*.app; do
    installer_complete "$app" || continue
    version=$(app_version "$app") || continue
    installer_version_eligible "$version" "$current" || continue
    installer_ready_matches "$app" "$version" || continue
    if [ -z "$best_version" ] || version_gt "$version" "$best_version"; then
      best="$app"
      best_version="$version"
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# Escape AppleScript string literals before inserting text into source code.
applescript_escape() {
  local text="$1"
  text=${text//\\/\\\\}
  text=${text//\"/\\\"}
  text=${text//$'\n'/\\n}
  text=${text//$'\r'/\\r}
  printf '%s' "$text"
}

# Modal melding in the logged-in user's GUI session.
notify() {   # notify "<tekst>" <sec>
  local u uid out escaped script rc
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|loginwindow|_mbsetupuser) log "Melding overgeslagen: niemand ingelogd."; return 0;; esac
  uid=$(id -u "$u")
  if ! popup_lock_acquire; then
    log "WAARSCHUWING: melding aan '$u' overgeslagen; een andere melding is actief."
    return 0
  fi
  escaped=$(applescript_escape "$1")
  script="display dialog \"$escaped\" with title \"Lipa ICT - macOS update\" buttons {\"OK\"} default button \"OK\" with icon caution giving up after $2"
  out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e "$script" 2>&1)
  rc=$?
  popup_lock_release
  if [ "$rc" -ne 0 ]; then
    log "WAARSCHUWING: melding aan '$u' mislukt (rc=$rc): $out"
  else
    log "Melding aan '$u' (max $2 s): ${out:-geen uitvoer}"
  fi
}

# Notification banner; leave a short gap so it does not overlap another popup.
notify_banner() {
  local text="$1" u uid escaped script
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|loginwindow|_mbsetupuser) log "Melding overgeslagen: niemand ingelogd."; return 0;; esac
  uid=$(id -u "$u")
  if ! popup_lock_acquire; then
    log "WAARSCHUWING: notificatie aan '$u' overgeslagen; een andere melding is actief."
    return 0
  fi
  escaped=$(applescript_escape "$text")
  script="display notification \"$escaped\" with title \"Lipa ICT - macOS update\""
  if launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e "$script" >>"$LOG" 2>&1; then
    sleep 5
  else
    log "WAARSCHUWING: notificatie aan '$u' kon niet worden getoond."
  fi
  popup_lock_release
}

fail() {
  local message="$1" user_message="${2:-}"
  log "FOUT: $message"
  [ -n "$user_message" ] || user_message="De update kan niet starten. Neem contact op met IT: $SUPPORT_TEL."
  notify_banner "$user_message"
  exit 2
}

notify_power() {
  notify_banner "Sluit uw oplader aan. De update start vanzelf."
}

pid_is_running() {
  [[ "$1" =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null
}

popup_lock_acquire() {
  local owner i recovery="${UI_LOCKDIR}.recovery" attempts=$((RESTART_WARN_SEC + 10))
  for ((i = 0; i < attempts; i++)); do
    if mkdir "$UI_LOCKDIR" 2>/dev/null; then
      if ! printf '%s\n' "$$" > "$UI_LOCKDIR/pid"; then
        rmdir "$UI_LOCKDIR" 2>/dev/null
        return 1
      fi
      return 0
    fi

    owner=$(cat "$UI_LOCKDIR/pid" 2>/dev/null)
    if pid_is_running "$owner" || [ ! -f "$UI_LOCKDIR/pid" ]; then
      sleep 1
      continue
    fi
    if mkdir "$recovery" 2>/dev/null; then
      owner=$(cat "$UI_LOCKDIR/pid" 2>/dev/null)
      if ! pid_is_running "$owner"; then
        rm -f "$UI_LOCKDIR/pid"
        rmdir "$UI_LOCKDIR" 2>/dev/null
      fi
      rmdir "$recovery" 2>/dev/null
    fi
    sleep 1
  done
  return 1
}

popup_lock_release() {
  local owner
  owner=$(cat "$UI_LOCKDIR/pid" 2>/dev/null)
  if [ "$owner" = "$$" ]; then
    rm -f "$UI_LOCKDIR/pid"
    rmdir "$UI_LOCKDIR" 2>/dev/null
  fi
}

worker_pid_is_running() {
  local pid="$1" command
  pid_is_running "$pid" || return 1
  command=$(ps -p "$pid" -o command= 2>/dev/null)
  printf '%s\n' "$command" | grep -F "$WORKER" >/dev/null
}

release_start_lock() {
  local owner
  owner=$(cat "$START_LOCKDIR/pid" 2>/dev/null)
  if [ "$owner" = "$$" ]; then
    rm -f "$START_LOCKDIR/pid"
    rmdir "$START_LOCKDIR" 2>/dev/null
  fi
}

create_start_lock() {
  mkdir "$START_LOCKDIR" 2>/dev/null || return 1
  if ! printf '%s\n' "$$" > "$START_LOCKDIR/pid"; then
    rmdir "$START_LOCKDIR" 2>/dev/null
    return 1
  fi
  trap 'release_start_lock' EXIT
  return 0
}

acquire_start_lock() {
  local owner i recovery="$START_LOCKDIR.recovery"
  create_start_lock && return 0

  for i in 1 2 3; do
    owner=$(cat "$START_LOCKDIR/pid" 2>/dev/null)
    [[ "$owner" =~ ^[0-9]+$ ]] && break
    sleep 1
  done
  if pid_is_running "$owner"; then
    return 2
  fi
  if ! [[ "$owner" =~ ^[0-9]+$ ]]; then
    if [ ! -d "$START_LOCKDIR" ] && create_start_lock; then
      return 0
    fi
    log "FOUT: start-lock bestaat maar heeft geen geldige PID; controleer $START_LOCKDIR."
    return 1
  fi
  if ! mkdir "$recovery" 2>/dev/null; then
    log "WAARSCHUWING: start-lock wordt al hersteld; probeer de Quick Job opnieuw."
    return 2
  fi

  owner=$(cat "$START_LOCKDIR/pid" 2>/dev/null)
  if pid_is_running "$owner"; then
    rmdir "$recovery" 2>/dev/null
    return 2
  fi
  rm -f "$START_LOCKDIR/pid"
  if ! rmdir "$START_LOCKDIR" 2>/dev/null; then
    rmdir "$recovery" 2>/dev/null
    return 1
  fi
  rmdir "$recovery" 2>/dev/null
  create_start_lock && return 0
  return 2
}

worker_cleanup() {
  rm -f "$PWFILE"
  local owner
  owner=$(cat "$WORKER_LOCKDIR/pid" 2>/dev/null)
  if [ "$owner" = "$$" ]; then
    rm -f "$WORKER_LOCKDIR/pid"
    rmdir "$WORKER_LOCKDIR" 2>/dev/null
  fi
}

worker_lock() {
  local owner
  if mkdir "$WORKER_LOCKDIR" 2>/dev/null; then
    if ! printf '%s\n' "$$" > "$WORKER_LOCKDIR/pid"; then
      rmdir "$WORKER_LOCKDIR" 2>/dev/null
      return 1
    fi
    trap 'worker_cleanup' EXIT
    return 0
  fi
  owner=$(cat "$WORKER_LOCKDIR/pid" 2>/dev/null)
  if worker_pid_is_running "$owner"; then
    log "Worker draait al (PID $owner); deze start stopt."
    return 2
  fi
  log "FOUT: verouderde worker-lock aangetroffen; start opnieuw via een Quick Job."
  return 1
}

daemon_loaded() {
  launchctl print "system/$LABEL" >/dev/null 2>&1
}

daemon_active() {
  local status
  status=$(launchctl print "system/$LABEL" 2>/dev/null) || return 1
  printf '%s\n' "$status" | grep -Eq 'state = running|pid = [1-9][0-9]*'
}

worker_lock_active() {
  local owner
  owner=$(cat "$WORKER_LOCKDIR/pid" 2>/dev/null)
  worker_pid_is_running "$owner"
}

daemon_started() {
  printf '%s\n' "$1" | grep -Eq 'state = running|pid = [1-9][0-9]*|runs = [1-9][0-9]*'
}

clear_stale_worker_lock() {
  local owner
  [ -d "$WORKER_LOCKDIR" ] || return 0
  owner=$(cat "$WORKER_LOCKDIR/pid" 2>/dev/null)
  if worker_pid_is_running "$owner"; then
    log "Worker draait al (PID $owner); niets opnieuw starten."
    return 1
  fi
  rm -f "$WORKER_LOCKDIR/pid"
  rmdir "$WORKER_LOCKDIR" 2>/dev/null || {
    log "FOUT: worker-lock kon niet veilig worden opgeruimd."
    return 1
  }
}

# Wacht op netstroom; na aansluiten gaat de worker automatisch verder.
wait_for_power() {
  local batt_info batt_pct seconds_since_notice=0
  ac_ok && return 0

  batt_info=$(pmset -g batt 2>/dev/null)
  batt_pct=$(printf '%s\n' "$batt_info" | grep -Eo '[0-9]+%' | head -n 1 | tr -d '%')
  if [ -n "$batt_pct" ]; then
    log "WAARSCHUWING: Mac hangt niet aan netstroom (AC Power); batterij ${batt_pct}%. Wachten op netstroom."
    if [ "$batt_pct" -lt 20 ]; then
      log "WAARSCHUWING: batterij is laag (${batt_pct}%); voorkom stroomuitval tijdens de installatie."
    fi
  else
    log "WAARSCHUWING: Mac hangt niet aan netstroom (AC Power); batterijpercentage niet beschikbaar."
  fi
  notify_power

  while ! ac_ok; do
    sleep 5
    seconds_since_notice=$((seconds_since_notice + 5))
    if [ "$seconds_since_notice" -ge 600 ]; then
      log "WAARSCHUWING: nog steeds geen netstroom; de update start automatisch zodra de lader is aangesloten."
      notify_power
      seconds_since_notice=0
    fi
  done

  log "Netstroom aangesloten; download/installatie gaat verder."
  return 0
}

start_caffeinate() {
  caffeinate -i -m -s -w $$ >/dev/null 2>&1 &
}

# Vraagt bij herstart om bevestiging met max $MAX_DEFERRALS keer uitstellen.
# Geen reactie telt als uitstellen. Return 0 = nu doorgaan | 1 = uitgesteld
ask_restart() {
  local u uid count rem out script escaped
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|loginwindow|_mbsetupuser)
    log "Geen actieve GUI-gebruiker; herstart gaat door."
    rm -f "$DEFER_FILE"
    return 0
    ;;
  esac

  count=0
  [ -f "$DEFER_FILE" ] && count=$(cat "$DEFER_FILE" 2>/dev/null || echo 0)
  case "$count" in ''|*[!0-9]*) count=0;; esac
  uid=$(id -u "$u")
  if ! popup_lock_acquire; then
    log "WAARSCHUWING: herstartmelding kon niet worden getoond; de update wordt uitgesteld zonder een uitstelbeurt te verbruiken."
    return 1
  fi

  if [ "$count" -lt "$MAX_DEFERRALS" ]; then
    rem=$((MAX_DEFERRALS - count))
    escaped=$(applescript_escape "Sla uw werk op en klik op Nu herstarten. Wilt u uitstellen, klik dan op Uitstellen (nog maximaal $rem keer).")
    script="display dialog \"$escaped\" with title \"Lipa ICT - macOS update\" buttons {\"Uitstellen\", \"Nu herstarten\"} default button \"Uitstellen\" with icon caution giving up after $RESTART_WARN_SEC"
    out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e "$script" 2>&1)
    popup_lock_release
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

  escaped=$(applescript_escape "Sla uw werk op en klik op Nu herstarten. De update start daarna; uitstellen kan niet meer.")
  script="display dialog \"$escaped\" with title \"Lipa ICT - macOS update\" buttons {\"Nu herstarten\"} default button \"Nu herstarten\" with icon caution giving up after $RESTART_WARN_SEC"
  out=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e "$script" 2>&1)
  popup_lock_release
  log "Verplichte herstartmelding aan '$u': ${out:-geen uitvoer}"
  rm -f "$DEFER_FILE"
  return 0
}

quit_user_apps() {
  local u uid script result rc line
  u=$(stat -f%Su /dev/console 2>/dev/null)
  case "$u" in ""|root|loginwindow|_mbsetupuser)
    log "Geen GUI-sessie; gebruikersapps afsluiten overgeslagen."
    return 0
    ;;
  esac

  uid=$(id -u "$u") || {
    log "OPEN:onbekend (gebruikers-ID voor '$u' kon niet worden bepaald)."
    return 0
  }
  script='tell application "System Events"
    set visibleApps to name of every application process whose background only is false
    set closedApps to {}
    set openApps to {}
    repeat with appName in visibleApps
      set appNameText to appName as text
      if appNameText is not "Finder" and appNameText is not "osascript" then
        try
          with timeout of 30 seconds
            tell application appNameText to quit
            delay 0.5
            if exists (application process whose name is appNameText) then
              set end of openApps to appNameText
            else
              set end of closedApps to appNameText
            end if
          end timeout
        on error
          set end of openApps to appNameText
        end try
      end if
    end repeat
    set oldDelimiters to AppleScript'\''s text item delimiters
    set AppleScript'\''s text item delimiters to ", "
    set closedText to "geen"
    set openText to "geen"
    if (count of closedApps) > 0 then set closedText to closedApps as text
    if (count of openApps) > 0 then set openText to openApps as text
    set AppleScript'\''s text item delimiters to oldDelimiters
    return "CLOSED:" & closedText & linefeed & "OPEN:" & openText
  end tell'

  result=$(launchctl asuser "$uid" sudo -u "$u" /usr/bin/osascript -e "$script" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log "OPEN:onbekend (apps afsluiten voor '$u' mislukte, rc=$rc): $result"
    return 0
  fi
  while IFS= read -r line; do
    [ -n "$line" ] && log "$line"
  done <<< "$result"
  return 0
}

# ---- Worker: draait als LaunchDaemon, los van de Datto-job -------------------
worker() {
  local arch osver cur newest="" app="" candidate="" version="" name rc list agreed=0 pass="" pass_loaded=0 old_app lock_rc
  local installer_list installer_rc catalog_versions listed_version local_installer
  local fetch auth
  fetch=(--fetch-full-installer); auth=()
  worker_lock; lock_rc=$?
  case "$lock_rc" in
    0) ;;
    2) return 0 ;;
    *) return 1 ;;
  esac

  arch=$(uname -m); osver=$(sw_vers -productVersion)
  cur=${osver%%.*}
  log "=== Worker gestart: macOS $osver ($arch) ==="
  if [ "$arch" = arm64 ]; then
    auth=(--user "$ADMIN_USER" --stdinpass)
  fi
  [ -n "$INSTALLER_VERSION" ] && fetch+=(--full-installer-version "$INSTALLER_VERSION")

  # 1) Haal de nieuwste volledige installer op als die nieuwer is dan de huidige versie.
  if [ -n "$INSTALLER_VERSION" ]; then
    if version_gt "${INSTALLER_VERSION%%.*}" "$cur"; then
      newest="$INSTALLER_VERSION"
    else
      log "Volledige installer overgeslagen: INSTALLER_VERSION $INSTALLER_VERSION heeft geen hogere major dan macOS $cur."
    fi
  else
    installer_list=$(softwareupdate --list-full-installers 2>&1)
    installer_rc=$?
    printf '%s\n' "$installer_list" >> "$LOG"
    if [ "$installer_rc" -ne 0 ]; then
      log "WAARSCHUWING: softwareupdate --list-full-installers gaf code $installer_rc."
    fi
    catalog_versions=$(printf '%s\n' "$installer_list" |
      sed -n 's/.*Version: \([0-9][0-9.]*\).*/\1/p')
    while IFS= read -r listed_version; do
      version_valid "$listed_version" || continue
      if [ -z "$newest" ] || version_gt "$listed_version" "$newest"; then
        newest="$listed_version"
      fi
    done <<< "$catalog_versions"
    log "Huidige versie: $osver | nieuwste installer in catalogus: ${newest:-onbekend}"
    if [ -n "$newest" ] && ! version_gt "${newest%%.*}" "$cur"; then
      log "Volledige installer overgeslagen: nieuwste versie $newest heeft geen hogere major dan macOS $cur."
      newest=""
    fi
    if [ -z "$newest" ] && [ -z "$catalog_versions" ]; then
      local_installer=$(find_local_installer "$osver") || local_installer=""
      if [ -n "$local_installer" ]; then
        newest=$(app_version "$local_installer") || newest=""
        [ -n "$newest" ] && log "Catalogus gaf geen nieuwere versie; bestaande installer wordt gebruikt: $local_installer"
      fi
    fi
  fi

  if [ -n "$newest" ]; then
    wait_for_power
    start_caffeinate
    if app=$(find_reusable "$osver" "$newest"); then
      log "Installer staat al klaar: $app"
    else
      for old_app in "$APPS"/Install\ macOS*.app; do
        [ -d "$old_app" ] && log "Bestaande installer behouden voor hergebruik/resume: $old_app"
      done
      log "Installer ophalen: softwareupdate ${fetch[*]}  (duurt lang, voortgang hieronder)"
      if run softwareupdate "${fetch[@]}"; then
        candidate=$(find_installer_candidate "$osver" "$newest") || candidate=""
        if [ -n "$candidate" ]; then
          version=$(app_version "$candidate") || version=""
          if [ -n "$version" ]; then
            if ! mark_installer_ready "$candidate" "$version"; then
              log "WAARSCHUWING: installerstatus kon niet worden opgeslagen; installer wordt alleen deze run gebruikt."
            fi
            app="$candidate"
          fi
        fi
        if [ -z "$app" ]; then
          log "WAARSCHUWING: download eindigde zonder complete, bruikbare installer."
        fi
      else
        log "FOUT: ophalen van de macOS-installer is mislukt."
        app=""
      fi
    fi

    if [ -n "$app" ]; then
      name=$(basename "$app" .app); name=${name#Install }
      log "Installer klaar: $name."
      wait_for_power
      ask_restart || { log "Upgrade uitgesteld door gebruiker."; return 0; }
      if [ "$arch" = arm64 ] && [ "$pass_loaded" -eq 0 ]; then
        if ! IFS= read -r pass; then
          log "FOUT: volume-owner wachtwoord kon niet worden gelezen."
          return 1
        fi
        rm -f "$PWFILE"
        pass_loaded=1
      fi
      agreed=1
      quit_user_apps
      run "$app/Contents/Resources/startosinstall" --agreetolicense --nointeraction "${auth[@]}" < <(printf '%s\n' "$pass"); rc=$?
      log "startosinstall eindigde met code $rc"
      [ "$rc" -eq 0 ] && { log "Upgrade gestart; de Mac herstart zo."; return 0; }
      log "WAARSCHUWING: startosinstall voor macOS $version mislukt (code $rc); terugval op softwareupdate --list en --install --all --restart."
    else
      log "Geen installer beschikbaar; verder met kleine updates."
    fi
  fi

  # 2) Geen bruikbare volledige installer (of upgrade mislukt): gewone updates
  list=$(softwareupdate --list 2>&1); rc=$?
  printf '%s\n' "$list" >> "$LOG"
  [ "$rc" -eq 0 ] || { log "FOUT: softwareupdate --list mislukt (code $rc)."; return "$rc"; }
  if ! echo "$list" | grep -q 'Label:'; then
    if echo "$list" | grep -Eqi 'No updates are available|geen (updates|nieuwe software) beschikbaar'; then
      log "=== Geen updates beschikbaar ==="
      return 0
    fi
    log "FOUT: softwareupdate --list gaf geen update-lijst en bevestigde niet dat er geen updates zijn."
    return 1
  fi

  wait_for_power
  start_caffeinate
  if echo "$list" | grep -qi 'action: restart'; then     # herstart nodig? dan pas een melding
    log "Updates eerst downloaden, daarna pas de gebruiker storen."
    run softwareupdate --download --all || log "WAARSCHUWING: vooraf downloaden mislukt."
    if [ "$agreed" -eq 0 ]; then
      ask_restart || { log "Update uitgesteld door gebruiker."; return 0; }
      agreed=1
    fi
  fi
  if [ "$arch" = arm64 ] && [ "$pass_loaded" -eq 0 ]; then
    if ! IFS= read -r pass; then
      log "FOUT: volume-owner wachtwoord kon niet worden gelezen."
      return 1
    fi
    rm -f "$PWFILE"
    pass_loaded=1
  fi
  log "Kleine updates: softwareupdate --install --all --restart"
  [ "$agreed" -eq 1 ] && quit_user_apps
  run softwareupdate --install --all --restart "${auth[@]}" < <(printf '%s\n' "$pass"); rc=$?
  log "softwareupdate eindigde met code $rc"
  log "=== Worker klaar ==="
  return "$rc"
}

# ---- Eenmalige LaunchDaemon: draait de worker los van de Datto-job -------------
start_daemon() {
  local plist="$DIR/$LABEL.plist" plist_tmp="$DIR/$LABEL.plist.tmp.$$"
  local worker_tmp="$WORKER.tmp.$$" status="" loaded=0 i

  if daemon_active || worker_lock_active; then
    log "Daemon $LABEL draait al; geen tweede worker gestart."
    return 0
  fi

  if daemon_loaded; then
    if ! launchctl bootout "system/$LABEL" >>"$LOG" 2>&1; then
      if daemon_active; then
        log "Daemon $LABEL is actief; geen tweede worker gestart."
        return 0
      fi
      log "FOUT: oude daemon $LABEL kon niet worden verwijderd."
      return 1
    fi
  fi

  {
    echo '#!/bin/bash'
    declare -p LOG LABEL APPS ADMIN_USER INSTALLER_VERSION RESTART_WARN_SEC PATH PWFILE MAX_DEFERRALS DEFER_FILE SUPPORT_TEL WORKER WORKER_LOCKDIR UI_LOCKDIR INSTALLER_READY
    declare -f log run version_valid ac_ok app_version installer_complete has_complete_installer installer_signature installer_ready_matches mark_installer_ready version_gt installer_version_eligible find_installer_candidate find_reusable find_local_installer applescript_escape notify notify_banner notify_power pid_is_running popup_lock_acquire popup_lock_release worker_pid_is_running worker_cleanup worker_lock wait_for_power start_caffeinate ask_restart quit_user_apps worker
    echo 'worker "$@"'
  } > "$worker_tmp" || {
    rm -f "$PWFILE"
    log "FOUT: worker-script kon niet worden aangemaakt."
    return 1
  }
  chmod 700 "$worker_tmp" && chown root:wheel "$worker_tmp" && mv -f "$worker_tmp" "$WORKER" || {
    rm -f "$worker_tmp"
    rm -f "$PWFILE"
    log "FOUT: worker-script kon niet veilig worden geplaatst."
    return 1
  }

  cat > "$plist_tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$WORKER</string></array>
  <key>RunAtLoad</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$LOG</string>
  $PWKEY
</dict></plist>
EOF
  if ! chown root:wheel "$plist_tmp" || ! chmod 600 "$plist_tmp" || ! mv -f "$plist_tmp" "$plist"; then
    rm -f "$plist_tmp"
    rm -f "$PWFILE"
    log "FOUT: LaunchDaemon-plist kon niet veilig worden geplaatst."
    return 1
  fi

  if ! launchctl bootstrap system "$plist" >>"$LOG" 2>&1; then
    if ! daemon_loaded; then
      rm -f "$plist" "$PWFILE"
      log "FOUT: launchctl bootstrap is mislukt (zie $LOG)."
      return 1
    fi
    log "WAARSCHUWING: bootstrap meldde een fout, maar daemonstatus wordt gecontroleerd."
  fi

  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if status=$(launchctl print "system/$LABEL" 2>&1); then
      if daemon_started "$status"; then
        loaded=1
        break
      fi
    fi
    sleep 1
  done
  if [ "$loaded" -ne 1 ]; then
    log "FOUT: daemon $LABEL werd niet zichtbaar in launchctl; plist en wachtwoordbestand blijven voor herstel staan."
    return 1
  fi

  log "Daemon $LABEL bevestigd: $(printf '%s\n' "$status" | grep -E 'state =|pid =|last exit code' | tr -s ' \n' ' ')"
  rm -f "$plist"
}

# ---- Controle van root en configuratie ----------------------------------------
[ "$(id -u)" -eq 0 ] || { echo "Dit script moet als root draaien."; exit 2; }
for v in MIN_FREE_GB RESTART_WARN_SEC MAX_DEFERRALS TEST_UI_TIMEOUT; do
  case "${!v}" in ''|*[!0-9]*) echo "FOUT: $v moet een geheel getal zijn (nu: '${!v}')."; exit 2;; esac
done
if [ -n "$INSTALLER_VERSION" ] && ! version_valid "$INSTALLER_VERSION"; then
  echo "FOUT: ongeldige INSTALLER_VERSION '$INSTALLER_VERSION'."
  exit 2
fi
if [ "$MIN_FREE_GB" -lt 1 ] || [ "$RESTART_WARN_SEC" -lt 1 ] || [ "$TEST_UI_TIMEOUT" -lt 1 ]; then
  echo "FOUT: MIN_FREE_GB, RESTART_WARN_SEC en TEST_UI_TIMEOUT moeten groter dan nul zijn."
  exit 2
fi
if ! mkdir -p "$DIR" "$(dirname "$LOG")"; then
  echo "FOUT: scriptmappen konden niet worden aangemaakt."
  exit 1
fi
chown root:wheel "$DIR" && chmod 700 "$DIR" || { echo "FOUT: maprechten konden niet worden ingesteld."; exit 1; }
touch "$LOG" && chown root:wheel "$LOG" && chmod 600 "$LOG" || { echo "FOUT: logbestand kon niet veilig worden voorbereid."; exit 1; }

# ---- Veilige UI-testmodus -----------------------------------------------------
is_true() { case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in true|1|yes|on) return 0;; *) return 1;; esac; }
case "${1:-}" in --test-ui|test-ui) TEST_UI_ONLY=true ;; esac

if is_true "$TEST_UI_ONLY"; then
  RESTART_WARN_SEC="$TEST_UI_TIMEOUT"
  DEFER_FILE="$DEFER_FILE.test"                # echte uitstelteller niet aanraken
  log "=== UI-test: geen download, installatie of herstart ==="

  is_true "$TEST_LOW_DISK_MSG" && \
    notify "Er is te weinig ruimte voor de update. Neem contact op met IT: $SUPPORT_TEL." "$TEST_UI_TIMEOUT"
  is_true "$TEST_NO_AC_MSG" && \
    notify_power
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
if ! version_valid "$OS"; then
  fail "macOS-versie kon niet betrouwbaar worden bepaald: '${OS:-leeg}'."
fi
MAJ=${OS%%.*}
if [ "$MAJ" -lt 12 ]; then
  log "SKIP: macOS $OS is ouder dan macOS 12; deze job wordt zonder fout overgeslagen."
  exit 0
fi

acquire_start_lock
lock_rc=$?
case "$lock_rc" in
  0) ;;
  2) log "Een andere Quick Job of lockherstel loopt al; deze start wordt overgeslagen."; exit 0 ;;
  *) log "FOUT: start-lock kon niet veilig worden verkregen."; exit 1 ;;
esac

if daemon_active || worker_lock_active || pgrep -x startosinstall >/dev/null 2>&1; then
  log "Er loopt al een update op deze Mac; niets opnieuw starten."
  exit 0
fi
if daemon_loaded && ! launchctl bootout "system/$LABEL" >>"$LOG" 2>&1; then
  if daemon_active; then
    log "Daemon $LABEL is actief; niets opnieuw starten."
    exit 0
  fi
  fail "Oude daemon $LABEL kon niet veilig worden verwijderd."
fi
clear_stale_worker_lock || {
  if daemon_active; then
    log "Worker is al actief; deze Quick Job wordt overgeslagen."
    exit 0
  fi
  fail "Verouderde worker-lock kon niet veilig worden opgeruimd."
}

if ac_ok; then
  log "Netstroom beschikbaar (of geen batterij aanwezig); starter gaat verder."
else
  BATT_INFO=$(pmset -g batt 2>/dev/null)
  BATT_PCT=$(printf '%s\n' "$BATT_INFO" | grep -Eo '[0-9]+%' | head -n 1 | tr -d '%')
  if [ -n "$BATT_PCT" ]; then
    log "Mac werkt op batterij (${BATT_PCT}%); de worker wacht op netstroom vóór de download."
  else
    log "Voedingsbron kon niet worden vastgesteld; de worker controleert dit opnieuw."
  fi
fi

# Staat de installer al op schijf, dan is die ruimte (ongeveer 15 GB) niet opnieuw nodig.
NEED_GB=$MIN_FREE_GB
has_complete_installer && [ "$NEED_GB" -gt 15 ] && NEED_GB=$((NEED_GB - 15))
FREE=$(free_gb) || fail "Vrije schijfruimte kon niet worden bepaald."
[ "$FREE" -ge "$NEED_GB" ] || fail "Slechts ${FREE} GB vrij; minimaal ${NEED_GB} GB nodig." \
  "Er is te weinig ruimte voor de update. Neem contact op met IT: $SUPPORT_TEL."
log "Pre-flight OK: ${FREE} GB vrij."

if [ "$(uname -m)" = arm64 ]; then
  case "$ADMIN_USER" in ''|*[!A-Za-z0-9._-]*) fail "Ongeldige ADMIN_USER voor Apple Silicon." "De update kan niet starten. Neem contact op met IT." ;; esac
  [ -n "${ADMIN_PASS:-}" ] || fail "Apple Silicon vereist ADMIN_PASS (volume-owner: $ADMIN_USER)." "De update kan niet starten. Neem contact op met IT."
  volume_owner_ok || fail "'$ADMIN_USER' kon niet als APFS-volume-owner worden bevestigd." "De update kan niet starten. Neem contact op met IT."
  write_password_file || fail "Wachtwoordbestand kon niet veilig worden aangemaakt." "De update kan niet starten. Neem contact op met IT."
  PWKEY="<key>StandardInPath</key><string>$PWFILE</string>"
else
  rm -f "$PWFILE"
fi

start_daemon || exit 1
log "Gestart: de Mac werkt op de achtergrond verder. Live volgen: tail -f $LOG"
exit 0
