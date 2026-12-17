#!/bin/sh
# craft-update: keeps the Craft web apps (storytold) up to date from their GitHub releases.
# Per app and release: verify, unpack, add the nextcloud-craftsuite-layer translator, compress,
# switch in one step (the previous version stays for a rollback). Writes the start page. The apps
# and their names, colours, startup timeouts and oldest supported releases come from the app list
# of the pinned layer release (apps.json in its hosting bundle).
#   craft-update                  check all apps and update where a release is due
#   craft-update --status         installed, previous and blocked versions, translator state
#   craft-update --rollback APP   back to the previous version; the current one is blocked
set -u
umask 022

APPS_SPEC=${CRAFT_APPS:-auto}
BASE=${CRAFT_BASE:-/craft}
LANGUAGE=${CRAFT_LANGUAGE:-en}
LAYER_VERSION=${CRAFTSUITE_LAYER_VERSION:-}
LAYER_SHA256=${CRAFTSUITE_LAYER_SHA256:-}
LAYER_REPO=${CRAFTSUITE_LAYER_REPO:-hozwei/nextcloud-craftsuite-layer}
CANARY=${CRAFTSUITE_CANARY:-on}
STARTUP_TIMEOUTS=${CRAFTSUITE_STARTUP_TIMEOUTS:-}
API=https://api.github.com/repos
RAW=https://raw.githubusercontent.com
WWW=$BASE/www
REL=$WWW/releases
STATE=$BASE/state
LAYERS=$BASE/layer
# The layer's canary is its workflow canary.yml (daily, or started by hand), which tests the
# newest release of each app. When its newest run that tested the pinned layer started longer ago
# than this (seconds), new releases would wait for one without a word.
CANARY_STALE=259200
INJ=
HOLD=
APPS=
AUTO=
DEL=
MANIFEST=
MANIFEST_STATE=
MANIFEST_NOTE=
MANIFEST_BAD=
BAD_IDS=
ORDER=
LIST_ERRORS=0
RUNS='[]'
HORIZON=null
OPEN_APPS=
OPEN_URL=
FAILED_APPS=
FAILED_URL=
STALE=
NEWER=
CANARY_FETCHED=
# CRAFTSUITE_LAYER_VERSION=auto: the layer follows its releases (layer_auto).
LAYER_AUTO=
LAYER_NEW=
INUSE_V=
INUSE_SHA=
case $LAYER_VERSION in auto) LAYER_AUTO=1 LAYER_VERSION='' LAYER_SHA256='' ;; esac

log() { echo "$(date '+%F %T') $*"; }

hours=${CRAFT_MIN_AGE_HOURS:-24}
case $hours in
  '' | *[!0-9]*) log "ERROR - CRAFT_MIN_AGE_HOURS must be a whole number of hours"; exit 2 ;;
esac
hours=$(printf '%s' "$hours" | sed 's/^0*//')
case $hours in
  ???????*) log "ERROR - CRAFT_MIN_AGE_HOURS must be at most 999999 hours"; exit 2 ;;
esac
MIN_AGE=$(( ${hours:-0} * 3600 ))
case $LANGUAGE in
  de | en) ;;
  *) LANGUAGE=en ;;
esac
case ${CRAFT_UPDATE_TIME:-} in
  [0-9]:[0-5][0-9] | [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) ;;
  *) CRAFT_UPDATE_TIME=07:00 ;;
esac

# Removes a folder even if it holds read-only parts.
drop() { [ -e "$1" ] || return 0; chmod -R u+rwX "$1" 2>/dev/null; rm -rf "$1"; }

esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

# An app id: what names its folders, its translator and its path.
is_id() {
  case $1 in '' | *[!a-z0-9]* | [!a-z]*) return 1 ;; esac
  [ "${#1}" -le 32 ]
}

version_of() {
  z=$(readlink "$WWW/$1" 2>/dev/null) || return 0
  case $z in
    "releases/$1-"?*) echo "${z#releases/"$1"-}" ;;
  esac
}

# The apps being served: the links www/<app> -> releases/<app>-<version>.
installed_apps() {
  for l in "$WWW"/*; do
    [ -L "$l" ] || continue
    a=${l##*/}
    is_id "$a" && [ -n "$(version_of "$a")" ] && echo "$a"
  done
}

# The app list in the layer bundle $1 (apps.json, format 1), checked and reduced to the values used
# here, in MANIFEST: one line per app, in the list's order, the fields separated by tabs: id, repo,
# minVersion, startupTimeout, colour, name, short text (CRAFT_LANGUAGE, else English). Unknown
# fields are ignored, and an invalid colour, name, text or timeout is left out. An app with an
# invalid id, repo or minVersion is left out and named in MANIFEST_BAD (BAD_IDS: its id): its
# releases wait. MANIFEST_STATE: ok, missing (no apps.json: a layer before 0.5.0) or unusable
# (MANIFEST_NOTE says why).
load_manifest() {
  MANIFEST='' MANIFEST_NOTE='' MANIFEST_BAD='' BAD_IDS='' ORDER=''
  f=$1/apps.json
  if [ ! -f "$f" ]; then
    MANIFEST_STATE=missing
    MANIFEST_NOTE="layer $LAYER_VERSION has no app list (apps.json comes with layer 0.5.0 and later)"
    return 1
  fi
  MANIFEST_STATE=unusable
  # shellcheck disable=SC2016 # jq variables, not the shell's
  out=$(jq -r --arg lang "$LANGUAGE" '
    def text($n): if type == "string" then gsub("[[:cntrl:]]"; " ") | if length > 0 and length <= $n then . else null end else null end;
    if type != "object" then error("not an object")
    elif .format != 1 then "format \(.format | tostring | gsub("[^0-9a-zA-Z.]"; "?") | .[0:20])"
    elif (.apps | type) != "object" then error("no apps")
    else .apps | to_entries[] | .key as $id | .value as $a
      | if ($id | test("\\A[a-z][a-z0-9]{0,31}\\z") | not) then "bad\t\($id | gsub("[^a-zA-Z0-9_.-]"; "?") | .[0:40])\tits id"
        elif ($a | type) != "object" then "bad\t\($id)\tits entry"
        elif (($a.repo | type) != "string") or ($a.repo | test("\\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+\\z") | not) or ($a.repo | test("/\\.\\.?\\z")) then "bad\t\($id)\trepo"
        elif $a.minVersion != null and ((($a.minVersion | type) != "string") or ($a.minVersion | test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z") | not)) then "bad\t\($id)\tminVersion"
        else ["app", $id, $a.repo, ($a.minVersion // ""),
              (if ($a.startupTimeout | type) == "number" and $a.startupTimeout == ($a.startupTimeout | floor)
                  and $a.startupTimeout >= 1 and $a.startupTimeout <= 2147483647 then $a.startupTimeout | tostring else "" end),
              (if ($a.color | type) == "string" and ($a.color | test("\\A#[0-9a-f]{6}\\z")) then $a.color else "" end),
              ($a.name | text(40) // $id),
              ((if $lang == "de" then ($a.description.de? | text(200)) else null end) // ($a.description.en? | text(200)) // "")]
          | join("\t")
        end
    end' "$f" 2>/dev/null) || {
    MANIFEST_NOTE="the app list of layer $LAYER_VERSION (apps.json) cannot be read"
    return 1
  }
  case $out in
    format*)
      MANIFEST_NOTE="the app list of layer $LAYER_VERSION (apps.json) has ${out}, this updater reads format 1"
      return 1
      ;;
  esac
  MANIFEST_STATE=ok
  MANIFEST=$(printf '%s\n' "$out" | awk -F '\t' '$1 == "app" { sub(/^app\t/, ""); print }')
  MANIFEST_BAD=$(printf '%s\n' "$out" | awk -F '\t' '$1 == "bad" { printf "%s%s (%s)", s, $2, $3; s = ", " }')
  BAD_IDS=$(printf '%s\n' "$out" | awk -F '\t' '$1 == "bad" && $3 != "its id" { printf "%s ", $2 }')
  ORDER=$(printf '%s\n' "$out" | awk -F '\t' '$1 == "app" || ($1 == "bad" && $3 != "its id") { printf "%s ", $2 }')
  return 0
}

# Without a usable app list (the layer bundle cannot be used, or its apps.json not read), the last
# one that was usable (state/app-list) stands in for the order, names, texts and colours on the
# start page; every new release waits then anyway.
last_manifest() {
  [ -s "$STATE/app-list" ] || return 1
  MANIFEST=$(cat "$STATE/app-list") || return 1
  ORDER=$(printf '%s\n' "$MANIFEST" | cut -f1 | tr '\n' ' ')
}

# Field $2 of app $1 in MANIFEST: 1 repo, 2 minVersion, 3 startupTimeout, 4 colour, 5 name, 6 text.
mf() { printf '%s\n' "$MANIFEST" | awk -F '\t' -v a="$1" -v n="$2" '$1 == a { print $(n + 1); exit }'; }

in_manifest() { printf '%s\n' "$MANIFEST" | awk -F '\t' -v a="$1" '$1 == a { f = 1 } END { exit !f }'; }

# Resolves CRAFT_APPS into APPS: "auto" stands for every app of the app list (or, without one,
# for the installed apps), "<app>" adds one, "-<app>" leaves one out; a list of nothing but
# exclusions means auto with them. Counts its errors in LIST_ERRORS; with $1 = quiet it logs
# nothing (for --status and --rollback).
resolve_apps() {
  LIST_ERRORS=0
  add='' DEL='' AUTO='' bad='' nbad=0
  set -f
  for t in $APPS_SPEC; do
    case $t in
      auto) AUTO=1 ;;
      -*) if is_id "${t#-}"; then DEL="$DEL ${t#-}"; else bad=$t; fi ;;
      *) if is_id "$t"; then add="$add $t"; else bad=$t; fi ;;
    esac
    if [ -n "$bad" ]; then
      [ "${1:-}" = quiet ] || log "ERROR - CRAFT_APPS: '$(printf '%.40s' "$bad" | tr -c 'a-z0-9-' '?')' is neither auto, an app such as pdfcraft, nor -<app> to leave one out"
      LIST_ERRORS=$((LIST_ERRORS + 1))
      nbad=$((nbad + 1))
      bad=
    fi
  done
  set +f
  # Nothing but exclusions: auto with them. Nothing usable at all: the installed apps.
  [ -n "$add" ] || [ "$nbad" -gt 0 ] || AUTO=1
  list=
  if [ -n "$AUTO" ] && [ -n "$ORDER" ]; then
    list=$ORDER
  elif [ -n "$AUTO" ] || [ -z "$add" ]; then
    list=$(installed_apps | sort)
    if [ -n "$AUTO" ] && [ "${1:-}" != quiet ]; then
      if [ -n "$LAYER_AUTO" ] && [ -z "$LAYER_VERSION" ]; then
        :
      elif [ -z "$LAYER_VERSION" ] && [ -n "$list" ]; then
        log "CRAFT_APPS=auto without nextcloud-craftsuite-layer: the installed apps are kept up to date; name new apps in CRAFT_APPS"
      elif [ -z "$LAYER_VERSION" ]; then
        log "ERROR - CRAFT_APPS=auto takes its apps from the app list of nextcloud-craftsuite-layer, and no layer is set (CRAFTSUITE_LAYER_VERSION): name the apps in CRAFT_APPS, such as pdfcraft photocraft"
        LIST_ERRORS=$((LIST_ERRORS + 1))
      elif [ "$MANIFEST_STATE" = missing ]; then
        log "ERROR - CRAFT_APPS=auto: $MANIFEST_NOTE; name the apps in CRAFT_APPS (the installed ones are kept up to date)"
        LIST_ERRORS=$((LIST_ERRORS + 1))
      fi
    fi
  fi
  APPS=
  for a in $list $add; do
    case " $DEL $APPS " in *" $a "*) continue ;; esac
    APPS="${APPS:+$APPS }$a"
  done
  if [ -z "$APPS" ] && [ "${1:-}" != quiet ] && [ "$LIST_ERRORS" -eq 0 ] && [ -z "$HOLD" ]; then
    log "ERROR - CRAFT_APPS ('$(printf '%.200s' "$APPS_SPEC" | tr -c 'a-z0-9 -' '?')') stands for no app: name apps such as pdfcraft, or use auto"
    LIST_ERRORS=$((LIST_ERRORS + 1))
  fi
}

# name, short (two letters for a tile without icon), text and color of app $1, from the app list.
app_info() {
  name=$1 text='' color=''
  if in_manifest "$1"; then
    name=$(mf "$1" 5)
    text=$(mf "$1" 6)
    color=$(mf "$1" 4)
  fi
  short=$(printf '%s' "$name" | cut -c1-2)
  case $short in
    ??) case $short in *[!A-Za-z0-9]*) short=$(printf '%s' "$1" | cut -c1-2) ;; esac ;;
    *) short=$(printf '%s' "$1" | cut -c1-2) ;;
  esac
}

