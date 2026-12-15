# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A single-container Raspberry Pi audio endpoint: PulseAudio + Snapcast client + optional Snapcast server + Spotify Connect (spotifyd) + UPnP renderer (upmpdcli + mpd), supervised by s6-overlay on Alpine. Everything is installed from Alpine packages (spotifyd comes from edge/community); nothing is built from source. There is no application code, test suite, or linter — the codebase is the Dockerfile, compose file, and bash scripts under `rootfs/`.

Note: `.env` is the live config for this host — don't overwrite it; it is gitignored, and `.env.example` is the template.

## Commands

```bash
docker compose pull   # compose.yml (default) runs the CI image from ghcr.io
docker compose up -d
docker compose logs -f
docker compose -f _compose.yml build   # local build variant
```

Validate a running container:

```bash
docker compose ps                                        # STATUS shows (healthy)
docker logs homophony --tail=200
docker inspect --format '{{json .State.Health}}' homophony | jq
docker exec -it homophony /usr/local/bin/homophony-healthcheck
docker exec -it homophony pactl info
docker exec -it homophony pactl list short sinks
docker exec -it homophony pactl list short sink-inputs
```

Smoke test on a machine without audio hardware: set `ALSA_SINK=null` and `AUDIO_DEVICE=/dev/null` in `.env`. Caution on this host: **this stack's container is the production snapserver for the house** (it replaced the retired `audiostream` stack, whose files and `audiostream_data` volume are kept in `../audiostream` for rollback) — don't casually stop it, and run smoke tests in a separate compose project with moved ports (`SNAPSERVER_EXTRA_ARGS="--stream.port 11704 --tcp.port 11705 --http.port 11780"`, `SNAPCLIENT_EXTRA_ARGS="--port 11704"`, `SNAPSERVER_CONTROL_PORT=11705`) or the test client will join the real house server.

Cross-build for Pi from another host:

```bash
docker buildx build --platform linux/arm/v7,linux/arm64 -t local/homophony:latest .
```

## Architecture

`rootfs/` is copied verbatim to `/` in the image. The s6-overlay layout:

- `rootfs/etc/cont-init.d/10-pulseaudio-config` — one-shot init that **generates all service config at container start** from env vars: `/etc/pulse/{client.conf,daemon.conf,default.pa}`, `/etc/mpd.conf`, `/etc/upmpdcli.conf`, `/etc/snapserver.conf`. To change any service's configuration, edit this script — there are no static config files.
- `rootfs/etc/services.d/*/run` — one long-running s6 service per process (pulseaudio, snapclient, snapclient-name, snapserver, spotifyd, mpd, upmpdcli, pulse-sink-watch, dbus, audio-priority, room-volume, control, amp-trigger), plus server-mode clones of the source services (spotifyd-multiroom, mpd-multiroom on 6601, upmpdcli-multiroom, dbus-multiroom) that feed the house stream. Must be executable; the Dockerfile chmods them.
- `rootfs/usr/local/lib/homophony/names.sh` — sourced helpers that derive all advertised names (`${ROOM_NAME} Snapclient/Spotify/UPnP`, `${MULTIROOM_NAME} Spotify/UPnP`), the stable snapclient hostID from `ROOM_NAME`, and the snapclient's target host (`homophony_snapserver_host`: `127.0.0.1` when `ENABLE_SNAPSERVER=1`, else `$SNAPSERVER`).

### Audio flow

All sources play into one shared PulseAudio daemon via a sink named `audio_output`. `ALSA_SINK` selects how that sink is created, with three modes handled in both `10-pulseaudio-config` and `pulse-sink-watch/run` (keep them in sync):

- explicit device (e.g. `plughw:CARD=Device,DEV=0`) → `module-alsa-sink`
- `null` → null sink (smoke tests)
- `auto` → `module-udev-detect`, no fixed default sink

With `DOWNMIX_TO_MONO=1` and an explicit device, the hardware sink is named `audio_output_hardware` and a mono `module-remap-sink` takes the `audio_output` name, so clients don't need to know about the downmix. Ignored for `auto`.

