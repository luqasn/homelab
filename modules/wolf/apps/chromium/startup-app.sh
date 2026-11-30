#!/bin/bash
# Started by base-app's /opt/gow/startup.sh for every streaming session.
#
# Wolf has already created a virtual Wayland display and exported
# WAYLAND_DISPLAY/PULSE_SERVER; the per-client home directory is mounted at
# /home/retro (so the Chromium profile persists across sessions).
#
# If the browser exits immediately, its output is kept in the profile directory
# (see the wrapper below), i.e. `dataDir/profile_data/<client>/Chromium/.chromium-launch.log`
# on the host.
set -e

source /opt/gow/bash-lib/utils.sh
source /opt/gow/launch-comp.sh

# Fedora ships the launcher as `chromium-browser` (the browser binary itself
# lives in /usr/lib64/chromium-browser). Fall back to `chromium` in case the
# package renames the wrapper again.
chromium_bin="$(command -v chromium-browser || command -v chromium || true)"
if [ -z "$chromium_bin" ]; then
  gow_log "[Chromium] No chromium binary found (looked for chromium-browser and chromium)"
  exit 1
fi

gow_log "[Chromium] Starting ${chromium_bin}"

# Wolf gives every paired Moonlight client its own app state folder (a hash of
# the client certificate), so this only touches the profile of the client that
# starts this session; concurrent clients each have their own Chromium profile.
#
# Every session is also a fresh container (and therefore a new hostname): if the
# previous session of this same client was torn down while Chromium was running,
# the profile still holds its process-singleton lock and Chromium refuses to
# start ("The profile appears to be in use by another Computer"), leaving Sway's
# empty desktop. Only one Chromium can run against a given client's profile at a
# time, so clearing the lock is safe.
rm -f "$HOME/.config/chromium/SingletonLock" \
      "$HOME/.config/chromium/SingletonSocket" \
      "$HOME/.config/chromium/SingletonCookie"

# launch-comp.sh appends `&& killall sway` to the app command, so only a
# successful app exit would end the session; Wolf also removes the app container
# (and with it `docker logs`) once the stream ends. This wrapper therefore stops
# Sway whatever the exit status is and keeps a bounded copy of the app's output
# in $HOME, which is the persisted per-client profile directory.
export WOLF_APP_BIN="$chromium_bin"
export WOLF_APP_NAME="chromium"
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

# Flags:
#   --ozone-platform=wayland  render as a native Wayland client (no XWayland)
#   --no-sandbox              Chromium's own sandbox needs privileges the Wolf
#                             app container does not get (the Docker seccomp
#                             profile blocks the namespace clone flags), so it
#                             would refuse to start. The container is the
#                             sandbox here; drop this flag and add
#                             SecurityOpt=seccomp=unconfined to base_create_json
#                             in modules/wolf.nix to run it sandboxed instead.
#   --password-store=basic    no gnome-keyring/portal in the image, otherwise
#                             Chromium blocks on a "choose password store" dialog
#   --no-first-run/--no-default-browser-check
#                             skip the first-run/default-browser prompts, the
#                             profile is per Moonlight client anyway
#   --enable-logging=stderr   Chromium failures (EGL/GPU, Wayland, profile
#                             permissions, ...) otherwise only land in a log
#                             file inside the profile; with this they show up in
#                             the launch log and `docker logs`
#
# If the stream shows Sway's empty desktop (waybar at the top) instead of a
# window, the browser exited: read the launch log for the reason. A browser that
# starts but paints a black window is usually a GPU problem — try adding
# `--disable-gpu` here to confirm.
#
# /dev/shm is the host's (the Wolf app container runs with IpcMode=host), so
# Chromium's shared memory works without --disable-dev-shm-usage.
launcher "$wrapper" \
  --ozone-platform=wayland \
  --no-sandbox \
  --password-store=basic \
  --no-first-run \
  --no-default-browser-check \
  --enable-logging=stderr