repo_of() {
  r=$(mf "$1" 1)
  echo "${r:-storytold/$1}"
}

# Whether version $1 is lower than $2 (both X.Y.Z; false when $2 is empty).
below() {
  [ -n "$2" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$1" ]
}

switch_to() {
  rm -f "$WWW/.$1.new"
  ln -s "releases/$1-$2" "$WWW/.$1.new" && mv -T "$WWW/.$1.new" "$WWW/$1"
}

# App icon (256 px, MIT/Apache-2.0) from the app's repository at the version's tag. Cosmetic
# only: without it the start page shows a tile with two letters.
fetch_icon() {
  [ -s "$3/app-icon.png" ] && return 0
  if curl -fsSL --retry 2 --connect-timeout 20 --max-time 60 --max-filesize 1048576 -o "$3/.app-icon.new" \
       "$RAW/$(repo_of "$1")/v$2/assets/app-icon/hicolor/256x256/apps/ai.storyteller.$1.png" 2>/dev/null &&
     [ "$(head -c 8 "$3/.app-icon.new" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ] &&
     mv -f "$3/.app-icon.new" "$3/app-icon.png"; then
    return 0
  fi
  rm -f "$3/.app-icon.new"
  return 1
}

# The hosting bundle of nextcloud-craftsuite-layer, pinned by version and SHA-256 (or taken by
# layer_auto). Downloaded once into layer/craftsuite-layer-hosting-<version>/; sets INJ to its
# inject-translator.sh. Without CRAFTSUITE_LAYER_VERSION the apps are served without the Nextcloud
# integration.
layer_ready() {
  INJ=
  [ -n "$LAYER_VERSION" ] || return 0
  case $LAYER_VERSION in
    *[!0-9A-Za-z.+-]* | [!0-9]*) log "layer: ERROR - invalid CRAFTSUITE_LAYER_VERSION '$LAYER_VERSION'"; return 1 ;;
  esac
  if [ "${#LAYER_SHA256}" -ne 64 ] || [ -n "$(printf '%s' "$LAYER_SHA256" | tr -d '0-9a-f')" ]; then
    log "layer: ERROR - CRAFTSUITE_LAYER_SHA256 must be the 64 lowercase hex digits of the bundle"
    return 1
  fi
  case $LAYER_REPO in
    */*/* | *[!A-Za-z0-9._/-]*) log "layer: ERROR - invalid CRAFTSUITE_LAYER_REPO '$LAYER_REPO'"; return 1 ;;
    ?*/?*) ;;
    *) log "layer: ERROR - invalid CRAFTSUITE_LAYER_REPO '$LAYER_REPO'"; return 1 ;;
  esac
  if [ -z "${CRAFTSUITE_ALLOWED_ORIGINS:-}" ]; then
    log "layer: ERROR - CRAFTSUITE_ALLOWED_ORIGINS is empty: name the Nextcloud origins that may frame the apps"
    return 1
  fi
  # shellcheck disable=SC2086 # one entry per line; the injector takes 1 to 2147483647 ms
  if printf '%s\n' $STARTUP_TIMEOUTS | awk -F= 'NF && !(NF == 2 && $1 ~ /^[a-z0-9_-]+$/ &&
       $2 ~ /^[1-9][0-9]*$/ && length($2) <= 10 && $2 + 0 <= 2147483647) { bad = 1 } END { exit !bad }'; then
    log "layer: ERROR - CRAFTSUITE_STARTUP_TIMEOUTS takes entries such as lightcraft=180000 (milliseconds, at most 2147483647), separated by spaces"
    return 1
  fi
  bundle=craftsuite-layer-hosting-$LAYER_VERSION
  dir=$LAYERS/$bundle
  if [ ! -f "$dir/hosting/inject-translator.sh" ] ||
     [ "$(cat "$LAYERS/.$bundle.verified" 2>/dev/null)" != "$LAYER_REPO $LAYER_SHA256" ]; then
    url=https://github.com/$LAYER_REPO/releases/download/v$LAYER_VERSION
    mkdir -p "$LAYERS"
    t=$(mktemp -d "$LAYERS/.tmp.XXXXXX") || { log "layer: ERROR - no working folder"; return 1; }
    if ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 300 -o "$t/$bundle.tar.gz" "$url/$bundle.tar.gz" ||
       ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 60 -o "$t/SHA256SUMS" "$url/SHA256SUMS"; then
      rm -rf "$t"
      log "layer: ERROR - download of $bundle failed"
      return 1
    fi
    is=$(sha256sum "$t/$bundle.tar.gz" | cut -d' ' -f1)
    listed=$(awk -v n="$bundle.tar.gz" '$2 == n || $2 == "*" n { print $1 }' "$t/SHA256SUMS" | sort -u)
    if [ "$is" != "$LAYER_SHA256" ] || [ "$is" != "$listed" ]; then
      rm -rf "$t"
      log "layer: ERROR - checksum of $bundle.tar.gz does not match CRAFTSUITE_LAYER_SHA256 and SHA256SUMS"
      return 1
    fi
    mkdir "$t/x"
    if ! tar -tzf "$t/$bundle.tar.gz" > "$t/names" ||
       ! awk -v p="$bundle/" 'index($0, p) != 1 || /(^|\/)\.\.(\/|$)/ { bad = 1 } END { exit bad }' "$t/names" ||
       ! tar -xzf "$t/$bundle.tar.gz" -C "$t/x" ||
       [ "$(ls -A "$t/x")" != "$bundle" ] ||
       [ -n "$(find "$t/x" ! -type f ! -type d | head -n 1)" ] ||
       [ ! -f "$t/x/$bundle/hosting/inject-translator.sh" ]; then
      rm -rf "$t"
      log "layer: ERROR - unexpected content in $bundle.tar.gz"
      return 1
    fi
    chmod -R u+rwX,a+rX,go-w "$t/x/$bundle"
    # A release that layer_auto took must speak the protocol of the layer in use: the Nextcloud app
    # talks to the translator with it, and it changes only together with that app.
    if [ -n "$LAYER_NEW" ] && [ -n "$INUSE_V" ]; then
      pn=$(protocol_of "$t/x/$bundle")
      po=$(protocol_of "$LAYERS/craftsuite-layer-hosting-$INUSE_V")
      if [ -z "$pn" ] || [ "$pn" != "$po" ]; then
        rm -rf "$t"
        log "layer: ERROR - $LAYER_VERSION speaks translator protocol ${pn:-?}, layer $INUSE_V in use ${po:-?}: the Nextcloud app has to move with it, so set CRAFTSUITE_LAYER_VERSION=$LAYER_VERSION and its checksum when Nextcloud has its app (operations.md, Upgrading nextcloud-craftsuite-layer)"
        return 1
      fi
    fi
    rm -rf "$dir" "$LAYERS/.$bundle.verified"
    if [ -e "$dir" ] || ! mv -T "$t/x/$bundle" "$dir" ||
       ! echo "$LAYER_REPO $LAYER_SHA256" > "$LAYERS/.$bundle.verified"; then
      rm -rf "$t"
      log "layer: ERROR - could not store $bundle"
      return 1
    fi
    rm -rf "$t"
    for d in "$LAYERS"/craftsuite-layer-hosting-*; do
      [ "$d" = "$dir" ] || rm -rf "$d" "$LAYERS/.${d##*/}.verified"
    done
    log "layer: $LAYER_VERSION downloaded and verified"
  fi
  INJ=$dir/hosting/inject-translator.sh
}

# The protocol version the translator of the bundle in folder $1 speaks (PROTOCOL_VERSION in its
# core.js), or nothing.
protocol_of() {
  sed -n 's/^[[:space:]]*const PROTOCOL_VERSION = \([0-9][0-9]*\);.*$/\1/p' "$1/translators/core.js" 2>/dev/null | head -n 1
}