**A DAC that cannot be reopened at the other sample rate makes a stereo room silent.** PulseAudio is
configured with a fixed `default-sample-rate` of 48000 and may switch an idle sink to
`PULSE_ALTERNATE_SAMPLE_RATE` (44100 by default) so 44.1kHz content reaches the DAC unresampled. On
Schlafzimmer's SMSL USB DAC that switch fails — `alsa-sink.c: Resume failed, couldn't restore
original fragment settings. (Old: 768000/384000, New 705600/352800)`, the two figures being one 48kHz
buffer and its 44.1kHz replacement — and the sink is left `SUSPENDED`. **MPD will not play into a
suspended sink**: it opens the stream, logs `Failed to play on "PulseAudio" (pulse): suspended`, and
returns `error: Failed to open audio output` to the control point, so the room accepts a track and
then sits in `pause`. Nothing else shows it — the container is `healthy`, the sink exists, is
unmuted, and `paplay` at 48000 drives it perfectly, which is what makes this look like a dead room
rather than a rate problem. **`DOWNMIX_TO_MONO=1` hides it entirely**, because clients then connect to
the mono remap sink and the master stays pinned at 48kHz, so the fault only appears when a room is
switched to stereo (Schlafzimmer, 2026-12-14). **The fix is `tsched=0`** on the ALSA sink, the
fixed-fragment path `module-udev-detect` has always used: the device then reopens cleanly, and on the
SMSL that gave MPD the sink, the stream and the DAC all at 44100 with nothing resampled. It logs two
`ALSA woke us up ... nothing to write` lines at first open, which do not recur — ten seconds of
sustained playback added none, and the ALSA stream showed no xruns. `pulse-sink-watch` rebuilds the
sink on a DAC reconnect and so carries the same `tsched`, or the fault would quietly return. Two
escape hatches, both to be left alone by default: `PULSE_TSCHED=1` restores timer scheduling for a
device that prefers it, and `PULSE_ALTERNATE_SAMPLE_RATE=48000` stops the sink being reconfigured at
all, at the cost of resampling every 44.1kHz stream through `speex-float-1`.

The UPnP path is indirect: upmpdcli controls a local MPD (127.0.0.1:6600) whose only output is PulseAudio (Alpine doesn't package gmrender).

**The renderers must be told which interface to announce on.** `10-pulseaudio-config` writes `upnpiface` into both renderer configs, from `UPNP_IFACE` or else from whichever interface carries the default route. Left to itself libupnpp takes the lowest-indexed interface that has an address, and under host networking that is `docker0`: on the Pi endpoints `docker0` is ifindex 3 against `wlan0`'s 4, so both rooms spent an unknown length of time announcing themselves at `172.17.0.1`, invisible to every control point on the LAN, while `.126` worked purely by luck with `eno1` at ifindex 2 ahead of `docker0` at 11. **No port check can catch this** — libupnpp binds its HTTP port to `0.0.0.0` regardless, so the only symptom is that nothing answers an SSDP `M-SEARCH` for `urn:schemas-upnp-org:device:MediaRenderer:1`, which is the way to verify it. libupnpp also binds and fixes its announce address once at startup, so both `upmpdcli` run scripts wait for the configured interface to carry an IPv4 address before `exec`ing and exit (letting s6 retry) if it never does — on the Pis, WiFi associates after Docker has already started the container.

Server mode (`ENABLE_SNAPSERVER=1`, one device per house): snapserver runs in the same container, fed by a `module-pipe-sink` named `snapcast` → FIFO `/run/snapserver/snapfifo` → snapserver `pipe://` source (s16le/48000/2ch on both ends — keep them matched). The local snapclient and snapclient-name then connect to `127.0.0.1`, ignoring `SNAPSERVER`; server state persists in `/var/lib/homophony/snapserver`. The device stays a full room (local endpoints unchanged) and additionally advertises `${MULTIROOM_NAME} Spotify/UPnP` via the `*-multiroom` service clones, which are hard-routed into the `snapcast` sink and tag their pulse streams with `homophony.domain=multiroom`. `pulse-sink-watch` deliberately never moves streams off the `snapcast` sink back to `audio_output`, and `audio-priority` arbitrates by domain (see above) so multiroom playback never mutes the local snapclient that plays it.

