# Chromium as a Wolf app.
#
# This is a thin layer on top of Games on Whales' `base-app` image (the image
# Wolf's own docs recommend deriving custom apps from). base-app provides the
# Sway/Gamescope plumbing, the `retro` user and `/opt/gow/startup.sh`, which
# execs `/opt/gow/startup-app.sh`; we add chromium and that launch script.
#
# Wolf builds this image at activation time (systemd unit
# `wolf-chromium-image`), see modules/wolf.nix. Build it by hand with:
#
#   docker build -t gow/chromium:fedora \
#     --build-arg BASE_APP_IMAGE=ghcr.io/games-on-whales/base-app:fedora .
ARG BASE_APP_IMAGE=ghcr.io/games-on-whales/base-app:fedora
FROM ${BASE_APP_IMAGE}

USER root

# Fedora's chromium package. It is not available in the base-app image and
# GoW does not publish a chromium image, hence this derived image. The check
# fails the build if the launcher is missing (a silently chromium-less image
# would leave every streaming session on an empty Sway desktop).
RUN dnf install -y chromium \
    && dnf clean all \
    && chromium_bin="$(command -v chromium-browser || command -v chromium)" \
    && test -n "$chromium_bin" \
    && "$chromium_bin" --version

# Startup script for the streaming session (see the file's own comments).
COPY startup-app.sh /opt/gow/startup-app.sh
RUN chmod 0755 /opt/gow/startup-app.sh
