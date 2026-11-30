# PlasmaTube as a Wolf app.
#
# PlasmaTube is a YouTube client built with Kirigami/Qt6 (it was written for
# Plasma Mobile, so its UI is touch-first and adapts to the streamed desktop).
# It talks to an Invidious or Piped instance instead of YouTube directly; on
# elserver that is the self-hosted instance from modules/invidious.nix.
#
# Wolf builds this image at activation time (systemd unit
# `wolf-plasmatube-image`), see modules/wolf.nix.
ARG BASE_APP_IMAGE=ghcr.io/games-on-whales/base-app:fedora
FROM ${BASE_APP_IMAGE}

USER root

# - plasmatube pulls in the KF6/Qt6 stack itself.
# - qt6-qtwayland: the base image runs a Wayland session (Sway) with no
#   XWayland, so a Qt app without the wayland platform plugin cannot start.
# - kf6-kdeclarative: provides the `org.kde.kquickcontrolsaddons` QML module
#   that PlasmaTube's VideoPlayer.qml imports. Fedora's plasmatube package does
#   not require it, and without it loading Main.qml fails ("Type VideoPlayer
#   unavailable") and the app exits immediately.
# - kf6-qqc2-desktop-style / breeze-icon-theme: Kirigami switches Qt Quick
#   Controls to the `org.kde.desktop` style and falls back to Breeze icons;
#   base-app has neither.
RUN dnf install -y \
        plasmatube \
        qt6-qtwayland \
        kf6-kdeclarative \
        kf6-qqc2-desktop-style \
        breeze-icon-theme \
    && dnf clean all \
    && test -x "$(command -v plasmatube)"

# Startup script for the streaming session (see the file's own comments).
COPY startup-app.sh /opt/gow/startup-app.sh
RUN chmod 0755 /opt/gow/startup-app.sh