`audio-priority` enforces the source hierarchy UPnP > Spotify > Snapcast (`ENABLE_AUDIO_PRIORITY`, grace period `AUDIO_PRIORITY_GRACE_SECONDS`): it polls MPD's state for UPnP activity, detects Spotify by the `application.process.binary` property on sink-inputs (`pactl --format=json`), pauses spotifyd via MPRIS over a private session DBus (the `dbus` service; spotifyd runs with `--use-mpris`), and mutes — never pauses — the local snapclient sink-input so other Snapcast rooms keep playing. It arbitrates two independent domains: the room endpoints (mpd on 6600, untagged spotifyd streams; domain from `UPNP_DEVICE`/`SPOTIFYD_DEVICE` env, local by default) and, in server mode, the multiroom endpoints (mpd-multiroom on 6601, spotifyd streams tagged `homophony.domain=multiroom` via `PULSE_PROP`, MPRIS on the second bus `DBUS_MULTIROOM_BUS_ADDRESS`). UPnP pauses Spotify within a domain, and only local-domain sources mute the local snapclient.

### Room volume

One volume and mute per room (`ENABLE_ROOM_VOLUME`, default on; ignored for `ALSA_SINK=auto`), held on the `audio_output` sink. Each source's volume control is redirected to it instead of scaling its own stream, so turning the room down from UPnP also turns down the Spotify stream that plays next:

