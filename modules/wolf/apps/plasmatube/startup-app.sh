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
set -e

source /opt/gow/bash-lib/utils.sh
source /opt/gow/launch-comp.sh

plasmatube_bin="$(command -v plasmatube || true)"
if [ -z "$plasmatube_bin" ]; then
  gow_log "[PlasmaTube] No plasmatube binary found in this image"
  exit 1
fi

gow_log "[PlasmaTube] Starting ${plasmatube_bin}"

# Same wrapper as the Chromium app: launch-comp.sh appends `&& killall sway` to
# the app command, so only a successful app exit would end the session. Stop Sway
# whatever PlasmaTube's exit status is, so Moonlight returns to the app list and
# the app can simply be started again.
wrapper=/tmp/launch-plasmatube
cat > "$wrapper" <<EOF
#!/bin/bash
"${plasmatube_bin}"
status=\$?
echo "[\$(date +'%Y-%m-%d %H:%M:%S')] [PlasmaTube] exited with status \$status, stopping Sway"
killall sway
EOF
chmod +x "$wrapper"

launcher "$wrapper"
