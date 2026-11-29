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

# Every streaming session is a fresh container (so a new hostname), but
# $HOME/.config/chromium is the persisted profile. If the previous session was
# torn down while Chromium was running, it left its process-singleton lock
# behind; Chromium then refuses to start ("The profile appears to be in use by
# another Computer") and Sway keeps showing an empty desktop. Only one Chromium
# runs against this profile at a time, so clearing the lock is safe.
rm -f "$HOME/.config/chromium/SingletonLock" \
      "$HOME/.config/chromium/SingletonSocket" \
      "$HOME/.config/chromium/SingletonCookie"

# `launcher` (base-app) wraps the command in Sway when RUN_SWAY is set: Wolf's
# own compositor has no XWayland, and a real compositor in between handles
# Chromium's popups/fullscreen/multi-window behaviour much better.
#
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
launcher "$chromium_bin" \
  --ozone-platform=wayland \
  --no-sandbox \
  --password-store=basic \
  --no-first-run \
  --no-default-browser-check \
  --enable-logging=stderr