- **UPnP**: upmpdcli `externalvolumecontrol` with `onvolumechange`/`getexternalvolume` → `homophony-volume`. UPnP mute arrives as volume 0, then the premute volume — upmpdcli's own logic.
- **Snapcast**: snapclient `--mixer script:/usr/local/bin/homophony-volume` (called with `--volume <0.0-1.0> --mute <bool>`), so this client's volume in the Snapcast app and in HA's Snapcast entity *is* the room volume.
- **Spotify**: spotifyd `--onevent` hook (`homophony-spotify-event`, which hands `PLAYER_EVENT=volumeset` to `homophony-volume`) (`VOLUME` is 0–65535), with its stream at full scale. Its mixer is `spotify_volume`, a null sink nobody hears (`--volume-controller alsa-linear --mixer pulse:spotify_volume --control Master`, the ALSA pulse plugin's control for that sink), which `room-volume` keeps at the room volume. **spotifyd reads its volume back from its mixer on every `start` (which includes a resume) and reports it as a `volumeset`**, so the mixer has to hold the room volume: with `--volume-controller none` there was nothing to read and it reported 65535, so every pause/resume on Schlafzimmer threw the room to 100%; with the room sink itself as the mixer, spotifyd wrote its initial volume straight into the room at every login (32% → 90%, silently, 2026-12-15). The null sink takes such writes harmlessly and `room-volume` puts it back; `--initial-volume` is the saved room volume so there is usually nothing to put back.

Only the room endpoints are linked. The multiroom clones (and a room endpoint routed with `UPNP_DEVICE`/`SPOTIFYD_DEVICE=snapcast`) keep their own volume, which works as a house-wide source level.

The hooks never touch PulseAudio. **upmpdcli drops to its own user, which cannot enter PulseAudio's `0700` runtime dir**, so `homophony-volume` only writes a one-line request into the FIFO `/run/homophony/volume/requests`. The `room-volume` service is the single writer: it reads that FIFO with `pactl subscribe` writing into the same FIFO, so one blocking read waits for both. It applies requests, saves the volume to `/var/lib/homophony/room-volume` (world-readable — that file is what upmpdcli's unprivileged `getexternalvolume` reads), restores it onto a sink that `pulse-sink-watch` rebuilt (a new sink starts at PulseAudio's default), and pushes it back out:

- to **snapserver** with `Client.SetVolume`. snapserver relays that to snapclient, whose hook calls straight back with the same value, so `room-volume` tracks what snapserver holds and drops the echo; it would otherwise overwrite a newer change mid-drag. While a push is failing, whatever snapclient reports is snapserver's stale copy coming back on reconnect and is ignored until the retry lands.
- to **MPD**, whose mixer is `null` (stores a volume, touches no audio). upmpdcli re-reads an external volume only on an MPD idle event, or every second while playing; without the `setvol` mirror, UPnP control points kept showing a stale volume indefinitely while idle. Muted mirrors as 0.
- to **spotifyd** via MPRIS `Volume`, once per session — spotifyd is only on the bus while a client is connected.

Setting a volume from UPnP or Spotify unmutes the room: neither can see the mute, so a volume change is their only way to undo it.

### Control endpoint

`control` serves `homophony-control` on `CONTROL_PORT` (1790) through busybox `nc -lk -e`, one handler per connection, for Home Assistant: its Stop buttons (`rest_command`), and the Spotify half of its per-room "now playing" players. Spotify Connect gives HA no view of a receiver, so `GET /spotify` reports spotifyd's MPRIS `PlaybackStatus` and `Metadata` as JSON (`idle` while no client is connected, since spotifyd is only on the bus then) and `POST /spotify/<play|pause|play-pause|next|previous>` calls the matching MPRIS method; in server mode `/spotify/multiroom` does the same for spotifyd-multiroom on its own bus. The Metadata dict is parsed out of `dbus-send --print-reply` with awk, the only DBus client in the image; a string runs from its first quote to its last, because dbus-send does not escape quotes inside titles. `Content-Length` is counted in bytes (`LC_ALL=C`), since titles are UTF-8. HA polls `GET /spotify` (every 5s), and `homophony-spotify-event`, spotifyd's `--onevent` hook on both receivers, POSTs `{"room": ROOM_NAME, "instance": "room|multiroom"}` to `SPOTIFY_NOTIFY_URL` on play, pause, track change and disconnect, so HA re-reads at once: polling alone left its card trailing play/pause by seconds, and polling faster costs ~130ms of a Pi Zero 2 W per request.

Stop: `POST /stop` ends the room's playback rather than pausing it; in server mode `POST /stop/multiroom` does the same for the house stream's sources (mpd-multiroom, spotifyd-multiroom):

- **UPnP**: upmpdcli down, MPD `stop` + `clear`, upmpdcli up. **Stopping MPD under a running upmpdcli does not work**: the phone's control point keeps its own queue, takes a STOPPED it didn't ask for as the end of the track and sends the next one within a second — each press skipped a track on Wohnzimmer. With the renderer gone for `CONTROL_UPNP_HOLD_SECONDS` (5) the control point (Symfonium here) loses it, and the cleared queue means it comes back with no media.
- **Spotify**: `s6-svc -r` on spotifyd. A Connect receiver has no way to end a session, and a pause leaves the phone holding the device; a restart drops the connection.
- **Snapcast** is left alone: a room's snapclient only relays the house stream, which `/stop/multiroom` ends at its source.

Unauthenticated, like the UPnP and Spotify endpoints it stops.

### Amplifier trigger (optional)

`amp-trigger` drives a GPIO line that switches a 12V trigger relay, so an external amp only powers up while the room is playing. Off unless `ENABLE_AMP_TRIGGER=1`, since it needs hardware wired to the pin. Level `1` always means "amp on" — `AMP_TRIGGER_ACTIVE_LOW=1` inverts the pin for relay boards that close on a low input, so nothing else in the script depends on board polarity.

Five things about it are easy to get wrong:

- **Playback is read from the sink state**, not from sink-inputs: PulseAudio holds a sink `RUNNING` only while it has an uncorked stream. It must be the sink clients play into (`AMP_TRIGGER_SINK`, default `audio_output`) — with `DOWNMIX_TO_MONO=1` that is the mono remap, while `audio_output_hardware` underneath stays `RUNNING` permanently and would pin the amp on forever.
- **A `RUNNING` sink is not proof that audio is flowing.** Every time snapclient reconnects to the server it opens PulseAudio immediately and only gives up after `No chunk received for 5000ms`, so an idle stream parks the sink in `RUNNING` for ~5s with nothing in it. That used to power the amp up for a whole idle window: on Wohnzimmer every `Amp on`/`Amp off` pair in ten days of log sat exactly `IDLE` seconds apart, several times a day, each lined up with a reconnect after a WiFi roam or a timed-out time sync rather than with anyone listening. **Nothing distinguishes the two cases at the moment they start** — same sink state, same uncorked Snapcast sink-input, and `pactl`'s JSON reports `null` for `buffer_latency`/`sink_latency`, so there is no data-flow counter to read. Only the following five seconds differ, so certainty up front is unbuyable except with an on-delay, and an on-delay costs the start of every track to avoid a power-up that happens a handful of times a day. Hence `AMP_TRIGGER_CONFIRM_SECONDS` (default 8) resolves the doubt *afterwards* instead; keep it above snapclient's 5s. Two things that look like fixes are not: snapclient's 5000ms is a hardcoded literal in the binary, not a `--player pulse:` option (which offers only `buffer_time`, `server` and `property`), and peak-level detection on the sink monitor — the one signal that would discriminate immediately — means a `parec` running on a Pi Zero 2 W for the sake of a relay.
- **A stopped MPD still holds the sink RUNNING.** MPD keeps its PulseAudio stream open and uncorked
  after playback stops, so the sink stays `RUNNING` with silence in it and the idle window never
  starts counting. On Wohnzimmer that pinned the amp on for seven hours, straight through a
  `POST /stop` that really did leave MPD in `state: stop` (2026-12-14); `disableoutput 0` dropped the
  sink to `IDLE` at once, which is what identified it. So the sink state is trusted on its own only
  while MPD reports `play`; otherwise some *other* uncorked, unmuted stream on that sink has to
  account for it. Muted counts as silent, since `audio-priority` mutes the local snapclient while a
  higher-priority source plays. An MPD that does not answer counts as playing, so a restarting
  renderer never cuts the amp mid-track, and the second `pactl` call only happens when MPD is not
  playing — UPnP playback short-circuits on the MPD query.

- **A GPIO line is only held while a process holds it**, and on release the pin keeps its last driven value rather than reverting (verified on pinctrl-bcm2835). So one long-lived `gpioset` child holds the level, switching level means killing that child before starting the replacement, and the exit trap drives the line low *before* releasing it. Hardware that reverts to input instead also ends up off, since the relay needs an asserted pin to close.
- **Switching on is immediate; switching off has two speeds.** The pin goes high on the first poll that sees playback, so nothing audible is ever lost. An on-period becomes `confirmed` once `CONFIRM` seconds of *uninterrupted* playback have backed it up — `first_play` tracks the start of the current run and any silent poll resets it. While unconfirmed the pin drops at the first poll with no playback, which is what cuts a reconnect blip down to a few seconds of amp. Once confirmed the one-sided hysteresis takes over and only `last_play` matters, so the pin drops after a full `AMP_TRIGGER_IDLE_SECONDS` window with no playback and gaps between tracks never cycle the relay. Real audio shorter than `CONFIRM` still plays — a doorbell chime gets the short tail instead of the long one. The two off paths log differently (`idle …s` vs `playback stopped before …s — unconfirmed`), which makes a blip visible in the log rather than something to infer from on/off timings.

GPIO access is opt-in through compose: `AMP_TRIGGER_DEVICE=/dev/gpiochip0:/dev/gpiochip0` under `devices:` (which also grants the cgroup permission for the chip's dynamic major), defaulting to a no-op `/dev/null:/dev/null` mapping so hosts without a relay are unaffected. Wired hosts so far: `.201`.

### Service script conventions

- Shebang is `#!/command/with-contenv bash` (s6 env injection) with `set -euo pipefail`.
- Disabled services (`ENABLE_*` != 1) `exec sleep infinity` instead of exiting, so s6 doesn't restart-loop them.
- Every audio client waits for the pulse socket plus a successful `pactl info` before `exec`ing the real process.
- `pulse-sink-watch` is the recovery loop for USB DACs that appear late or reconnect: it reloads the ALSA sink, re-creates the mono remap, resets the default sink, and moves orphaned sink-inputs back to `audio_output`. Related host-side piece: the compose file bind-mounts `/dev/snd` and allows char device major 116 (`device_cgroup_rules`) so new sound nodes stay visible without recreating the container.
- `snapclient-name` pushes the friendly name to the snapserver's JSON-RPC control port (1705) in an endless retry loop, since snapclient itself only sends a hostID.

### Health check

`rootfs/usr/local/bin/homophony-healthcheck` is the image `HEALTHCHECK` (30s interval, 25s timeout, 90s start-period, 3 retries). It probes each **enabled** service functionally, gated on the same `ENABLE_*` env the run scripts use.

Checks are either **hard** (broken now, and a restart clears it — reported immediately) or **soft** (things with their own recovery loop — reported only after failing continuously for `HEALTHCHECK_TOLERANCE_SECONDS`, default 600). Soft state is one file per check under `/run/homophony/health`, so a restart starts every window fresh and the failure that caused a restart cannot instantly re-trip it. A healthy run with a soft check mid-window prints `healthy (watching: …)`.

- hard: `pactl info`; a `nameserver` line in `/etc/resolv.conf`; s6 `up` for snapclient/spotifyd(-multiroom)/room-volume/control; the MPD greeting on 6600/6601; the DBus session-socket(s) when MPRIS is on; in server mode a real `Server.GetRPCVersion` JSON-RPC round trip on the control port.
- soft: the `audio_output` sink existing (skipped when `ALSA_SINK=auto`, which has no fixed sink); snapclient holding an established connection to its stream port; resolving `HEALTHCHECK_DNS_NAME` (defaults to a Spotify endpoint when Spotify is on, `none` skips it).

Two rules worth preserving when editing it. **Never probe a port by connecting to it** unless the connection is a real protocol exchange: a bare connect to snapserver's stream port registers as a client session and logs an error every interval, so LISTEN state is read out of `/proc/net/tcp` instead (snapserver's stream/http ports, upmpdcli's 49149/49150). And **keep the probe timeouts summing to less than the `HEALTHCHECK` timeout** — if Docker cuts the check short that counts as a failure and bypasses the tolerance windows entirely.

An empty `/etc/resolv.conf` is a hard failure because it is exactly what a container that started before the host's DNS was configured is left holding — it never repairs itself, a restart does fix it, and meanwhile snapcast keeps working (`SNAPSERVER` is usually an IP) while Spotify and UPnP are dead, which makes it very easy to miss.

The compose files add an `autoheal=true` label plus a `willfarrell/autoheal` companion container (Docker does not restart on health alone); keep both compose files in sync.

### Host-side USB DAC watchdog (Raspberry Pi endpoints)

`host/` is the one part of this repo that is **not** in the image: it installs onto the Pi hosts
themselves. It exists because a USB DAC that falls off the bus is a fault the container cannot reach.
When the hub disables the port (`usb usb1-port1: disabled by hub (EMI?)` → `USB disconnect` →
`attempt power cycle`) the card is gone from ALSA for the rest of the boot, `module-alsa-sink` can
never load, PulseAudio falls back to `auto_null`, and `pulse-sink-watch` has nothing to rebuild. No
container restart fixes it, so the autoheal restart that the health check eventually triggers just
loops. `/sys` is read-only in the container, so the port can only be driven from the host.

`homophony-usb-dac-watchdog` is a systemd timer (once a minute) that watches for the ALSA card named
by `ALSA_SINK` in `.env` — one source of truth, overridable via `CARD=` in
`/etc/default/homophony-usb-dac-watchdog` — and escalates only while it is missing:

1. after `RESET_AFTER` ticks, write `0` to the port's sysfs `disable` attribute, forcing a
   re-enumeration without touching the driver;
2. after `REBOOT_AFTER` ticks, reboot (`ALLOW_REBOOT=0` disables this).

**Never unbind/bind `dwc_otg`** to force re-enumeration on these Pis. The rebind path is broken:
`dwc_otg_driver_probe` fails and its error path calls `dwc_otg_driver_remove` on a half-initialised
device, which oopses the kernel and takes USB down completely until a reboot anyway.

Reboots are guarded three ways, and the third one matters most:

- `REBOOT_MIN_INTERVAL` (default 1h) — minimum spacing.
- `REBOOT_MAX` (default 2) consecutive reboots that failed to bring the card back, after which it
  only logs. This resets when the card is seen, so it bounds a DAC that is **gone for good**.
- `REBOOT_MAX_PER_WINDOW` (default 3) per `REBOOT_WINDOW` (default 24h), counted across the card
  coming and going and never reset by it. This is what bounds an **intermittent** DAC. `REBOOT_MAX`
  cannot: each reappearance clears it, leaving only `REBOOT_MIN_INTERVAL` between reboots — one an
  hour forever. A flaky DAC is intermittent by nature, so without this ceiling the watchdog turns a
  hardware fault into an indefinite hourly reboot cycle. Set it to `0` to disable rebooting entirely.

`DRY_RUN=1` logs the decisions and changes nothing.

Install with `sudo host/install-usb-dac-watchdog.sh` on a Pi. Not for the x86 server, which plays out
of onboard analog and has no USB DAC to lose. On `.201` the DAC is I2S rather than USB, so the port
re-enable is a no-op there and only the reboot fallback can apply.

The matching container-side piece is in the health check: the card named by `ALSA_SINK` missing is
reported as its own soft condition (`ALSA card X absent from the host`) rather than as
`no audio_output sink`, because the two want you looking in different places. Note `/proc/asound`
inside the container is the container's own procfs and never lists the host's cards — the card list
has to come through `/dev/snd`, which is what `aplay -l` reads.

### Host-side WiFi watchdog (Raspberry Pi endpoints)

The dominant outage on the Pi endpoints is **not audio, it is WiFi**. The Broadcom SDIO firmware
traps and the driver halts for good:

```
brcmfmac: brcmf_sdio_hostmail: unexpected NAKHANDLED!
brcmfmac: brcmf_sdio_dpc: failed backplane access over SDIO, halting operation
brcmfmac: brcmf_sdio_checkdied: firmware trap in dongle
NetworkManager: device (wlan0): state change: activated -> unmanaged
                (reason 'unmanaged-link-not-init', managed-type: 'removed')
```

`wlan0` is **removed**, not disconnected, and nothing re-creates it. The host keeps running with no
network until someone reboots — observed at nearly three days on Schlafzimmer (2026-10-06). Both
observed traps landed in the same second as a roam between the router's radio
(`34:E1:A9:65:8A:58`) and the repeater at `.2` (`00:7A:A4:D5:80:71`).

`homophony-wifi-watchdog` is a systemd timer (once a minute) that checks four things about the link
itself, cheapest first — the interface exists in `/sys`, NetworkManager calls it `connected`, a
default route exists, and the gateway answers a ping — and escalates **once per threshold**, never
every tick:

1. `RELOAD_AFTER` — reload the brcmfmac modules, which re-creates the interface.
2. `UNPIN_AFTER` — clear any BSSID pin, in case the pinned AP is simply gone.
3. `REBOOT_AFTER` — reboot, under the same two-tier guard as the DAC watchdog
   (`REBOOT_MIN_INTERVAL` plus the rolling `REBOOT_MAX_PER_WINDOW`).

**A fifth check covers a second, much quieter fault, and has its own ladder.** The AP rekeys the
group key every ten minutes, and brcmfmac now and then fails to install the new one
(`nl80211: kernel reports: key addition failed` → `WPA: Failed to set GTK to the driver`). The GTK
encrypts group-addressed frames and nothing else, so the station keeps sending and receiving unicast
perfectly and goes deaf to inbound multicast and broadcast — and afterwards *no group-rekey line of
any kind appears again*, success or failure, so it stays deaf for hours without another word in the
log. All four checks above pass throughout, because all four are unicast; snapcast plays on and the
snapserver still lists the client as `connected`; the only symptom is that the room vanishes from
UPnP and Spotify discovery, since no SSDP `M-SEARCH` and no mDNS query ever reaches it. Observed on
Schlafzimmer four times in nine days and on Wohnzimmer six times in one afternoon
(2026-10-25/11-01). So `MCAST_REASSOC_AFTER` ticks with no inbound group traffic re-associate
`wlan0`, which installs a fresh GTK, and only if that fails does `MCAST_RELOAD_AFTER` reload the
driver. It never reboots for this: a room missing from discovery does not warrant one, and
re-associating has always been enough.

Three things to keep in mind when editing it:

- **Unload order matters.** `brcmfmac_cyw` holds `brcmfmac` on current Pi kernels, so the holder
  comes out first and loading walks the list in reverse. `MODULES` encodes that order.
- **`iw` and `wpa_cli` are not installed** on these hosts, and `modprobe` is not on a login shell's
  PATH. Detection goes through `nmcli` and `/sys/class/net`, and the script sets its own PATH.
- **How inbound multicast is counted, and why not the obvious ways.** `IpExt InMcastPkts` plus
  `InBcastPkts` from `/proc/net/netstat`, sampled once per tick: it costs nothing, uses the whole
  minute between ticks as its window, and counts *all* group traffic rather than one group's. It
  counts the netns rather than one interface, which is exact enough on a WiFi-only endpoint whose
  only other interfaces are `lo` and a down `docker0`, and it excludes our own looped-back
  multicast, which is what makes a zero mean anything. Do not reach for
  `/sys/class/net/wlan0/statistics/multicast` — brcmfmac does not maintain it, and `.201` reported a
  flat `0` while plainly receiving. A root `AF_PACKET` sniff counting group-addressed frames from
  other MACs also works and is the right tool for a one-off diagnosis (20–80 frames per 15s when
  healthy, with the AP's own MAC as a floor), but it is too much machinery for a once-a-minute timer.
  A UDP socket joined to the SSDP group on `:1900` is *safe* despite sharing the netns with the
  container's upmpdcli — measured on `.202`, a `SO_REUSEPORT` listener and upmpdcli each received all
  10 of 10 `M-SEARCH`es, so the kernel fans multicast out to every socket in the group rather than
  picking one — but it only hears that one group and leans on other devices' announcement cadence.

`pin-wifi-bssid.sh` pins `wlan0` to one BSSID, which is *preventive* where the watchdog is
*reactive*: the watchdog turns a multi-day blackout into a ~5 minute blip, the pin removes the
association churn the traps ride in on. The evidence for that churn, from Wohnzimmer on 2026-10-06:

```
15:00:52  DISCONNECTED from 34:e1:a9:65:8a:58 (router)
15:00:52  Associated with 00:7a:a4:d5:80:71 (repeater)   freq 2412   <- channel 1
15:00:56  DISCONNECTED from repeater, reason=8
15:00:57  Trying to associate with 34:e1:a9:65:8a:58     freq 2462   <- channel 11
15:00:57  Associated with router
15:00:57  brcmfmac: failed backplane access over SDIO, halting operation
```

Router -> repeater -> router in five seconds, across a channel change, and the firmware died on the
third association. Schlafzimmer's trap likewise landed in the same second as a `CTRL-EVENT-CONNECTED`.
The Pis are stationary, so roaming buys them nothing. Note `nmcli` currently reports both APs on
channel 11, but at crash time the repeater was on channel 1 -- a roam there meant a channel switch.

Two traps for a cause is suggestive, not proven, and the watchdog recovers the host whatever the
cause, so the pin is optional hardening rather than the fix.

It re-associates via `systemd-run` rather than inline, because over SSH the link drop would otherwise
kill `nmcli` halfway. **The pin depends on the watchdog being installed**: step 2 above is what stops
a hard pin stranding a headless box if the pinned AP ever disappears. Do not pin a host that has no
watchdog.

**Choosing the BSSID is the hard part, and automatic selection is not trustworthy here.** A scan
taken while associated over-reports the AP you are on and under-reports its neighbours, so a
single-scan "strongest" just re-picks the current AP -- which is the one you may be trying to leave.
Worse, *while a pin is in place the alternatives often do not appear in a scan at all*, so the pin
has to come off before anything can be measured. `--best` therefore takes the best of `SCANS`
rescans per BSSID and additionally requires `MARGIN` before switching away from the current AP, and
it prints what it measured -- treat its answer as a suggestion and sanity-check it against readings
taken with no pin set.

NetworkManager owns the config on these hosts even though `/etc/netplan/90-NM-*.yaml` exists — the
`netplan` CLI is not installed and NM *writes* those files, so `nmcli` is the source of truth and
does persist.

### Runtime constraints

The container relies on host networking (mDNS/SSDP discovery for Spotify and UPnP breaks without it), the `/dev/snd` bind mount, and `group_add: ${AUDIO_GID}` matching the host's `audio` group.

The Dockerfile's final `RUN` greps spotifyd/snapclient/mpd help output to assert PulseAudio backend support — when bumping the Alpine version or packages, these checks catch packages built without pulse.
