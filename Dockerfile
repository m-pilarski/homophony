FROM alpine:3.22

ENV PULSE_RUNTIME_PATH=/tmp/pulse
ENV PULSE_SERVER=unix:/tmp/pulse/native
ENV XDG_RUNTIME_DIR=/tmp/runtime-audio
ENV ROOM_NAME=Room
ENV MULTIROOM_NAME=Multiroom
ENV SNAPSERVER=snapserver.local
ENV ALSA_SINK=default
ENV DOWNMIX_TO_MONO=0
ENV ENABLE_SNAPCLIENT=1
ENV ENABLE_SNAPSERVER=0
ENV ENABLE_SPOTIFY=1
ENV ENABLE_UPNP=1
ENV SPOTIFY_INITIAL_VOLUME=70
ENV SPOTIFY_USE_MPRIS=1
ENV ENABLE_AUDIO_PRIORITY=1
ENV AUDIO_PRIORITY_GRACE_SECONDS=10
ENV AUDIO_PRIORITY_RESUME_SPOTIFY=0
# One volume per room: UPnP, Snapcast and Spotify volume changes all set the
# audio_output sink instead of their own stream (see room-volume).
ENV ENABLE_ROOM_VOLUME=1
# HTTP stop endpoints for Home Assistant (see homophony-control).
ENV ENABLE_CONTROL=1
ENV CONTROL_PORT=1790
# Where to announce Spotify playback changes, e.g. a Home Assistant webhook.
ENV SPOTIFY_NOTIFY_URL=
ENV DBUS_SESSION_BUS_ADDRESS=unix:path=/run/dbus/session_bus_socket
ENV DBUS_MULTIROOM_BUS_ADDRESS=unix:path=/run/dbus/session_bus_socket_multiroom
# 12V amplifier trigger relay on a GPIO line. Off by default: it needs a relay
# wired to the pin and the host's gpiochip mapped into the container.
ENV ENABLE_AMP_TRIGGER=0
ENV AMP_TRIGGER_CHIP=gpiochip0
ENV AMP_TRIGGER_GPIO=17
ENV AMP_TRIGGER_ACTIVE_LOW=0
ENV AMP_TRIGGER_IDLE_SECONDS=60
ENV AMP_TRIGGER_INTERVAL=2
ENV AMP_TRIGGER_SINK=audio_output

RUN printf '@edgecommunity https://dl-cdn.alpinelinux.org/alpine/edge/community\n' >> /etc/apk/repositories \
  && apk add --no-cache \
    alsa-utils \
    alsa-plugins-pulse \
    bash \
    ca-certificates \
    dbus \
    jq \
    libgpiod \
    mpd \
    pulseaudio \
    pulseaudio-utils \
    s6-overlay \
    snapcast-client \
    snapcast-server \
    spotifyd@edgecommunity \
    upmpdcli

COPY rootfs/ /

RUN set -eux; \
    chmod +x /etc/cont-init.d/* /etc/services.d/*/run /usr/local/bin/homophony-healthcheck /usr/local/bin/homophony-volume /usr/local/bin/homophony-control /usr/local/bin/homophony-spotify-event; \
    spotifyd --help 2>&1 | grep -Eiq 'pulseaudio'; \
    snapclient --help 2>&1 | grep -Eiq 'pulse'; \
    snapserver --version >/dev/null; \
    mpd --version 2>&1 | grep -Eiq '(^| )pulse( |$)'; \
    gpioset --version >/dev/null

# A healthy run takes well under a second. The timeout only has to cover the
# worst case where several probes each sit out their own timeout (~20s total) —
# if Docker cut the check short instead, that would count as a failure and
# bypass the script's tolerance windows for self-healing transients.
HEALTHCHECK --interval=30s --timeout=25s --start-period=90s --retries=3 \
  CMD ["/usr/local/bin/homophony-healthcheck"]

ENTRYPOINT ["/init"]