# CRAFTSUITE_LAYER_VERSION=auto, without the network (--status, --rollback) and as the start of
# layer_auto: the layer in use is the verified bundle in layer/ (the highest, should there be more),
# INUSE_V and INUSE_SHA; they become LAYER_VERSION and LAYER_SHA256.
layer_in_use() {
  INUSE_V='' INUSE_SHA=''
  for f in "$LAYERS"/.craftsuite-layer-hosting-*.verified; do
    [ -f "$f" ] || continue
    v=${f##*/.craftsuite-layer-hosting-}
    v=${v%.verified}
    printf '%s' "$v" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || continue
    read -r r s < "$f" || continue
    [ "$r" = "$LAYER_REPO" ] && [ -f "$LAYERS/craftsuite-layer-hosting-$v/hosting/inject-translator.sh" ] || continue
    if [ -z "$INUSE_V" ] || below "$INUSE_V" "$v"; then INUSE_V=$v INUSE_SHA=$s; fi
  done
  LAYER_VERSION=$INUSE_V LAYER_SHA256=$INUSE_SHA
}

# CRAFTSUITE_LAYER_VERSION=auto: the newest release of the layer (one API request) replaces the
# layer in use when it is higher, GitHub has a SHA-256 of its hosting bundle (layer_ready checks
# the download against it and against the release's SHA256SUMS), and, with the canary on, its
# newest finished canary run did not fail for every app: a run that failed for single apps tested
# the translators and found those apps' new releases at fault (rules 2 and 3 judge them). It must
# also speak the protocol of the layer in use (layer_ready). Then LAYER_NEW is set, and
# LAYER_VERSION and LAYER_SHA256 name the release. Never goes back to a lower one. Returns 1 on an
# error; a release that waits for its canary run is no error.
layer_auto() {
  layer_in_use
  j=$(gh_get "$API/$LAYER_REPO/releases?per_page=20") || j=
  # shellcheck disable=SC2015,SC2016 # either fails: the error below; jq variables, not the shell's
  [ -n "$j" ] && cand=$(printf '%s' "$j" | jq -r 'def sv: split(".") | map(tonumber);
      if type != "array" then error("not a list") else . end
      | [ .[] | select(type == "object" and .draft == false and .prerelease == false
          and ((.tag_name // "") | tostring | test("\\Av[0-9]+\\.[0-9]+\\.[0-9]+\\z")))
        | (.tag_name | ltrimstr("v")) as $v
        | select(any(.assets[]?; .name? == "SHA256SUMS"))
        | ([ .assets[]? | select(.name? == "craftsuite-layer-hosting-\($v).tar.gz") ] | first) as $a
        | select($a != null)
        | {v: $v, published: ((.published_at // "") | tostring | fromdateiso8601? // "-"),
           sha: (($a.digest // "") | tostring | if test("\\Asha256:[0-9a-f]{64}\\z") then .[7:] else "-" end)} ]
      | max_by(.v | sv) // empty | "\(.v) \(.sha) \(.published)"') || {
    log "layer: ERROR - cannot read the releases of $LAYER_REPO (CRAFTSUITE_LAYER_VERSION=auto)${INUSE_V:+, layer $INUSE_V stays in use}"
    return 1
  }
  if [ -z "$cand" ]; then
    [ -n "$INUSE_V" ] && return 0
    log "layer: ERROR - $LAYER_REPO has no release with a hosting bundle (CRAFTSUITE_LAYER_VERSION=auto)"
    return 1
  fi
  cv=${cand%% *} cand=${cand#* }
  csha=${cand%% *} cpub=${cand#* }
  if [ -n "$INUSE_V" ] && ! below "$INUSE_V" "$cv"; then
    return 0
  fi
  if [ "$csha" = - ]; then
    log "layer: ERROR - GitHub has no SHA-256 of the hosting bundle of layer $cv: ${INUSE_V:-no layer} stays in use (CRAFTSUITE_LAYER_VERSION=auto)"
    return 1
  fi
  if [ "$CANARY" != off ]; then
    # Without the canary's data, canary_check reports the error; the release waits for the next run.
    canary_fetch || return 0
    newest=$(canary_judge "$cv" "$(date +%s)" '[]' | jq -r '.newest') || return 0
    case $newest in
      '')
        log "layer: $cv is out, it waits for a finished canary run of it; ${INUSE_V:-no layer} stays in use (CRAFTSUITE_LAYER_VERSION=auto)"
        return 0
        ;;
      *"failed for every app"*)
        log "layer: $cv is out, but its newest canary run failed for every app: it waits for one that does not; ${INUSE_V:-no layer} stays in use (CRAFTSUITE_LAYER_VERSION=auto)"
        return 0
        ;;
    esac
  fi
  case $cpub in *[!0-9]* | '') cpub='?' ;; *) cpub=$(date -d "@$cpub" '+%F %T') ;; esac
  log "layer: $cv is out (published $cpub), it replaces ${INUSE_V:-no layer} (CRAFTSUITE_LAYER_VERSION=auto)"
  LAYER_VERSION=$cv LAYER_SHA256=$csha LAYER_NEW=1
}

# The startup timeout of app $1, as an option for inject-translator.sh in TIMEOUT (empty: the
# translator's default): its entry in CRAFTSUITE_STARTUP_TIMEOUTS ("lightcraft=180000 ..."), else
# the startupTimeout the app list recommends. The injector writes it into its block, so every run
# passes it, --check included. The injector of layers before 0.2.0 has no such option and gets
# none.
timeout_of() {
  TIMEOUT=
  grep -q -e '--startup-timeout' "$INJ" 2>/dev/null || return 0
  ms=$(mf "$1" 3)
  for t in $STARTUP_TIMEOUTS; do
    case $t in "$1="*) ms=${t#*=} ;; esac
  done
  [ -z "$ms" ] || TIMEOUT=--startup-timeout=$ms
}

# Removes the translator from the web build in $2 (app $1), if it has one.
remove_translator() {
  [ -n "$INJ" ] && grep -q 'craftsuite-layer/core\.js' "$2/index.html" 2>/dev/null || return 0
  sh "$INJ" -q --remove --app "$1" "$2" >/dev/null 2>&1
}

# Adds the translator to the web build in $3 (app $1, version $2), with the origins from
# CRAFTSUITE_ALLOWED_ORIGINS. Returns 1 if the build must not be switched to, and 2 for a version
# older than the app list's minVersion: the layer's adapter does not handle it, so it is served
# without the translator.
add_translator() {
  [ -n "$INJ" ] || return 0
  m=$(mf "$1" 2)
  if below "$2" "$m"; then
    remove_translator "$1" "$3"
    return 2
  fi
  timeout_of "$1"
  # shellcheck disable=SC2086 # TIMEOUT is empty or one word
  sh "$INJ" -c -q --app "$1" --app-version "$2" $TIMEOUT "$3" >/dev/null 2>&1 && return 0
  # shellcheck disable=SC2086
  sh "$INJ" -q --app "$1" --app-version "$2" $TIMEOUT "$3"
  rc=$?
  case $rc in
    0)
      find "$3/craftsuite-layer" -type f -name '*.js' -exec gzip -9 -k -f {} \;
      log "$1: Nextcloud integration added to $2"
      ;;
    6)
      sh "$INJ" -q --remove --app "$1" "$3" >/dev/null 2>&1
      log "$1: layer $LAYER_VERSION has no adapter for $1, $2 is served without the Nextcloud integration"
      ;;
    *) log "$1: ERROR - translator not added to $2 (inject-translator.sh exit code $rc)"; return 1 ;;
  esac
  return 0
}

# GET $1 from the GitHub API and print it.
gh_get() {
  curl -fsS --retry 3 --connect-timeout 20 --max-time 60 -A craft-update -H 'Accept: application/vnd.github+json' "$1"
}

# The layer version each canary run tested, for the runs in $1 (reduced, see canary_check): the
# LAYER_VERSION in translators/core.js at the run's commit, the translators the canary tests. Read
# from raw.githubusercontent.com (no API request) and kept in state/canary-layers, one line
# "<commit> <version>" per commit ("-" for one without such a file); a commit never changes.
# Prints them as a JSON object; returns 1 if one cannot be read.
canary_layers() {
  cache=$STATE/canary-layers
  shas=$(printf '%s' "$1" | jq -r '[ .[].sha | select(test("\\A[0-9a-f]{40}\\z")) ] | unique | .[]') || return 1
  lines=
  for s in $shas; do
    ver=$(awk -v s="$s" '$1 == s { print $2; exit }' "$cache" 2>/dev/null)
    if [ -z "$ver" ]; then
      f=$(mktemp "$STATE/.core.XXXXXX") || return 1
      code=$(curl -sS --retry 2 --connect-timeout 20 --max-time 60 --max-filesize 4194304 -A craft-update \
        -o "$f" -w '%{http_code}' "$RAW/$LAYER_REPO/$s/translators/core.js" 2>/dev/null) || code=000
      case $code in
        200)
          ver=$(sed -n "s/^.*const LAYER_VERSION = '\([0-9A-Za-z.+-]*\)'.*$/\1/p" "$f" | head -n 1)
          [ -n "$ver" ] || { rm -f "$f"; return 1; }
          ;;
        404) ver= ;;
        *) rm -f "$f"; return 1 ;;
      esac
      rm -f "$f"
      ver=${ver:--}
    fi
    lines="$lines$s $ver
"
  done
  printf '%s' "$lines" > "$cache.new" && mv -f "$cache.new" "$cache"
  printf '%s' "$lines" | jq -Rnc '[ inputs | split(" ") | select(length == 2) | {(.[0]): .[1]} ] | add // {}'
}

# jq definitions for the release choice, on $runs (the counted runs, each with F, the apps it failed
# for, "*" for all, and T, the versions its report says it tested; see canary_check) and $app.
# shellcheck disable=SC2016 # jq variables, not the shell's
CANARY_JQ='def sv: split(".") | map(tonumber);
  def passed($r): any($r.F[]; . == "*" or . == $app) | not;'

# Reads the layer's canary: its runs on main, the layer version each one tested, its issues
# labelled canary and the reports in them. A run of canary.yml fetches the newest release of each
# app and tests the translators of the layer's main branch against it; a failing run opens an issue
# labelled canary (or comments on the open one) and gives it a label canary:<app> per app whose
# tests failed; the next passing run comments and closes it. Every report (the issue's text, each
# comment) ends with a line `canary-result {...}` naming the run, its attempt, the apps that failed
# and the versions it tested (the layer's docs/hosting.md, Updates, step 4).
#
# A run counts only if it tested the pinned layer release: the translators on main change only
# together with a layer release, and core.js at the run's commit names it (also on a release
# commit before its tag). Runs of older or newer layer versions tested other translators. Of the
# runs, only those that ended with success or failure count, and re-runs that ended cancelled; a
# first attempt that was cancelled (a timeout, for example) tested nothing. A run that is queued
# or running (also a re-run of an older one) counts as pending: its result is not known yet.
#
# RUNS gets the counted runs, oldest first, in seconds: start (the run's creation: every attempt
# and every job of a re-run started after it), end, the check time at (a minute after the end,
# but not after the next run's start), F (the apps it failed for, "*" for all) and T (the versions
# its own report says it tested, if it has one). A failed run failed for the apps its own report
# names, or for every app without such a report (or when it names none). A passed run failed for
# the apps an earlier attempt's report names; if a canary issue was open at its check time (for a
# re-run: at any time since its creation) and no report names an app, for every app. Only texts
# the workflow wrote (github-actions[bot]) count: anybody may comment on a public issue.
#
# An open canary issue holds the apps of its newest report (the highest run, then attempt) and of
# its labels canary:<app>, which the workflow keeps to the apps of its latest failing run; with
# neither, all apps. An app only an older report in it names is not held by the issue: a later run
# passed it, and rules 2 and 3 judge the runs of the pinned layer for it.
#
# state/canary-since keeps one line "<layer version> <time>" per version that came into use;
# removing the file confirms that earlier failures do not concern the layer. A failure for an app
# is a counted run since then that failed for it. After a failure a later passing run does not
# show that the pinned layer handles the app's new releases: they wait until another layer version
# is in use or the failure is confirmed, and a failure once found counts until then
# (state/canary-failed: the issue, the version and time it belongs to, the apps). Sets RUNS,
# HORIZON (the oldest listed run when the list is full), OPEN_APPS and OPEN_URL (rule 1),
# FAILED_APPS and FAILED_URL (rule 3), STALE. Returns 1 if a part could not be read (CANARY_PART
# says which).
# The network part of canary_check, read once per run (CRAFTSUITE_LAYER_VERSION=auto judges a newer
# layer release with it too): the runs (CRUNS; CHORIZON, the oldest listed run when the list is
# full), the layer version of each run's commit (CLAYERS), the canary issues (CISSUES) and the
# reports in them (CREPORTS, kept in state/canary-reports). Returns 1 if a part could not be read
# (CANARY_PART says which).
canary_fetch() {
  [ -z "$CANARY_FETCHED" ] || return 0
  # Each answer is reduced on the way in: the full ones are too large for jq's arguments.
  CANARY_PART=runs
  j=$(gh_get "$API/$LAYER_REPO/actions/workflows/canary.yml/runs?branch=main&exclude_pull_requests=true&per_page=100") || return 1
  # shellcheck disable=SC2016 # jq variables, not the shell's
  runs=$(printf '%s' "$j" | jq -c --arg repo "$LAYER_REPO" 'if (.workflow_runs | type) == "array" then
      [ .workflow_runs[] | select(.head_branch == "main" and (.event == "schedule" or .event == "workflow_dispatch")
          and ((.head_repository.full_name? // $repo) | ascii_downcase) == ($repo | ascii_downcase)
          and (.created_at | type) == "string" and (.updated_at | type) == "string" and (.id | type) == "number")
        | {id, attempt: (.run_attempt // 1), sha: ((.head_sha // "") | tostring), start: (.created_at | fromdateiso8601),
           end: (.updated_at | fromdateiso8601), status: ((.status // "") | tostring), conclusion: ((.conclusion // "") | tostring)} ]
    else error("not a list") end') && [ -n "$runs" ] || return 1
  page=$(printf '%s' "$j" | jq -r '[ .workflow_runs[] | .created_at | strings ] | "\(length) \(min // "-")"') || return 1
  CHORIZON=null
  if [ "${page%% *}" -ge 100 ]; then
    CHORIZON=$(printf '%s' "${page#* }" | jq -R 'fromdateiso8601? // null')
  fi
  CANARY_PART="translator versions"
  layers=$(canary_layers "$runs") && [ -n "$layers" ] || return 1
  CANARY_PART=issues
  j=$(gh_get "$API/$LAYER_REPO/issues?labels=canary&state=all&per_page=100") || return 1
  # The reports of the runs, from the texts the workflow wrote: the issues' own and their comments.
  # Each report is a line of its own; a failed list with anything but app ids stands for all apps.
  # shellcheck disable=SC2016 # jq variables, not the shell's
  REPORT_JQ='def bot: (.user.login? == "github-actions[bot]") and (.user.type? == "Bot");
    def reports: strings | split("\n")[] | rtrimstr("\r") | capture("^`canary-result (?<j>\\{.*\\})`$")? | .j
      | (try fromjson catch null) | select(type == "object" and (.run | type) == "number")
      | {run, attempt: (if (.attempt | type) == "number" then .attempt else 0 end),
         failed: (if (.failed | type) == "array" and all(.failed[]; type == "string" and test("^[a-z][a-z0-9]{0,31}$")) then .failed else ["*"] end),
         tested: (if (.tested | type) == "object" and all(.tested[]; type == "string") then .tested else null end)};'
  issues=$(printf '%s' "$j" | jq -c 'if type == "array" then [ .[] | select(.pull_request == null and (.created_at | type) == "string")
      | {number, state, html_url, created_at, closed_at,
         labels: [ .labels[]?.name? | strings | select(startswith("canary:")) | ltrimstr("canary:") | select(test("^[a-z][a-z0-9]{0,31}$")) ]} ]
    else error("not a list") end') && [ -n "$issues" ] || return 1
  reports=$(printf '%s' "$j" | jq -c "$REPORT_JQ"'[ .[] | select(.pull_request == null and bot) | .number as $n | .body | reports | . + {issue: $n} ]') &&
    [ -n "$reports" ] || return 1
  # Comments only for the runs that need a report beyond the issue's own text: failed runs and
  # re-runs, from the oldest of them on.
  from=$(printf '%s' "$runs" | jq -r '[ .[] | select(.conclusion == "failure" or .attempt > 1) | .start ] | min // empty | todate')
  if [ -n "$from" ] && [ "$issues" != '[]' ]; then
    CANARY_PART=comments
    j=$(gh_get "$API/$LAYER_REPO/issues/comments?sort=created&direction=desc&per_page=100&since=$from") || return 1
    nums=$(printf '%s' "$issues" | jq -c '[ .[].number ]')
    more=$(printf '%s' "$j" | jq -c --argjson nums "$nums" "$REPORT_JQ"'if type == "array" then
        [ .[] | select(bot) | ((.issue_url // "") | capture("/issues/(?<n>[0-9]+)$")? | .n | tonumber) as $n
          | select(any($nums[]; . == $n)) | .body | reports | . + {issue: $n} ]
      else error("not a list") end') && [ -n "$more" ] || return 1
    reports=$(printf '%s\n%s' "$reports" "$more" | jq -sc 'add')
  fi
  # A report seen once is kept (state/canary-reports) while its run is listed: a later page of 100
  # comments may no longer have it.
  # shellcheck disable=SC2016 # jq variables, not the shell's
  kept=$(jq -cn '[ inputs ] | if length == 1 and (.[0] | type) == "array" then .[0]
      | map(select(type == "object" and (.run | type) == "number" and (.attempt | type) == "number"
          and (.issue | type) == "number" and (.failed | type) == "array" and all(.failed[]; type == "string")))
    else [] end' "$STATE/canary-reports" 2>/dev/null) && [ -n "$kept" ] || kept='[]'
  reports=$(printf '{"new":%s,"kept":%s,"runs":%s}' "$reports" "$kept" "$runs" | jq -c '[ .runs[].id ] as $ids
      | (.new + .kept) | unique_by([.run, .attempt, .issue]) | map(select(.run as $r | any($ids[]; . == $r)))') || return 1
  printf '%s\n' "$reports" > "$STATE/canary-reports.new" && mv -f "$STATE/canary-reports.new" "$STATE/canary-reports"
  CRUNS=$runs CLAYERS=$layers CISSUES=$issues CREPORTS=$reports CANARY_FETCHED=1
}

# The verdict of the fetched canary for layer version $1, in use since $2 (seconds), with $3 the
# apps of a failure found before (a JSON list), as one JSON object (see canary_check).
canary_judge() {
  # shellcheck disable=SC2016 # jq variables, not the shell's
  printf '{"runs":%s,"layers":%s,"issues":%s,"reports":%s,"stored":%s}' "$CRUNS" "$CLAYERS" "$CISSUES" "$CREPORTS" "$3" |
    jq -c --argjson since "$2" --arg lv "$1" --arg repo "$LAYER_REPO" '
    .runs as $runs | .layers as $layers | .issues as $issues | .reports as $reports | .stored as $stored
    | def sv: split(".") | map(tonumber);
      def xyz: type == "string" and test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z");
      def t: fromdateiso8601;
      def apps: map(select(type == "string" and (. == "*" or test("\\A[a-z][a-z0-9]{0,31}\\z")))) | unique
        | if any(.[]; . == "*") then ["*"] else . end;
      def open_during($from; $to): any($issues[]; (.created_at | t) <= $to and (.closed_at == null or (.closed_at | t) > $from));
    ($runs | map(. + {layer: ($layers[.sha] // "-"), pending: (.status != "completed"), rerun: (.attempt > 1)})) as $rs
    | ([ $rs[] | select((.pending | not) and (.conclusion == "success" or .conclusion == "failure")) ] | sort_by(.start)
        | . as $d | [ range(length) as $i | $d[$i]
          + {at: ([ $d[$i].end, ([ $d[$i].end + 60, ($d[$i + 1].start // ($d[$i].end + 60)) ] | min) ] | max)} ]) as $done
    # A re-run that ended otherwise (cancelled, timed out, ...) counts, and so does a first attempt
    # that ended so with a report of its own; any other first attempt tested nothing.
    | ([ $rs[] | . as $x | select(($x.pending | not) and $x.conclusion != "success" and $x.conclusion != "failure"
        and ($x.rerun or any($reports[]; .run == $x.id and .attempt == $x.attempt))) | . + {at: .end} ]) as $cancelled
    # F: the apps the run failed for. A re-run with an issue open during it and an earlier attempt
    # without a known report may have failed for any app.
    | ([ $done[], $cancelled[] ] | map(. as $x | [ $reports[] | select(.run == $x.id) ] as $reps
        | ([ $reps[].failed[] ] | apps) as $u
        | ([ $reps[] | select(.attempt == $x.attempt) ] | last) as $own
        | open_during(if $x.rerun then $x.start else $x.at end; $x.at) as $wasopen
        | ($x.rerun and $wasopen and (([ range(1; $x.attempt) ] - [ $reps[].attempt ]) | length) > 0) as $unexplained
        | . + {F: (if $unexplained then ["*"]
                   elif $x.conclusion == "failure" then (if $own != null and ($u | length) > 0 then $u else ["*"] end)
                   elif ($u | length) > 0 then $u
                   elif $x.conclusion != "success" then ["*"]
                   elif ($reps | length) > 0 or ($wasopen | not) then []
                   else ["*"] end),
               T: (if ($own.tested | type) == "object" and ($own.tested | length) > 0 then $own.tested else null end)})) as $judged
    | ([ $judged[], ($rs[] | select(.pending) | . + {F: [], T: null}) ] | sort_by(.start)) as $all
    | [ $all[] | select(.layer == $lv) ] as $counted
    | [ $counted[] | select(.pending | not) ] as $finished
    | [ $finished[] | select(.start > $since and (.F | length) > 0) ] as $failruns
    | ([ ($failruns[] | .F[]), $stored[] ] | apps) as $failed
    | ([ $failruns[] as $x | $issues[] | select((.created_at | t) <= $x.at and (.closed_at == null or (.closed_at | t) >= $x.end)) ]
        | sort_by(.created_at) | last | .html_url? // null) as $furl
    | [ $issues[] | select(.state == "open") ] as $open
    | ($judged | sort_by(.start) | [ .[] | select((.layer | xyz) and ($lv | xyz) and ((.layer | sv) > ($lv | sv))) ]) as $newer
    | {runs: $counted,
       failed: ($failed | join(" ")),
       failed_url: ($furl // (if ($failruns | length) > 0 then "https://github.com/\($repo)/actions/runs/\($failruns | last | .id)" else null end) // ""),
       open: ([ $open[] | . as $i | ([ $reports[] | select(.issue == $i.number) ] | max_by([.run, .attempt])) as $latest
                | [ ($latest.failed[]?), $i.labels[] ]
                | apps | if length == 0 then ["*"] else . end | .[] ] | apps | join(" ")),
       open_url: ($open | sort_by(.created_at) | last | .html_url? // ""),
       newest: ($finished | last | if . == null then "" else "\(.start) \(.conclusion)" + (if .rerun then ", re-run" else "" end)
         + (if .F == ["*"] then ", failed for every app" elif (.F | length) > 0 then ", failed for \(.F | join(" "))" else "" end) end),
       any: (($judged | length) > 0),
       older: any($judged[]; (.layer | xyz) and ($lv | xyz) and ((.layer | sv) < ($lv | sv))),
       newer: (if ($newer | length) == 0 then "" else "\($newer | map(.layer) | max_by(sv)) \($newer | first | .start)" end)}'
}

canary_check() {
  since=$(awk -v v="$LAYER_VERSION" '$1 == v && $2 ~ /^[0-9]+$/ { s = $2 } END { print s }' "$STATE/canary-since" 2>/dev/null)
  if [ -z "$since" ]; then
    since=$(date +%s)
    echo "$LAYER_VERSION $since" >> "$STATE/canary-since"
    rm -f "$STATE/canary-failed"
    log "layer: canary failures count from now on (layer $LAYER_VERSION)"
  fi
  stored=
  if [ "$(sed -n 2p "$STATE/canary-failed" 2>/dev/null)" = "$LAYER_VERSION $since" ]; then
    stored=$(sed -n 3p "$STATE/canary-failed")
    [ -n "$stored" ] || stored='*'
  fi
  canary_fetch || return 1
  HORIZON=$CHORIZON
  CANARY_PART=runs
  # shellcheck disable=SC2016 # jq variables, not the shell's
  stored=$(printf '%s' "$stored" | jq -Rsc 'split(" ") | map(select(length > 0))')
  c=$(canary_judge "$LAYER_VERSION" "$since" "$stored") || return 1
  RUNS=$(printf '%s' "$c" | jq -c '.runs')
  [ "$(printf '%s' "$c" | jq -r '.older')" != true ] || HORIZON=null
  FAILED_APPS=$(printf '%s' "$c" | jq -r '.failed')
  FAILED_URL=$(printf '%s' "$c" | jq -r '.failed_url')
  [ -n "$FAILED_URL" ] || FAILED_URL=$(head -n 1 "$STATE/canary-failed" 2>/dev/null)
  OPEN_APPS=$(printf '%s' "$c" | jq -r '.open')
  OPEN_URL=$(printf '%s' "$c" | jq -r '.open_url')
  newest=$(printf '%s' "$c" | jq -r '.newest')
  newer=$(printf '%s' "$c" | jq -r '.newer')
  NEWER=
  if [ -n "$newer" ]; then
    NEWER=${newer%% *}
    log "layer: canary runs since $(date -d "@${newer#* }" '+%F %T') test a newer layer version than $LAYER_VERSION (the newest: $NEWER): releases that came out since wait until a newer layer version is in use (how-it-works.md, The canary)"
  fi
  if [ "$(printf '%s' "$c" | jq -r '.any')" != true ]; then
    STALE=none
  elif [ -n "$newest" ]; then
    if [ $(( $(date +%s) - ${newest%% *} )) -gt "$CANARY_STALE" ]; then
      STALE="the newest canary run of layer $LAYER_VERSION started $(date -d "@${newest%% *}" '+%F %T'), more than three days ago"
    else
      log "layer: newest canary run of layer $LAYER_VERSION started $(date -d "@${newest%% *}" '+%F %T') (${newest#* })"
    fi
  elif [ $(( $(date +%s) - since )) -gt "$CANARY_STALE" ]; then
    STALE="no canary run has tested layer $LAYER_VERSION since it came into use $(date -d "@$since" '+%F %T'), more than three days ago"
  else
    log "layer: no canary run has tested layer $LAYER_VERSION yet; new releases wait for one"
  fi
}

# The names of the apps in $1 as "A, B and C", with $2 for "and".
names_of() {
  out='' n=0 i=0
  for a in $1; do n=$((n + 1)); done
  for a in $1; do
    i=$((i + 1))
    app_info "$a"
    if [ "$i" -eq 1 ]; then out=$name
    elif [ "$i" -eq "$n" ]; then out="$out $2 $name"
    else out="$out, $name"
    fi
  done
  printf '%s' "$out"
}

# The canary hold of the layer version in use, from state/canary-failed: HURL and HAPPS (the
# served apps it holds, "*" for all). Returns 1 without one.
hold_info() {
  [ -n "$LAYER_VERSION" ] && [ "$CANARY" != off ] && [ -s "$STATE/canary-failed" ] || return 1
  case $(sed -n 2p "$STATE/canary-failed" 2>/dev/null) in "$LAYER_VERSION "*) ;; *) return 1 ;; esac
  HURL=$(head -n 1 "$STATE/canary-failed" 2>/dev/null)
  h=$(sed -n 3p "$STATE/canary-failed" 2>/dev/null)
  HAPPS=$(served_of "${h:-*}")
  [ -n "$HAPPS" ]
}

# The apps of $1 ("*" for all) that are in the app list.
served_of() {
  case " $1 " in *" * "*) echo "*"; return ;; esac
  so=
  for a in $1; do
    case " $APPS " in *" $a "*) so="${so:+$so }$a" ;; esac
  done
  echo "$so"
}

# Why new releases of app $1 wait, or nothing: a hold for all apps, a canary failure for the app
# since the layer came into use (rule 3), an open canary issue that names it (rule 1).
hold_of() {
  if [ -n "$HOLD" ]; then echo "$HOLD"; return; fi
  case " $FAILED_APPS " in *" * "* | *" $1 "*) echo "canary failure"; return ;; esac
  case " $OPEN_APPS " in *" * "* | *" $1 "*) echo "open canary issue" ;; esac
}

# shellcheck disable=SC1111 # typographic quotes in the texts of the start page
start_page() {
  if [ "$LANGUAGE" = de ]; then
    when=$(date -r "$STATE/status" '+%d.%m.%Y um %H:%M' 2>/dev/null) || when="?"
    tagline="Büro, Grafik, Foto, Video, Audio und PDF – direkt im Browser"
    open="Öffnen"
    err="Die letzte Update-Prüfung hatte Fehler. Die Apps laufen in ihrer bisherigen Version weiter, Einzelheiten stehen im Log von craft-update."
    none="Noch ist keine App installiert; warum, steht im Log von craft-update."
    held="Neue App-Versionen werden zurückgehalten, weil der Canary-Test von nextcloud-craftsuite-layer fehlgeschlagen ist:"
    held_some="Neue Versionen von @ werden zurückgehalten, weil der Canary-Test von nextcloud-craftsuite-layer bei ihnen fehlgeschlagen ist:"
    and=und
    tips="So landet die Datei wieder in Nextcloud"
    intro="Speichern ist immer ein Download. Im Speichern-Dialog die Originaldatei im synchronisierten Ordner wählen und ersetzen; in Nextcloud bleibt die vorige Fassung unter „Versionen“."
    nc="Direkt aus Nextcloud: im Menü einer Datei „In … öffnen“ wählen. Speichern legt die Datei dann ohne Download in Nextcloud ab."
    firefox="Einstellungen → Allgemein → Dateien und Anwendungen → „Jedes Mal nachfragen, wo eine Datei gespeichert werden soll“. Unter „Anwendungen“ PDF, SVG, WebP und AVIF auf „Datei speichern“ stellen."
    chrome="Einstellungen → Downloads → „Vor dem Download nach dem Speicherort der einzelnen Dateien fragen“. Schlägt Chrome „Name (1).ext“ vor, das Original anklicken."
    edge="„Fragen, was mit jedem Download geschehen soll“, dann „Speichern unter“."
    ipad="Der Download landet in „Downloads“. Danach in der Dateien-App in den gewünschten Ordner verschieben."
    warn="Kein automatisches Speichern – vor dem Schließen des Tabs speichern."
    footer="Updates täglich um $(esc "${CRAFT_UPDATE_TIME:-07:00}") Uhr · zuletzt geprüft am $when Uhr"
  else
    when=$(date -r "$STATE/status" '+%Y-%m-%d %H:%M' 2>/dev/null) || when="?"
    tagline="Office, graphics, photo, video, audio and PDF – right in the browser"
    open="Open"
    err="The last update check had errors. The apps keep running in their current version; the log of craft-update has the details."
    none="No app is installed yet; the log of craft-update says why."
    held="New app versions are held back because the canary test of nextcloud-craftsuite-layer failed:"
    held_some="New versions of @ are held back because the canary test of nextcloud-craftsuite-layer failed for them:"
    and=and
    tips="Getting the file back into your folder"
    intro="Saving is always a download. In the save dialog, choose the original file in your synced folder and replace it; a synced cloud folder usually keeps the previous version."
    nc="Straight from Nextcloud: choose “Open in …” in a file's menu. Saving then stores the file in Nextcloud, without a download."
    firefox="Settings → General → Files and Applications → “Always ask you where to save files”. Under “Applications”, set PDF, SVG, WebP and AVIF to “Save File”."
    chrome="Settings → Downloads → “Ask where to save each file before downloading”. If Chrome suggests “name (1).ext”, click the original."
    edge="“Ask me what to do with each download”, then “Save as”."
    ipad="The download goes to “Downloads”. Move it to the folder you want in the Files app."
    warn="No autosave – save before you close the tab."
    footer="Updates daily at $(esc "${CRAFT_UPDATE_TIME:-07:00}") · last checked $when"
  fi
  link=
  if [ -n "${CRAFT_LINK_URL:-}" ]; then
    case $CRAFT_LINK_URL in
      https://* | http://*) link="<a class=\"nc\" href=\"$(esc "$CRAFT_LINK_URL")\">$(esc "${CRAFT_LINK_LABEL:-Nextcloud}") ↗</a>" ;;
    esac
  fi
  {
    printf '<!DOCTYPE html>\n<html lang="%s">\n' "$LANGUAGE"
    cat <<'HTML'
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>Craft</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='14' height='14' rx='4' fill='%2312a58a'/%3E%3Crect x='18' width='14' height='14' rx='4' fill='%232f7bf5'/%3E%3Crect y='18' width='14' height='14' rx='4' fill='%23e8573f'/%3E%3Crect x='18' y='18' width='14' height='14' rx='4' fill='%237bb51c'/%3E%3C/svg%3E">
<style>
:root{--bg:#f2f3f6;--fg:#15171c;--mut:#5d636e;--card:#fff;--line:rgba(20,24,32,.09);--sh:0 1px 2px rgba(16,24,40,.06),0 12px 32px -14px rgba(16,24,40,.22);--art:#fff;--mix:20%;--glow:.16;--c:#8a8f98}
@media (prefers-color-scheme:dark){:root{--bg:#0d0f13;--fg:#eceef2;--mut:#9ea5b0;--card:#171a20;--line:rgba(255,255,255,.08);--sh:0 1px 2px rgba(0,0,0,.5),0 16px 40px -16px rgba(0,0,0,.8);--art:#0d0f13;--mix:26%;--glow:.22}}
*{box-sizing:border-box}
html{background:var(--bg)}
body{margin:0;min-height:100vh;color:var(--fg);font:16px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,Ubuntu,Cantarell,"Noto Sans",sans-serif;-webkit-font-smoothing:antialiased;background:radial-gradient(48rem 30rem at 8% -8%,rgb(47 123 245/var(--glow)),transparent 70%),radial-gradient(44rem 28rem at 96% 0,rgb(232 87 63/var(--glow)),transparent 70%),radial-gradient(60rem 30rem at 50% 112%,rgb(18 165 138/var(--glow)),transparent 70%) fixed}
.wrap{max-width:1180px;margin:0 auto;padding:clamp(28px,6vw,72px) 16px 36px}
header{display:flex;align-items:center;justify-content:space-between;gap:16px 20px;flex-wrap:wrap;margin-bottom:clamp(24px,4vw,44px)}
.brand{display:flex;align-items:center;gap:16px;min-width:0}
.mark{width:48px;height:48px;flex:none}
h1{margin:0;font-size:clamp(2.1rem,4.8vw,3rem);line-height:1;font-weight:800;letter-spacing:-.035em}
header p{margin:6px 0 0;color:var(--mut);font-size:clamp(1rem,2vw,1.15rem)}
.nc{padding:9px 16px;border:1px solid var(--line);border-radius:99px;background:var(--card);box-shadow:var(--sh);color:inherit;font-weight:600;font-size:.9375rem;text-decoration:none;white-space:nowrap}
.nc:hover{border-color:color-mix(in srgb,#2f7bf5 45%,var(--line))}
.apps{list-style:none;margin:0;padding:0;display:grid;gap:18px}
HTML
    # One colour per app, from the app list (checked there: an id and #rrggbb).
    for a in $APPS; do
      app_info "$a"
      [ -z "$color" ] || printf '.%s{--c:%s}\n' "$a" "$color"
    done
    cat <<'HTML'
.app{display:flex;align-items:center;gap:16px;height:100%;padding:12px;border:1px solid var(--line);border-radius:22px;background:var(--card);box-shadow:var(--sh);color:inherit;text-decoration:none;-webkit-tap-highlight-color:transparent;transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}
.art{flex:none;display:grid;place-items:center;width:96px;height:96px;border-radius:16px;background:radial-gradient(circle at 50% 38%,color-mix(in srgb,var(--c) 34%,var(--art)),color-mix(in srgb,var(--c) var(--mix),var(--art)) 70%)}
.ico{display:block;width:72px;height:72px;border-radius:22%;filter:drop-shadow(0 10px 16px color-mix(in srgb,var(--c) 45%,transparent));transition:transform .25s cubic-bezier(.2,.8,.2,1.2)}
.ico rect{fill:color-mix(in srgb,var(--c) 18%,#0b0c0f);stroke:color-mix(in srgb,var(--c) 70%,transparent);stroke-width:1.5}
.ico text{fill:color-mix(in srgb,var(--c) 75%,#fff);font:700 27px system-ui,sans-serif;text-anchor:middle}
.body{display:flex;flex-direction:column;gap:2px;min-width:0;flex:1}
.top{display:flex;align-items:center;gap:10px}
.name{font-size:1.2rem;font-weight:750;letter-spacing:-.015em}
.ver{margin-left:auto;padding:1px 9px;border-radius:99px;background:color-mix(in srgb,var(--c) 13%,transparent);color:color-mix(in srgb,var(--c) 70%,var(--fg));font-size:.75rem;font-weight:600;font-variant-numeric:tabular-nums}
.desc{color:var(--mut);font-size:.9375rem;line-height:1.4}
.go{display:none;margin-top:auto;padding-top:14px;color:color-mix(in srgb,var(--c) 75%,var(--fg));font-weight:650}
.go i{display:inline-block;font-style:normal;transition:transform .2s ease}
@media (min-width:640px){
.apps{grid-template-columns:1fr 1fr}
.app{flex-direction:column;align-items:stretch;gap:0;padding:10px}
.art{width:auto;height:156px;border-radius:15px}
.ico{width:112px;height:112px}
.body{padding:16px 10px 10px}
.go{display:block}
}
@media (min-width:1060px){.apps{grid-template-columns:repeat(4,1fr)}}
@media (hover:hover){
.app:hover{transform:translateY(-4px);border-color:color-mix(in srgb,var(--c) 45%,var(--line));box-shadow:var(--sh),0 26px 50px -26px color-mix(in srgb,var(--c) 90%,transparent)}
.app:hover .ico{transform:scale(1.07) rotate(-2.5deg)}
.app:hover .go i{transform:translateX(5px)}
}
.app:active{transform:scale(.985)}
.app:focus-visible,.nc:focus-visible,.tips summary:focus-visible{outline:3px solid color-mix(in srgb,var(--c) 80%,var(--fg));outline-offset:3px}
.tips{margin-top:26px;border:1px solid var(--line);border-radius:22px;background:var(--card);box-shadow:var(--sh)}
.tips summary{display:flex;align-items:center;gap:12px;padding:16px 20px;border-radius:22px;font-weight:650;cursor:pointer;list-style:none}
.tips summary::-webkit-details-marker{display:none}
.tips summary svg{flex:none;width:22px;height:22px;fill:none;stroke:var(--mut);stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.tips summary::after{content:"";margin-left:auto;width:9px;height:9px;border:solid var(--mut);border-width:0 2px 2px 0;transform:translateY(-2px) rotate(45deg);transition:transform .2s ease}
.tips[open] summary::after{transform:translateY(2px) rotate(-135deg)}
.tb{padding:0 20px 20px;color:var(--mut)}
.tb p{margin:0 0 14px}
.tb dl{display:grid;gap:2px 24px;margin:0}
.tb dt{color:var(--fg);font-weight:650}
.tb dd{margin:0 0 10px}
@media (min-width:720px){.tb dl{grid-template-columns:max-content 1fr;row-gap:10px}.tb dd{margin:0}}
.warn{margin:16px 0 0;padding:10px 14px;border-left:3px solid #f0a020;border-radius:10px;background:rgb(240 160 32/.13);color:var(--fg)}
.err,.held{margin:0 0 18px;padding:12px 16px;border-left:3px solid #e8573f;border-radius:12px;background:rgb(232 87 63/.12)}
.held{border-color:#f0a020;background:rgb(240 160 32/.13)}
footer{margin-top:30px;color:var(--mut);font-size:.8125rem;text-align:center}
@media (prefers-reduced-motion:reduce){*{transition:none!important}.app:hover,.app:active{transform:none}}
</style>
</head>
<body>
<div class="wrap">
<header>
<div class="brand"><svg class="mark" viewBox="0 0 32 32" aria-hidden="true"><rect width="14" height="14" rx="4" fill="#12a58a"/><rect x="18" width="14" height="14" rx="4" fill="#2f7bf5"/><rect y="18" width="14" height="14" rx="4" fill="#e8573f"/><rect x="18" y="18" width="14" height="14" rx="4" fill="#7bb51c"/></svg>
HTML
    printf '<div><h1>Craft</h1><p>%s</p></div></div>\n%s\n</header>\n<main>\n' "$tagline" "$link"
    any=
    for a in $APPS; do any=$any$(version_of "$a"); done
    if [ -z "$any" ] && { [ -n "$APPS" ] || [ -z "$(installed_apps)" ]; }; then
      printf '<p class="err">%s</p>\n' "$none"
    elif grep -q '^ERROR' "$STATE/status" 2>/dev/null; then
      printf '<p class="err">%s</p>\n' "$err"
    fi
    # A hold for every app is an error (red), one for some apps a wait (orange).
    if [ -n "$INJ" ] && hold_info; then
      case $HAPPS in
        '*') htext=$held hclass=err ;;
        *) htext="${held_some%%@*}$(esc "$(names_of "$HAPPS" "$and")")${held_some#*@}" hclass=held ;;
      esac
      if [ -n "$HURL" ]; then
        printf '<p class="%s">%s <a href="%s">%s</a></p>\n' "$hclass" "$htext" "$(esc "$HURL")" "$(esc "$HURL")"
      else
        printf '<p class="%s">%s</p>\n' "$hclass" "${htext%:}."
      fi
    fi
    echo '<ul class="apps">'
    for a in $APPS; do
      v=$(version_of "$a")
      [ -n "$v" ] || continue
      app_info "$a"
      if [ -s "$WWW/$a/app-icon.png" ]; then
        ico="<img class=\"ico\" src=\"$a/app-icon.png\" alt=\"\">"
      else
        ico="<svg class=\"ico\" viewBox=\"0 0 64 64\" aria-hidden=\"true\"><rect x=\".75\" y=\".75\" width=\"62.5\" height=\"62.5\" rx=\"14\"/><text x=\"32\" y=\"41.5\">$(esc "$short")</text></svg>"
      fi
      printf '<li><a class="app %s" href="%s/"><span class="art">%s</span><span class="body"><span class="top"><span class="name">%s</span><span class="ver">%s</span></span><span class="desc">%s</span><span class="go">%s <i>→</i></span></span></a></li>\n' \
        "$a" "$a" "$ico" "$(esc "$name")" "$(esc "$v")" "$(esc "$text")" "$open"
    done
    echo '</ul>'
    printf '<details class="tips">\n<summary><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M4 20h16"/></svg>%s</summary>\n<div class="tb">\n' "$tips"
    [ -z "$INJ" ] || printf '<p>%s</p>\n' "$nc"
    printf '<p>%s</p>\n<dl>\n<dt>Firefox</dt>\n<dd>%s</dd>\n<dt>Chrome/Chromium</dt>\n<dd>%s</dd>\n<dt>Edge</dt>\n<dd>%s</dd>\n<dt>iPad</dt>\n<dd>%s</dd>\n</dl>\n' \
      "$intro" "$firefox" "$chrome" "$edge" "$ipad"
    printf '<p class="warn">%s</p>\n</div>\n</details>\n</main>\n' "$warn"
    printf '<footer>%s</footer>\n</div>\n</body>\n</html>\n' "$footer"
  } > "$WWW/.index.html.new" && mv -f "$WWW/.index.html.new" "$WWW/index.html"
}

update_app() {
  app=$1
  old=$(version_of "$app")
  repo=$(repo_of "$app")
  minver=$(mf "$app" 2)
  json=$(curl -fsS --retry 3 --connect-timeout 20 --max-time 120 -A craft-update \
    -H 'Accept: application/vnd.github+json' "$API/$repo/releases?per_page=30") || {
    log "$app: ERROR - cannot list the releases of $repo (GitHub not reachable, rate limit reached, or no such repository)"
    return 1
  }
  now=$(date +%s)
  blocked=
  [ -f "$STATE/$app.blocked" ] && blocked=$(tr -d ' \t\r\n' < "$STATE/$app.blocked")
  blocked=${blocked#v}
  case $blocked in
    '') ;;
    *[!0-9.]* | .* | *. | *..* | *.*.*.*) log "$app: ERROR - state/$app.blocked holds '$blocked', not a version such as 0.7.0"; return 1 ;;
    *.*.*) ;;
    *) log "$app: ERROR - state/$app.blocked holds '$blocked', not a version such as 0.7.0"; return 1 ;;
  esac
  canary=off
  [ -n "$INJ" ] && [ "$CANARY" != off ] && canary=on
  # An app that the app list of the pinned layer does not have, its canary does not test.
  if [ "$canary" = on ] && [ "$MANIFEST_STATE" = ok ] && ! in_manifest "$app"; then
    canary=off
    log "$app: not in the app list of layer $LAYER_VERSION, which does not test it: its releases are taken by age alone"
  fi
  hold=$(hold_of "$app")
  # Without the canary no release counts as tested; the hold keeps them all back, and the choice
  # without the canary only names the release that waits.
  case $hold in "canary "*" not readable") canary=off ;; esac
  # The newest release (by version) that is MIN_AGE old (counted from its last upload), not below
  # the app list's minVersion, newer than the installed and the blocked version, and has a web
  # build. With the canary check on, also: the first canary run of the pinned layer created after
  # its last upload has ended and tested it (no release of the app came out before that run ended,
  # it was the highest version out by then, and the run's own report names it if it has one), and
  # the run passed for the app. A release whose first such run did not pass, or did not test it,
  # is never taken: a later passing run does not make up for it. The app's next release that
  # passes its own first run is taken. When the list of runs is full, a release older than its
  # oldest run has no known first run and is not taken either.
  pick=$(printf '{"runs":%s,"releases":%s}' "$RUNS" "$json" | jq -r --arg app "$app" --argjson now "$now" --argjson minage "$MIN_AGE" \
      --arg old "$old" --arg blocked "$blocked" --arg minver "$minver" --arg canary "$canary" --arg lv "$LAYER_VERSION" \
      --argjson horizon "$HORIZON" "$CANARY_JQ"'
    .runs as $runs | .releases
    | [ .[] | select(.draft == false and .prerelease == false and .published_at != null) ] as $all
    | [ $all[] | .published_at | fromdateiso8601 ] as $times
    | [ $all[]
      | select(.tag_name | test("\\Av[0-9]+\\.[0-9]+\\.[0-9]+\\z"))
      | (.tag_name | ltrimstr("v")) as $v
      | (.published_at | fromdateiso8601) as $pub
      | select($old == "" or ($v | sv) > ($old | sv))
      | select($blocked == "" or ($v | sv) > ($blocked | sv))
      | select($minver == "" or ($v | sv) >= ($minver | sv))
      | (.assets | map(select(.name == ($app + "-web-" + $v + ".zip"))) | first) as $z
      | (.assets | map(select(.name == "SHA256SUMS.txt")) | first) as $s
      | select($z != null and $s != null)
      | ([.published_at, $z.updated_at, $s.updated_at] | map(select(. != null) | fromdateiso8601) | max) as $p
      | ([ $times[] | select(. > $pub) ] | min) as $next
      | def tested($x): ($next == null or $next > $x.end)
          and ([ $all[] | select((.published_at | fromdateiso8601) <= $x.end) | .tag_name | ltrimstr("v")
                 | select(test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z")) ] | max_by(sv)) == $v
          and ($x.T == null or ($x.T[$app] // null) == $v);
        ([ $runs[] | select(.start > $p) ] | first) as $r
      | [$v, $z.name, $z.browser_download_url, ($z.digest // "-"), $s.browser_download_url,
         (if $p > $now - $minage then "wait|it is younger than CRAFT_MIN_AGE_HOURS"
          elif $canary != "on" then "ok"
          elif $horizon != null and $p < $horizon then "never|its first canary run is no longer among the last 100"
          elif $r == null then "wait|no canary run of layer \($lv) after it yet"
          elif $r.pending then "wait|its first canary run of layer \($lv) has not ended yet"
          elif (tested($r) | not) then "never|its first canary run of layer \($lv) did not test it"
          elif (passed($r) | not) then "never|its first canary run of layer \($lv) failed for it"
          else "ok" end)] ]
    | ([ .[] | select(.[5] == "ok") ] | max_by(.[0] | sv)) as $ok
    | if $ok != null then $ok[0:5] | join("|")
      elif length > 0 then max_by(.[0] | sv) | "-|\(.[0])|\(.[5])"
      else empty end') || {
    log "$app: ERROR - unreadable answer from GitHub"
    return 1
  }
  case $pick in
    -\|*)
      why=${pick#-|}
      wv=${why%%|*}
      why=${why#*|}
      pick=
      ;;
    *) why='' wv='' ;;
  esac
  if [ -z "$pick" ]; then
    case $why in
      wait\|*) note=" ($wv: ${why#wait|})" ;;
      never\|*) note=" ($wv: ${why#never|}; the app's next release that passes its first run comes, or take $wv now: operations.md, Update now)" ;;
      *) note= ;;
    esac
    if [ -n "$old" ]; then
      fetch_icon "$app" "$old" "$REL/$app-$old" || log "$app: no icon for $old, the start page shows a letter tile"
      log "$app: $old stays, no newer release qualifies yet$note"
      return 0
    fi
    # shellcheck disable=SC2016 # jq variables, not the shell's
    some=$(printf '%s' "$json" | jq -r --arg app "$app" --arg minver "$minver" 'def sv: split(".") | map(tonumber);
      [ .[] | select(.draft == false and (.tag_name | test("\\Av[0-9]+\\.[0-9]+\\.[0-9]+\\z"))) | (.tag_name | ltrimstr("v")) as $v
        | select(any(.assets[]; .name == ($app + "-web-" + $v + ".zip")) and any(.assets[]; .name == "SHA256SUMS.txt"))
        | if $minver == "" or ($v | sv) >= ($minver | sv) then 1 else 0 end ] | "\(length) \(add // 0)"') || some="0 0"
    if [ "${some%% *}" -gt 0 ] && [ "${some#* }" -eq 0 ]; then
      log "$app: not installed yet, no release from $minver on yet (the oldest that layer $LAYER_VERSION handles, its app list)"
      return 0
    fi
    if [ "${some%% *}" -gt 0 ]; then
      case $why in
        never\|*) log "$app: not installed yet, no release qualifies yet$note" ;;
        *) log "$app: not installed yet, no release qualifies yet; a later run takes one$note" ;;
      esac
      return 0
    fi
    log "$app: ERROR - no release v<version> with $app-web-<version>.zip and SHA256SUMS.txt found"
    return 1
  fi
  IFS='|' read -r ver name url digest sums <<EOF
$pick
EOF
  case $ver in
    '' | *[!0-9A-Za-z.+-]*) log "$app: ERROR - unexpected version '$ver'"; return 1 ;;
  esac
  if [ -n "$hold" ]; then
    if [ -z "$old" ]; then
      log "$app: not installed yet, $ver waits ($hold)"
    else
      log "$app: $ver held back ($hold), $old stays"
    fi
    return 0
  fi
  base="https://github.com/$repo/releases/download/v$ver/"
  if [ "$url" != "$base$name" ] || [ "$sums" != "${base}SHA256SUMS.txt" ]; then
    log "$app: ERROR - unexpected download address for $ver"
    return 1
  fi
  case $digest in
    sha256:*) ;;
    *) log "$app: ERROR - GitHub gives no checksum for $name"; return 1 ;;
  esac
  mkdir -p "$REL"
  tmp=$(mktemp -d "$REL/.tmp-$app.XXXXXX") || { log "$app: ERROR - no working folder"; return 1; }
  if ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 900 -o "$tmp/$name" "$url" ||
     ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 120 -o "$tmp/SHA256SUMS.txt" "$sums"; then
    drop "$tmp"
    log "$app: ERROR - download of $ver failed"
    return 1
  fi
  is=$(sha256sum "$tmp/$name" | cut -d' ' -f1)
  should=$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1 }' "$tmp/SHA256SUMS.txt" | sort -u)
  if [ "${#should}" -ne 64 ] || [ "$is" != "$should" ] || [ "sha256:$is" != "$digest" ]; then
    drop "$tmp"
    log "$app: ERROR - checksum of $name does not match, nothing changed"
    return 1
  fi
  if ! unzip -Z1 "$tmp/$name" > "$tmp/names" 2>/dev/null ||
     ! awk -v p="$app-web-$ver/" 'index($0, p) != 1 || /(^|\/)\.\.(\/|$)/ { bad = 1 } END { exit bad }' "$tmp/names" ||
     unzip -Z "$tmp/$name" 2>/dev/null | grep -q '^l'; then
    drop "$tmp"
    log "$app: ERROR - $name has links or paths outside $app-web-$ver/, nothing changed"
    return 1
  fi
  mkdir "$tmp/x"
  if ! unzip -q "$tmp/$name" -d "$tmp/x"; then
    drop "$tmp"
    log "$app: ERROR - unpacking $name failed"
    return 1
  fi
  chmod -R u+rwX "$tmp/x"
  src=$tmp/x/$app-web-$ver
  if [ -n "$(find "$tmp/x" ! -type f ! -type d | head -n 1)" ] ||
     [ "$(ls -A "$tmp/x")" != "$app-web-$ver" ] ||
     [ ! -f "$src/index.html" ] ||
     [ -z "$(find "$src" -maxdepth 1 -type f \( -name '*.wasm' -o -name '*.wasm.bin' \) | head -n 1)" ]; then
    drop "$tmp"
    log "$app: ERROR - unexpected content in $name, nothing changed"
    return 1
  fi
  rm -f "$src/README.md" "$src/HOSTING.md" "$src/_headers" "$src/.htaccess"
  # The leftovers of a Cargo build next to the site (LightCraft's release ships build/, deps/,
  # .fingerprint/ and more): the page never loads them, so they are not served. Brotli copies
  # go too; the web server serves the .gz copies written below.
  if [ -d "$src/.fingerprint" ] || [ -f "$src/.cargo-lock" ]; then
    for d in build deps examples incremental .fingerprint; do drop "$src/$d"; done
    rm -f "$src"/.cargo-*lock
    log "$app: Cargo build leftovers removed from $ver"
  fi
  find "$src" -type f -name '*.br' -exec rm -f {} +
  fetch_icon "$app" "$ver" "$src" || log "$app: no icon for $ver, the start page shows a letter tile"
  if ! add_translator "$app" "$ver" "$src"; then
    drop "$tmp"
    log "$app: $ver not switched to, ${old:-nothing} stays"
    return 1
  fi
  find "$src" -type f \( -name '*.wasm' -o -name '*.js' -o -name '*.mjs' -o -name '*.html' -o -name '*.otf' \) -exec gzip -9 -k -f {} \;
  chmod -R a+rX "$src"
  dest=$REL/$app-$ver
  drop "$dest"
  if [ -e "$dest" ] || ! mv -T "$src" "$dest"; then
    drop "$tmp"
    log "$app: ERROR - storing $ver failed, ${old:-nothing} stays"
    return 1
  fi
  drop "$tmp"
  if ! switch_to "$app" "$ver"; then
    log "$app: ERROR - switching to $ver failed"
    return 1
  fi
  [ -n "$old" ] && echo "$old" > "$STATE/$app.previous"
  for d in "$REL/$app"-*; do
    [ -d "$d" ] || continue
    case ${d##*/} in
      "$app-$ver" | "$app-$old") ;;
      *) drop "$d" ;;
    esac
  done
  log "$app: ${old:-new} -> $ver"
}

rollback() {
  app=$1
  now=$(version_of "$app")
  prev=$(cat "$STATE/$app.previous" 2>/dev/null || true)
  if [ -z "$now" ] || [ -z "$prev" ] || [ ! -d "$REL/$app-$prev" ]; then
    log "$app: ERROR - no previous version to go back to"
    return 1
  fi
  layer_ready || log "$app: layer not available, $prev keeps the translator it has"
  [ -z "$INJ" ] || load_manifest "${INJ%/hosting/*}"
  add_translator "$app" "$prev" "$REL/$app-$prev"
  case $? in
    0) ;;
    2) log "$app: $prev is older than $(mf "$app" 2), the oldest release layer $LAYER_VERSION handles (its app list): it runs without the Nextcloud integration" ;;
    *) log "$app: $prev runs without an up-to-date translator" ;;
  esac
  switch_to "$app" "$prev" || { log "$app: ERROR - switching failed"; return 1; }
  echo "$now" > "$STATE/$app.blocked"
  rm -f "$STATE/$app.previous"
  log "$app: back to $prev, $now blocked"
}

case ${1:-} in
  "") ;;
  --status)
    [ -z "$LAYER_AUTO" ] || layer_in_use
    dir=$LAYERS/craftsuite-layer-hosting-$LAYER_VERSION
    if [ -n "$LAYER_VERSION" ] && [ -f "$dir/hosting/inject-translator.sh" ] &&
       [ "$(cat "$LAYERS/.craftsuite-layer-hosting-$LAYER_VERSION.verified" 2>/dev/null)" = "$LAYER_REPO $LAYER_SHA256" ]; then
      INJ=$dir/hosting/inject-translator.sh
      load_manifest "$dir"
    fi
    resolve_apps quiet
    shown=
    for a in $APPS $(installed_apps); do
      case " $shown " in *" $a "*) continue ;; esac
      shown="$shown $a"
      v=$(version_of "$a")
      nc=-
      [ -n "$v" ] && [ -n "$LAYER_VERSION" ] && [ -z "$INJ" ] && nc='? (the bundle of layer '"$LAYER_VERSION"' is not here yet)'
      m=$(mf "$a" 2)
      if [ -n "$v" ] && [ -n "$INJ" ] && below "$v" "$m"; then
        nc="- (older than $m, the oldest the layer handles)"
      elif [ -n "$v" ] && [ -n "$INJ" ]; then
        timeout_of "$a"
        # shellcheck disable=SC2086 # TIMEOUT is empty or one word
        if sh "$INJ" -c -q --app "$a" --app-version "$v" $TIMEOUT "$REL/$a-$v" >/dev/null 2>&1; then nc=yes; else nc=no; fi
      fi
      case " $APPS " in
        *" $a "*) note= ;;
        *) note=", not in the app list" ;;
      esac
      echo "$a: ${v:--} (previous $(cat "$STATE/$a.previous" 2>/dev/null || echo -), blocked $(cat "$STATE/$a.blocked" 2>/dev/null || echo -), Nextcloud $nc$note)"
    done
    if [ -n "$LAYER_AUTO" ] && [ -z "$LAYER_VERSION" ]; then
      echo "layer: auto (none in use yet)"
    elif [ -z "$LAYER_VERSION" ]; then
      echo "layer: off"
    elif [ -n "$INJ" ]; then
      echo "layer: $LAYER_VERSION${LAYER_AUTO:+ (auto)}"
    else
      echo "layer: $LAYER_VERSION (not downloaded yet)"
    fi
    if hold_info; then
      case $HAPPS in
        '*') echo "canary hold: the canary failed (${HURL:-?}) since layer $LAYER_VERSION came into use; new releases wait" ;;
        *) echo "canary hold: the canary failed for $HAPPS (${HURL:-?}) since layer $LAYER_VERSION came into use; their new releases wait" ;;
      esac
    fi
    cat "$STATE/status" 2>/dev/null
    exit 0
    ;;
  --rollback)
    if [ -z "${2:-}" ] || ! is_id "$2"; then
      echo "Usage: craft-update --rollback APP" >&2
      exit 2
    fi
    if [ -z "$(version_of "$2")" ]; then
      echo "craft-update: $2 is not installed; installed: $(installed_apps | tr '\n' ' ')" >&2
      exit 2
    fi
    ;;
  *) echo "Usage: craft-update [--status | --rollback APP]" >&2; exit 2 ;;
esac

if ! mkdir -p "$REL" "$STATE" || [ ! -w "$WWW" ] || [ ! -w "$REL" ] || [ ! -w "$STATE" ] || [ ! -w "$BASE" ]; then
  log "ERROR - $BASE (and www, www/releases, state in it) must be writable for user $(id -u):$(id -g)"
  exit 1
fi
chmod a+rx "$BASE" "$WWW" "$REL" 2>/dev/null || true
if ! mkdir "$STATE/.lock" 2>/dev/null; then
  log "craft-update is already running (remove $STATE/.lock if it is not)"
  exit 1
fi
trap 'rmdir "$STATE/.lock"' EXIT
trap 'exit 1' HUP INT PIPE TERM

if [ "${1:-}" = "--rollback" ]; then
  [ -z "$LAYER_AUTO" ] || layer_in_use
  rollback "$2"
  rc=$?
  resolve_apps quiet
  start_page
  exit $rc
fi

errors=0
# state/canary-failed changes only when the canary could be read.
FAILED=keep
if [ -n "$LAYER_AUTO" ]; then
  layer_auto || errors=$((errors + 1))
  # A newer release that fails its download or its checks leaves the layer in use as it is.
  if [ -n "$LAYER_NEW" ] && ! layer_ready; then
    errors=$((errors + 1))
    LAYER_NEW='' LAYER_VERSION=$INUSE_V LAYER_SHA256=$INUSE_SHA
    [ -z "$LAYER_VERSION" ] || log "layer: $LAYER_VERSION stays in use"
  fi
fi
if [ -n "$LAYER_AUTO" ] && [ -z "$LAYER_VERSION" ]; then
  errors=$((errors + 1))
  log "layer: ERROR - no release of $LAYER_REPO is in use yet (CRAFTSUITE_LAYER_VERSION=auto): new releases wait for one"
  HOLD="layer not available"
  last_manifest
elif ! layer_ready; then
  errors=$((errors + 1))
  HOLD="layer not available"
  last_manifest
elif [ -n "$INJ" ]; then
  load_manifest "${INJ%/hosting/*}"
  case $MANIFEST_STATE in
    ok)
      printf '%s\n' "$MANIFEST" > "$STATE/app-list.new" && mv -f "$STATE/app-list.new" "$STATE/app-list"
      ;;
    unusable)
      errors=$((errors + 1))
      log "layer: ERROR - $MANIFEST_NOTE: new releases wait, and the translators stay as they are"
      HOLD="app list not readable"
      last_manifest
      ;;
    missing)
      log "layer: $MANIFEST_NOTE: no names, colours, startup timeouts or oldest releases from it; set CRAFTSUITE_STARTUP_TIMEOUTS where needed (configuration.md)"
      ;;
  esac
  if [ -n "$MANIFEST_BAD" ]; then
    errors=$((errors + 1))
    log "layer: ERROR - entries of the app list of layer $LAYER_VERSION (apps.json) are invalid, their new releases wait: $MANIFEST_BAD"
  fi
fi
resolve_apps
errors=$((errors + LIST_ERRORS))
if [ -n "$INJ" ] && [ "$CANARY" != off ]; then
  if ! canary_check; then
    errors=$((errors + 1))
    log "layer: ERROR - cannot read the canary $CANARY_PART of $LAYER_REPO, new releases wait"
    HOLD=${HOLD:-"canary $CANARY_PART not readable"}
  else
    FAILED=$FAILED_APPS
    case $STALE in
      '') ;;
      none)
        errors=$((errors + 1))
        log "layer: ERROR - the canary of $LAYER_REPO has no finished run: new releases wait for one (how-it-works.md, The canary)"
        ;;
      *)
        errors=$((errors + 1))
        if [ -n "$NEWER" ]; then
          log "layer: ERROR - $STALE; runs since then test a newer layer version (the newest: $NEWER): new releases wait until a newer one is in use (operations.md, Upgrading nextcloud-craftsuite-layer)"
        else
          log "layer: ERROR - $STALE: releases that came out since wait for a run (how-it-works.md, The canary)"
        fi
        ;;
    esac
    # A hold for every app is an error. A hold for some apps is a wait, like an open issue: a log
    # line, no error, so that the status stays OK while the other apps are updated. A hold for apps
    # that are not served here holds nothing.
    held=$(served_of "$FAILED_APPS")
    if [ "$held" = '*' ]; then
      errors=$((errors + 1))
      log "layer: ERROR - the canary failed for every app ($FAILED_URL) since layer $LAYER_VERSION came into use: new releases wait until another layer version is in use, or you confirm that the failure does not concern it (operations.md, The canary hold)"
    elif [ -n "$held" ]; then
      log "layer: the canary failed for $held ($FAILED_URL) since layer $LAYER_VERSION came into use: their new releases wait until another layer version is in use, or you confirm that the failure does not concern it (operations.md, The canary hold)"
    elif [ -n "$FAILED_APPS" ]; then
      log "layer: the canary failed for $FAILED_APPS ($FAILED_URL) since layer $LAYER_VERSION came into use; none of them is served here"
    fi
    held=$(served_of "$OPEN_APPS")
    if [ "$held" = '*' ]; then
      log "layer: the canary reports a failure for every app ($OPEN_URL), new releases wait while the issue is open"
    elif [ -n "$held" ]; then
      log "layer: the canary reports a failure for $held ($OPEN_URL), their new releases wait while the issue is open"
    fi
  fi
fi
case $FAILED in
  keep) ;;
  '') rm -f "$STATE/canary-failed" ;;
  *) printf '%s\n%s\n%s\n' "$FAILED_URL" "$LAYER_VERSION $since" "$FAILED" > "$STATE/canary-failed" ;;
esac
for a in $APPS; do
  case " $BAD_IDS " in
    *" $a "*)
      v=$(version_of "$a")
      log "$a: ERROR - its entry in the app list of layer $LAYER_VERSION is invalid: ${v:-nothing} stays, without changes"
      errors=$((errors + 1))
      continue
      ;;
  esac
  update_app "$a" || errors=$((errors + 1))
  v=$(version_of "$a")
  # Without a usable app list nothing changes, the translators included.
  [ -n "$v" ] && [ "$MANIFEST_STATE" != unusable ] || continue
  add_translator "$a" "$v" "$REL/$a-$v"
  case $? in
    0) ;;
    2)
      log "$a: ERROR - $v is older than $(mf "$a" 2), the oldest release layer $LAYER_VERSION handles (its app list): it is served without the Nextcloud integration until a newer release is taken"
      errors=$((errors + 1))
      ;;
    *) errors=$((errors + 1)) ;;
  esac
done
# Apps that are served but not in the list: left out by CRAFT_APPS, or no longer in the layer's app
# list, whose translator no longer fits (it is removed).
for a in $(installed_apps); do
  case " $APPS " in *" $a "*) continue ;; esac
  v=$(version_of "$a")
  case " $DEL " in
    *" $a "*) dropped= ;;
    *) dropped=1 ;;
  esac
  if [ -n "$AUTO" ] && [ "$MANIFEST_STATE" = ok ] && [ -n "$dropped" ] && ! in_manifest "$a"; then
    remove_translator "$a" "$REL/$a-$v"
    log "$a: $v is served, but the app list of layer $LAYER_VERSION no longer has it: no updates and no Nextcloud integration (operations.md, Removing an app)"
  else
    log "$a: $v is served but not in the app list (CRAFT_APPS), so it gets no updates (operations.md, Removing an app)"
  fi
done
if [ "$errors" -eq 0 ]; then
  echo "OK $(date '+%F %T')" > "$STATE/status"
else
  echo "ERROR $errors $(date '+%F %T')" > "$STATE/status"
fi
start_page
[ "$errors" -eq 0 ]
