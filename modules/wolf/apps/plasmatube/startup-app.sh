#!/bin/bash
# Started by base-app's /opt/gow/startup.sh for every streaming session.
#
# Wolf has already created a virtual Wayland display and exported
# WAYLAND_DISPLAY/PULSE_SERVER; the per-client home directory is mounted at
# /home/retro, so PlasmaTube's state (added source, subscriptions, history) is
# per Moonlight client and survives sessions.
#
# It has no config file to preseed reliably (KConfig state), so on first start
# each client adds the source once:
#   Add Invidious Source -> type the instance URL in the search field -> tap the
#   "Custom Server" entry (https://invidious.internal.<domain> on elserver).
#
# If it exits immediately, its output is kept in the profile directory (see the
# wrapper below), i.e. `dataDir/profile_data/<client>/PlasmaTube/.plasmatube-launch.log`
# on the host.
set -e

source /opt/gow/bash-lib/utils.sh
source /opt/gow/launch-comp.sh

plasmatube_bin="$(command -v plasmatube || true)"
if [ -z "$plasmatube_bin" ]; then
  gow_log "[PlasmaTube] No plasmatube binary found in this image"
  exit 1
fi

gow_log "[PlasmaTube] Starting ${plasmatube_bin}"

# launch-comp.sh appends `&& killall sway` to the app command, so only a
# successful app exit would end the session; Wolf also removes the app container
# (and with it `docker logs`) once the stream ends. This wrapper therefore stops
# Sway whatever the exit status is and keeps a bounded copy of the app's output
# in $HOME, which is the persisted per-client profile directory.
export WOLF_APP_BIN="$plasmatube_bin"
export WOLF_APP_NAME="plasmatube"
wrapper=/tmp/launch-app
cat > "$wrapper" <<'EOF'
#!/bin/bash
log="$HOME/.${WOLF_APP_NAME}-launch.log"
if [ -f "$log" ] && [ "$(stat -c %s "$log")" -gt 2000000 ]; then
  mv -f "$log" "$log.old"
fi
"$WOLF_APP_BIN" "$@" 2>&1 | tee -a "$log"
status=${PIPESTATUS[0]}
echo "[$(date +'%Y-%m-%d %H:%M:%S')] [$WOLF_APP_NAME] exited with status $status, stopping Sway"
killall sway
EOF
chmod +x "$wrapper"

launcher "$wrapper"
