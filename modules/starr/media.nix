{
  config,
  lib,
  ...
}:
let
  cfg = config.mares.starr;

  # Directories that more than one service writes to: the library roots that
  # Sonarr/Radarr import into and that SABnzbd's categories unpack into (see
  # sabnzbd/config.nix), plus the download directories in between.
  #
  # They all belong to the shared `starr` group, and the services run with
  # `UMask = 0002` (see the per-service units), but neither of those alone is
  # enough: whichever process creates a directory owns it, and with the default
  # umask 022 it gets mode 0755, i.e. the group can read but not write. That is
  # how one show's `Season N` folder ended up unwritable for Sonarr
  # (`UnauthorizedAccessException: Access to the path '…/Season 3' is denied`,
  # retried every minute forever) while the rest of the library imported fine:
  # SABnzbd had created the folder, Sonarr was not its owner and the group had
  # no write bit.
  #
  # Setgid on the roots (`2775`) fixes that class of failure, because every
  # directory created below inherits the `starr` group; the group write bit
  # then makes it writable for all of them. `root` as owner keeps one app from
  # being handed the shared root.
  #
  # This pins the roots only — it does not recurse into a library of terabytes.
  # Existing entries are repaired once by hand, e.g.
  #   for d in /media/Serien /media/Filme …; do
  #     chgrp -R starr "$d"; chmod -R g+rwX "$d"
  #     find "$d" -type d -exec chmod g+s {} +
  #   done
  libraryRoots = [
    "/media/Antu"
    "/media/Filme"
    "/media/Filme Antú"
    "/media/Serien"
    "/media/Serien Antú"
  ];

  downloadRoots = [
    "/media/usenet/complete"
    "/media/usenet/incomplete"
  ];

  mediaRoots = libraryRoots ++ downloadRoots;
in
{
  config = lib.mkIf cfg.enable {
    # A unit rather than `systemd.tmpfiles.rules` on purpose: tmpfiles creates
    # missing paths, so if the `/media` ZFS dataset failed to mount (it is
    # `nofail`) tmpfiles would quietly build the tree on the root dataset and
    # the arrs would import a whole library onto the wrong filesystem. The unit
    # only adjusts directories that already exist below a real mount, and
    # leaves the mount alone otherwise.
    systemd.services.starr-media-permissions = {
      description = "Make the shared /media roots group-writable for the starr services";
      wantedBy = [ "multi-user.target" ];
      # `After` rather than `RequiresMountsFor`: the dataset is `nofail`, so a
      # required-but-failed mount would mark this unit failed (and page through
      # the `systemd unit failed` alert) instead of just skipping it. The
      # condition already covers that case.
      after = [ "media.mount" ];
      unitConfig.ConditionPathIsMountPoint = [ "/media" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        for dir in ${lib.escapeShellArgs mediaRoots}; do
          [ -d "$dir" ] || continue
          chgrp ${lib.escapeShellArg cfg.group} "$dir"
          chmod 2775 "$dir"
        done
      '';
    };
  };
}
