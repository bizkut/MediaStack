# MediaStack

A native macOS menu-bar app and command-line tool that run a home media stack: request, indexer, download and
automation apps in Docker (OrbStack or Docker Desktop), plus Plex Media Server running natively on the Mac.

Everything lives in **one portable config folder**: `mediastack.json` (the source of truth), the generated
`compose.yml`, every app's settings and, optionally, Plex's data. Copy the folder to another Mac, point
MediaStack at it, and the stack comes back with the same settings.

- **MediaStack.app**: menu-bar status and controls, settings, logs, updates and onboarding.
- **`mediastackctl`**: the same core for the terminal and scripts.

## Features

- **Status and controls**: every service's state, version, uptime and web UI link in the menu bar;
  start, stop and restart single services or the whole stack.
- **Updates with rollback**: checks container images and Plex (Homebrew cask) against upstream. An update
  pulls, recreates and health-checks the service; if it is not healthy, the previous image is retagged and the
  container recreated (Plex: the previous app copy is restored).
- **MediaStack updates itself**: checks this repository's GitHub releases every 6 hours and notifies once per
  release; **Install & Relaunch** (Settings › General or the menu bar) downloads the release, checks its SHA-256,
  bundle ID, version and signature, swaps the app in place and reopens it, putting the old copy back if anything
  fails. It never installs on its own; containers and Plex keep running meanwhile.
- **Settings for headless services**: Transmission (sign-in, seed limits), FlareSolverr, Telegram bot settings
  and the stack's folders, written to the files the apps read, with validation before anything is applied.
- **Connections audit and fix**: checks how the services point at each other (hosts, ports, API keys, download
  client, Plex) and repairs the mismatches it can fix.
- **Logs**: per-service logs with secrets (API keys, tokens, passwords) masked.
- **Disk usage**: free space per volume, the size of the stack's folders and Docker's own disk usage; a
  notification when a volume runs low (under 5 % or 50 GB).
- **Plex playback notifications**: a macOS notification when someone starts a movie or an episode, with the poster,
  who, what and on which device. Switch it off in Settings › General.
