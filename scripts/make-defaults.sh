#!/bin/bash
# Build Defaults/ (bundled into PRIVATE builds of the app) from your own working config folder.
# Settings only: no libraries, history, requests or Seerr users, but your API keys and logins stay,
# so Defaults/ is gitignored and an app built with it must never be shared. Public builds have no
# Defaults/ and create fresh stacks instead (StackBootstrap.seedFresh + StackWirer).
# Usage: scripts/make-defaults.sh [CONFIG_FOLDER]   (default: the folder MediaStack is set to)
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=${1:-$(defaults read local.media.MediaStack configFolder 2>/dev/null || true)}
[[ -n "$SRC" ]] || { echo "usage: scripts/make-defaults.sh CONFIG_FOLDER" >&2; exit 1; }
OUT=Defaults
[[ -f "$SRC/mediastack.json" ]] || { echo "$SRC/mediastack.json not found" >&2; exit 1; }
rm -rf "$OUT"
mkdir -p "$OUT"
umask 077

# Settings tables stay; everything describing the library, its history or runtime state goes.
RADARR_DROP="AlternativeTitles Blocklist Collections Commands Credits DownloadClientStatus DownloadHistory
  ExtraFiles History ImportListMovies ImportListStatus IndexerStatus MetadataFiles MovieFiles MovieMetadata
  MovieTranslations Movies NotificationStatus PendingReleases SubtitleFiles"
SONARR_DROP="Blocklist Commands DownloadClientStatus DownloadHistory EpisodeFiles Episodes ExtraFiles History
  ImportListItems ImportListStatus IndexerStatus MetadataFiles NotificationStatus PendingReleases SceneMappings
  Series SubtitleFiles"

servarr() { # id db drop-tables extra-sql
  local id=$1 db=$2 drop=$3 extra=$4
  mkdir -p "$OUT/$id"
  cp "$SRC/$id/config.xml" "$OUT/$id/"
  # .backup gives a consistent copy even while the container is running.
  sqlite3 "$SRC/$id/$db" ".backup '$OUT/$id/$db'"
  local sql="begin;"
  for table in $drop; do sql+="delete from \"$table\";"; done
  # The paused RSS sync only protected the migration of an existing library.
  sql+="delete from Config where Key = 'rsssyncinterval';"
  sql+="update ScheduledTasks set LastExecution = '0001-01-01 00:00:00Z', LastStartTime = NULL;"
  # A seeded stack has an empty library: enabled auto-add lists would add and search their whole
  # list on first start (seen in the D3 test: 60 movies, 58 grabs). They ship configured but off.
  sql+="$extra"
  sql+="commit;"
  sqlite3 -bail "$OUT/$id/$db" "$sql"
  sqlite3 "$OUT/$id/$db" "pragma journal_mode=DELETE; vacuum;" >/dev/null
  [[ $(sqlite3 "$OUT/$id/$db" "pragma integrity_check") == ok ]]
  rm -f "$OUT/$id/$db-shm" "$OUT/$id/$db-wal"
  echo "$id: $(du -h "$OUT/$id/$db" | cut -f1)"
}
servarr radarr radarr.db "$RADARR_DROP" "update ImportLists set Enabled = 0, EnableAuto = 0;"
servarr radarr4k radarr.db "$RADARR_DROP" "update ImportLists set Enabled = 0, EnableAuto = 0;"
servarr sonarr sonarr.db "$SONARR_DROP" "update ImportLists set EnableAutomaticAdd = 0;"
servarr sonarr4k sonarr.db "$SONARR_DROP" "update ImportLists set EnableAutomaticAdd = 0;"

# Prowlarr: indexers, FlareSolverr proxy, apps (the seeded Arrs keep the same API keys and synced indexers).
servarr prowlarr prowlarr.db "ApplicationStatus Commands DownloadClientStatus History IndexerStatus NotificationStatus" ""
[[ -d "$SRC/prowlarr/Definitions/Custom" ]] && { mkdir -p "$OUT/prowlarr/Definitions"; cp -R "$SRC/prowlarr/Definitions/Custom" "$OUT/prowlarr/Definitions/"; }

# Recyclarr and Unpackerr: their API keys are the seeded Arrs' keys.
mkdir -p "$OUT/recyclarr"
cp "$SRC"/recyclarr/{recyclarr.yml,settings.yml,secrets.yml} "$OUT/recyclarr/"
cp "$SRC/recyclarr.env" "$SRC/unpackerr.env" "$OUT/"
# Transmission sign-in (USER/PASS; the image resets rpc-authentication-required from them on each start).
if [[ -f "$SRC/transmission.env" ]]; then cp "$SRC/transmission.env" "$OUT/"; else : > "$OUT/transmission.env"; fi
chmod 600 "$OUT/transmission.env"

# Tautulli: settings without the Plex token or server identity (its setup links the new Plex server).
mkdir -p "$OUT/tautulli"
perl -pe 's/^(pms_token|pms_identifier|pms_name|pms_uuid|pms_client_id) = .*/$1 = ""/; s/^first_run_complete = .*/first_run_complete = 0/' \
  "$SRC/tautulli/config.ini" > "$OUT/tautulli/config.ini"

