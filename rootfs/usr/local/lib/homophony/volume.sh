# Room volume: one volume and mute per room, held on the audio_output sink that
# every source in the room plays into. upmpdcli, snapclient and spotifyd are
# configured to hand their volume changes to homophony-volume instead of applying
# them to their own stream, so a change made from any of them is the room's
# volume, and the next source to play starts at it.
#
# The hooks never touch the sink themselves. upmpdcli drops to its own user,
# which cannot reach PulseAudio's root-only socket directory, so each hook only
# writes a one-line request into ROOM_VOLUME_FIFO. The room-volume service is the
# single writer: it applies requests, persists the volume, restores it onto a
# rebuilt sink, and pushes it back to snapserver and spotifyd so their apps
# show it.

ROOM_VOLUME_SINK="audio_output"
ROOM_VOLUME_STATE="/var/lib/homophony/room-volume"
ROOM_VOLUME_RUN="/run/homophony/volume"
ROOM_VOLUME_FIFO="${ROOM_VOLUME_RUN}/requests"
# A null sink that only holds a number: spotifyd's mixer (see the spotifyd run
# script), which room-volume keeps at the room volume.
ROOM_VOLUME_SPOTIFY_SINK="spotify_volume"

# ALSA_SINK=auto has no fixed audio_output sink to hold the volume.
homophony_room_volume_enabled() {
  [ "${ENABLE_ROOM_VOLUME:-1}" = "1" ] && [ "${ALSA_SINK:-default}" != "auto" ]
}

# Only a renderer that plays into the room shares its volume.
homophony_room_volume_upnp_linked() {
  homophony_room_volume_enabled && [ "${ENABLE_UPNP:-1}" = "1" ] \
    && { [ -z "${UPNP_DEVICE:-}" ] || [ "${UPNP_DEVICE}" = "${ROOM_VOLUME_SINK}" ]; }
}

# Likewise only a Spotify receiver that plays into the room.
homophony_room_volume_spotify_linked() {
  homophony_room_volume_enabled && [ "${ENABLE_SPOTIFY:-1}" = "1" ] \
    && [ "${SPOTIFYD_DEVICE:-audio_output}" = "${ROOM_VOLUME_SINK}" ]
}

# Prints "<sink index> <percent> <mute 0|1>", or fails if the sink is missing.
room_volume_read() {
  local line

  line="$(pactl --format=json list sinks 2>/dev/null | jq -r --arg sink "${ROOM_VOLUME_SINK}" '
    .[] | select(.name == $sink)
    | "\(.index) \(.volume | to_entries[0].value.value_percent | rtrimstr("%")) \(if .mute then 1 else 0 end)"')"
  [ -n "${line}" ] || return 1
  printf '%s\n' "${line}"
}

# Prints the saved "<percent> <mute>", or fails if nothing has been saved yet.
# World-readable, which is how upmpdcli's unprivileged hook reads the volume.
room_volume_saved() {
  local pct mute

  read -r pct mute 2>/dev/null <"${ROOM_VOLUME_STATE}" || return 1
  room_volume_valid "${pct}" || return 1
  printf '%s %s\n' "${pct}" "${mute:-0}"
}

room_volume_valid() {
  [[ "${1:-}" =~ ^[0-9]+$ ]] && [ "$1" -le 100 ]
}

# room_volume_near <a> <b> — equal to within the 1% that rounding through
# snapserver's or Spotify's scale can cost.
room_volume_near() {
  local diff=$(( $1 - $2 ))
  [ "${diff#-}" -le 1 ]
}
