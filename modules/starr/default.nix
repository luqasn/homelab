{ ... }:
{
  imports = [
    #    ./jellyfin
    #    ./jellyseerr
    ./options.nix
    ./prowlarr.nix
    ./radarr.nix
    #    ./recyclarr
    ./sabnzbd
    ./sonarr.nix
    ./users.nix
    # Shared /media permissions (setgid roots + per-service umask).
    ./media.nix
  ];
}
