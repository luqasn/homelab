{
  config,
  lib,
  ...
}:
let
  cfg = config.mares.starr;
  utils = import ../../../lib {
    inherit config;
    inherit lib;
  };
in
{
  config = lib.mkIf (cfg.enable && cfg.sabnzbd.enable) {

    services.sabnzbd = {
      enable = true;
      group = cfg.group;
    };

    services.nginx.virtualHosts."sabnzbd.${config.common.internalDomain}" = utils.mkVirtualHost {
      port = 8080;
      internal = true;
    };

    systemd.services.sabnzbd = {
      # Same umask reason as sonarr.nix: SABnzbd unpacks completed downloads
      # into the library tree (its categories point at /media/Serien, …), so
      # the group must be able to write what it creates — and vice versa.
      serviceConfig.UMask = lib.mkForce "0002";

      wants = [
        "sops-nix.service"
      ];

      after = [
        "sops-nix.service"
      ];
    };
  };
}