# Teleseerr ships with blank bot secrets and stays disabled until they are entered in Settings: a seeded
# or test stack must never poll the live bot. The Arr/Seerr keys are the seeded ones. No tunnel credentials.
perl -pe 's/^(TELEGRAM_BOT_TOKEN|TELESEERR_WEBHOOK_SECRET|TELESEERR_ADMIN_USER_ID|TELESEERR_MINI_APP_URL)=.*/$1=/' \
  "$SRC/teleseerr.env" > "$OUT/teleseerr.env"

# Built services: local build folders are copied as source without data or local compose/config files;
# git URL contexts (the Overseerr bot preset) are fetched by docker at build time and need no copy.
jq -r '.containers[] | .build // empty | select(test("://|^git@") | not)' "$SRC/mediastack.json" |
  while IFS= read -r build; do
    [[ -d "$SRC/$build" ]] || continue
    mkdir -p "$OUT/$build"
    rsync -a --exclude .git --exclude data --exclude 'docker-compose*.yml' --exclude config.py \
      "$SRC/$build/" "$OUT/$build/"
  done
# Overseerr Telegram bot: no bot data. Its env gets the seeded Seerr key and a blank token; it stays
# disabled like Teleseerr (they share the token).
SEERR_KEY=$(jq -r '.main.apiKey' "$SRC/seerr/settings.json")
printf 'OVERSEERR_API_URL=http://seerr:5055/api/v1\nOVERSEERR_API_KEY=%s\nTELEGRAM_TOKEN=\nPASSWORD=\n' "$SEERR_KEY" \
  > "$OUT/overseerr-bot.env"
chmod 600 "$OUT/overseerr-bot.env"

mkdir -p "$OUT/transmission"
# MediaStack creates the router mapping from the Mac; inside Docker Transmission's own UPnP
# cannot reach the router, so a seeded stack never enables it.
jq '. + {"port-forwarding-enabled": false}' "$SRC/transmission/settings.json" > "$OUT/transmission/settings.json"
[[ -f "$SRC/transmission/bandwidth-groups.json" ]] && cp "$SRC/transmission/bandwidth-groups.json" "$OUT/transmission/"

# Seerr: settings only. A new machine has its own Plex server, so the Plex link is cleared and
# the setup wizard runs (it signs in the Plex owner and picks libraries).
# The webhook to Teleseerr is off too (Teleseerr is disabled in a seeded stack).
mkdir -p "$OUT/seerr"
jq '.public.initialized = false
    | .plex = (.plex | .name = "" | .machineId = "" | .libraries = [] | .ip = "host.docker.internal" | .port = 32400 | .useSsl = false)
    | .notifications.agents.webhook.enabled = false' \
  "$SRC/seerr/settings.json" > "$OUT/seerr/settings.json"

# Plex: preferences without the server identity or account tokens.
if [[ -f "$SRC/plex/Preferences.plist" ]]; then
  mkdir -p "$OUT/plex"
  cp "$SRC/plex/Preferences.plist" "$OUT/plex/Preferences.plist"
  for key in MachineIdentifier ProcessedMachineIdentifier AnonymousMachineIdentifier PlexOnlineToken \
             PlexOnlineUsername PlexOnlineMail PlexOnlineHome CertificateUUID CertificateVersion \
             LastAutomaticMappedPort PubSubServer PubSubServerPing PubSubServerRegion OldestPreviousVersion \
             LocalAppDataPath AcceptedEULA; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$OUT/plex/Preferences.plist" 2>/dev/null || true
  done
fi

# Stack settings without this Mac's data folder (MediaStack asks for it); Telegram bots and the tunnel off.
# Both Telegram bots off; the Overseerr bot spec is added when missing so it stays selectable. Its build
# context is the pinned upstream commit of ContainerSpec.overseerrBot (Sources/MediaStackCore/Stack.swift).
OVERSEERR_BOT_BUILD="https://github.com/LetsGoDude/OverseerrRequestViaTelegramBot.git#ba78824a84ffbbcdd5beda51d3d16e735c24d4db"
jq --arg bot_build "$OVERSEERR_BOT_BUILD" '.dataRoot = ""
    | .containers += (if any(.containers[]; .id == "overseerr-bot") then [] else [{
        id: "overseerr-bot", name: "Overseerr Telegram Bot", group: "requests",
        image: "mediastack/overseerr-telegram-bot:local", build: $bot_build,
        ports: [], configMount: "/app/data", mountsData: false, environment: {},
        envFile: "overseerr-bot.env", runAsStackUser: true, initProcess: false, enabled: false}] end)
    | .containers |= map(if .id == "teleseerr" or .id == "cloudflared" or .id == "overseerr-bot" then .enabled = false else . end)' \
  "$SRC/mediastack.json" > "$OUT/mediastack.json"

# Secrets stay private inside the app bundle.
find "$OUT" -type f -exec chmod 600 {} +

echo "defaults written to $PWD/$OUT ($(du -sh "$OUT" | cut -f1))"
