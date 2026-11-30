#!/bin/bash
# Started by base-app's /opt/gow/startup.sh for every streaming session.
#
# Wolf has already created a virtual Wayland display and exported
# WAYLAND_DISPLAY/PULSE_SERVER; the per-client home directory is mounted at
# /home/retro (so the Chromium profile persists across sessions).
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

# `launcher` (base-app) wraps the command in Sway when RUN_SWAY is set: Wolf's
# own compositor has no XWayland, and a real compositor in between handles
# Chromium's popups/fullscreen/multi-window behaviour much better.
#
# It is launched through a small wrapper instead of directly: launch-comp.sh
# appends `&& killall sway` to the app command, so only a *successful* app exit
# ends the session. A crashed or killed browser would leave Sway's empty desktop
# (waybar only, no way to start the browser again except the kitty terminal). The
# wrapper stops Sway whatever the exit status, so Moonlight returns to the app
# list and the browser can just be started again.
wrapper=/tmp/launch-chromium
cat > "$wrapper" <<EOF
#!/bin/bash
"$chromium_bin" \\
  --ozone-platform=wayland \\
  --no-sandbox \\
  --password-store=basic \\
  --no-first-run \\
  --no-default-browser-check \\
  --enable-logging=stderr
status=\$?
echo "[\$(date +'%Y-%m-%d %H:%M:%S')] [Chromium] exited with status \$status, stopping Sway"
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
#                             `docker logs WolfChromium_<session>`
#
# If the stream shows Sway's empty desktop (waybar at the top) instead of a
# window, the browser exited: read `docker logs <container>` for the reason.
# A browser that starts but paints a black window is usually a GPU problem —
# try adding `--disable-gpu` here to confirm.
#
# /dev/shm is the host's (the Wolf app container runs with IpcMode=host), so
# Chromium's shared memory works without --disable-dev-shm-usage.
launcher "$wrapper"