- **Router port forwarding**: keeps Transmission's peer port forwarded on the router with NAT-PMP, falling back
  to UPnP IGD (Transmission's own UPnP cannot reach the router from inside Docker).
- **Telegram bots**: Teleseerr and the Overseerr Telegram bot can run together when they use different bot tokens (Telegram allows one poller per token); MediaStack flags them when both are enabled with the same token, and can also run just one or none.
  A bot that leaves is stopped before a new one starts; any failure rolls back.
- **Cloudflare Tunnel helper**: a locally-managed tunnel (`cloudflared`) for publishing selected services;
  adding a hostname route creates the DNS record and updates the tunnel config.
- **Onboarding**: checks Docker, then either creates a **fresh stack** (generated API keys and logins, started
  and wired automatically: Arr root folders and download client, Prowlarr's FlareSolverr proxy and app sync,
  Recyclarr's TRaSH-guide profiles) or opens an **existing config folder** (adopted for this Mac's user and time
  zone).
- **Plex data portability**: optionally keeps Plex's data folder inside the config folder
  (`~/Library/Application Support/Plex Media Server` becomes a symlink) and exports Plex's preferences there, so
  a copied folder carries the Plex server and library. Existing Plex data is moved aside, never deleted.
- **Open at Login** from Settings › General.

## Requirements

- macOS 15 or later on Apple Silicon.
- [OrbStack](https://orbstack.dev) (default) or [Docker Desktop](https://www.docker.com/products/docker-desktop/).
- [Plex Media Server](https://www.plex.tv/media-server-downloads/) for macOS (optional; installing it with
  Homebrew, `brew install --cask plex-media-server`, lets MediaStack update it).
- One data folder holding `Medias/` and `Downloads/` (the same mount for both keeps hardlinks working).

## Install

Download the latest release from the [Releases](../../releases) page. Each release has:

| File | Contents |
| --- | --- |
| `MediaStack-<version>.zip` | `MediaStack.app` |
| `mediastackctl-<version>-macos-arm64.tar.gz` | the `mediastackctl` command-line tool |
| `SHA256SUMS.txt` | SHA-256 checksums of both files (`shasum -a 256 -c SHA256SUMS.txt`) |

`<version>` is the release tag without the leading `v`; it is also the app's version.

1. Unzip `MediaStack-<version>.zip` and move `MediaStack.app` to `/Applications`.
2. Release builds are ad-hoc signed and not notarized, so Gatekeeper blocks the first launch. Right-click the
   app and choose **Open**, or run:

   ```sh
   xattr -dr com.apple.quarantine /Applications/MediaStack.app
   ```

3. Optional: put the command-line tool on your `PATH`:

   ```sh
   tar -xzf mediastackctl-<version>-macos-arm64.tar.gz
   xattr -d com.apple.quarantine mediastackctl 2>/dev/null
   sudo mv mediastackctl /usr/local/bin/
   ```

## First run

MediaStack opens its setup on the first launch:

1. **Docker**: it finds OrbStack, Docker Desktop or a Homebrew Docker and checks that the engine runs.
2. **Config folder**: choose an empty folder for a new stack, or a folder that already holds a `mediastack.json`.
3. **Data folder**: the folder with `Medias/` and `Downloads/` (created when missing).
4. **Plex**: optionally link Plex's data into the config folder (Plex is quit and restarted for this).

A new stack starts all apps and connects them. The summary lists each web UI, the generated web login for
Radarr, Sonarr and Prowlarr (also in `webui.env`), the generated Transmission login (in `transmission.env`) and
what is left to do by hand: sign in to Seerr and Tautulli with Plex, pick the Plex libraries in Seerr, and add
indexers in Prowlarr.

macOS asks for **Local Network** access the first time MediaStack talks to the router (port forwarding).

## Command line

```text
mediastackctl [--config FOLDER] status [--json]
mediastackctl [--config FOLDER] updates [--json]
mediastackctl [--config FOLDER] update SERVICE_ID [--force]
mediastackctl [--config FOLDER] compose
mediastackctl [--config FOLDER] add PRESET
mediastackctl [--config FOLDER] connections [--fix] [--json]
mediastackctl [--config FOLDER] portmap [--json]
mediastackctl [--config FOLDER] portmap --apply
mediastackctl [--config FOLDER] telegram-bot [teleseerr|overseerr-bot|both|none]
mediastackctl [--config FOLDER] init --fresh --data DATA_FOLDER [--project NAME]
mediastackctl [--config FOLDER] init --data DATA_FOLDER [--defaults DIR] [--project NAME]
mediastackctl [--config FOLDER] wire
```

`FOLDER` defaults to the folder chosen in MediaStack, else `~/MediaStack`.

| Command | What it does |
| --- | --- |
| `status` | State of every service; exit 0 only if all are running. |
| `updates` | Compares installed images and apps with upstream; exit 0 if nothing needs updating. |
| `update ID` | Pulls and recreates one service, health-checks it and rolls back on failure; `--force` runs it even when up to date. |
| `compose` | Rewrites `compose.yml` from `mediastack.json` and prints its path. |
| `add PRESET` | Adds a preset container (`teleseerr`, `overseerr-bot`, `cloudflared`, `prowlarr`, `recyclarr`, `tautulli`, `maintainerr`, `unpackerr`) and rewrites `compose.yml`. |
| `connections` | Checks how the services point at each other; `--fix` repairs fixable mismatches. Run it without `--fix` first. |
| `portmap` | Read-only router status (NAT-PMP external address, UPnP mappings); `--apply` maps the forwarded ports once. |
| `telegram-bot` | Shows the running Telegram bots; with an argument applies `teleseerr`, `overseerr-bot`, `both` or `none` (both only with different bot tokens). |
| `init --fresh` | Creates a new stack in an empty `FOLDER` with generated keys and logins, starts it and wires it. |
| `init` | Creates `FOLDER` with `mediastack.json` and `compose.yml` only (never overwrites); with `--defaults`, seeds it from a defaults folder. |
| `wire` | Connects a running fresh stack: Arr root folders and Transmission, Prowlarr's FlareSolverr proxy and apps, one Recyclarr sync. Idempotent and never deletes. |

Services are plain Docker Compose services, so `docker compose -p <project> -f <folder>/compose.yml logs -f radarr`
and friends work too. Edit settings in MediaStack or `mediastack.json`, not in `compose.yml` (it is regenerated).

## Building from source

Built and tested with Xcode 27 (Swift 6.4); CI uses the same.

```sh
swift build                      # MediaStackCore, mediastackctl, MediaStack
swift test                       # unit tests (no Docker, network or Plex needed)
scripts/build-app.sh [release]   # build/MediaStack.app, signed
scripts/install-app.sh           # release build, install to /Applications and launch
```

`build-app.sh` signs with `$MEDIASTACK_SIGN_IDENTITY` when set, else with the "MediaStack Local Code Signing"
identity when it is in your keychain, else ad-hoc. `MEDIASTACK_VERSION=1.2.3` stamps the app's version.
`--public` refuses to build when a `Defaults/` folder exists (see below); CI builds always run this way.

macOS ties privacy permissions such as Local Network access to the code signature. With ad-hoc signing each
rebuild is a new app to macOS; run `scripts/make-cert.sh` once to create a self-signed local identity so the
permissions survive rebuilds.

Releases are built by GitHub Actions on a `v*` tag (`.github/workflows/release.yml`).

### Private defaults

`scripts/make-defaults.sh CONFIG_FOLDER` copies the settings of your own working stack into `Defaults/` (Arr and
Prowlarr databases without libraries or history, Recyclarr, Unpackerr, Tautulli, Seerr and Transmission settings,
Plex preferences without its identity). An app built while `Defaults/` exists bundles it and seeds new config
folders from it instead of creating fresh stacks.

`Defaults/` keeps your API keys and logins. It is gitignored; **never share a build made with it.**

## Security notes

- Secret files in the config folder (`*.env`, exported Plex preferences) are written with mode 0600.
- Maintainerr (no authentication upstream), FlareSolverr, Teleseerr and the cloudflared metrics port are bound
  to `127.0.0.1` only.
- Transmission's web UI and RPC require a sign-in (`transmission.env`; a fresh stack generates one).
- Radarr, Sonarr and Prowlarr ask for a web login on the first visit; a fresh stack generates their API keys.
- MediaStack needs macOS Local Network access only for router port forwarding (NAT-PMP/UPnP).
- Playback notifications read the Plex server's own token from its preferences on this Mac and send it only to
  Plex on `127.0.0.1`; MediaStack does not store it.
- The Cloudflare tunnel publishes only the hostnames you add; keep services without their own authentication
  off it.

## Services

MediaStack runs these projects; it does not include or modify their code. Images are pulled from their
publishers at install time.

| Service | Role | License |
| --- | --- | --- |
| [Plex Media Server](https://www.plex.tv) | media server (native) | proprietary |
| [Seerr](https://github.com/seerr-team/seerr) | requests | MIT |
| [Radarr](https://github.com/Radarr/Radarr) (+ 4K instance) | movies | GPL-3.0 |
| [Sonarr](https://github.com/Sonarr/Sonarr) (+ 4K instance) | TV | GPL-3.0 |
| [Prowlarr](https://github.com/Prowlarr/Prowlarr) | indexers | GPL-3.0 |
| [FlareSolverr](https://github.com/FlareSolverr/FlareSolverr) | Cloudflare challenge proxy | MIT |
| [Transmission](https://github.com/transmission/transmission) | downloads | GPL-2.0 / GPL-3.0 |
| [Unpackerr](https://github.com/Unpackerr/unpackerr) | archive extraction | MIT |
| [Recyclarr](https://github.com/recyclarr/recyclarr) | TRaSH-guide profiles | MIT |
| [Tautulli](https://github.com/Tautulli/Tautulli) | Plex statistics | GPL-3.0 |
| [Maintainerr](https://github.com/Maintainerr/Maintainerr) | library cleanup rules | MIT |
| [Teleseerr](https://github.com/Nikamura/teleseerr) (optional) | Telegram bot + Mini App for Seerr | MIT |
| [Overseerr Telegram Bot](https://github.com/LetsGoDude/Overseerr-Telegram-Bot) (optional) | Telegram bot for Seerr | GPL-3.0 |
| [cloudflared](https://github.com/cloudflare/cloudflared) (optional) | Cloudflare Tunnel | Apache-2.0 |

Radarr, Sonarr, Prowlarr, Transmission and Tautulli use the [LinuxServer.io](https://www.linuxserver.io) images
(GPL-3.0). The Overseerr Telegram Bot has no arm64 image: Docker builds it on your Mac from a pinned upstream
commit when the bot is first enabled. Its source is fetched at build time and is not part of this repository.

## License

MediaStack is released under the [MIT License](LICENSE).
