{
config,
lib,
pkgs,
...
}:
let
  utils = import ../lib {
    inherit config;
    inherit lib;
  };
in
{
  # Must be at least 7 characters: freshrss-config runs
  # `cli/update-user.php --password …` on every activation, and FreshRSS
  # rejects shorter passwords when setting them
  # (FreshRSS_FormAuth::MIN_PASSWORD_LENGTH). That aborts the oneshot unit, so
  # a short password leaves freshrss-config failed after every deploy and boot.
  # Generating the value instead of prompting for it keeps it long enough and
  # stops a hand-typed password from reintroducing the failure.
  clan.core.vars.generators.freshrss-password = {
    files."pw".secret = true;

    runtimeInputs = [ pkgs.openssl ];
    script = ''
      openssl rand -base64 24 > "$out/pw"
    '';
  };

  sops.secrets.freshrss-password = {
    owner = "freshrss";
    group = "freshrss";

    # The unit script only embeds the secret's *path* and reads it once, so
    # switch-to-configuration sees no change there and never reruns
    # freshrss-config when the value changes. Restart it from the secret
    # activation instead, otherwise a rotated password leaves the unit in its
    # previous (possibly failed) state until the next reboot.
    restartUnits = [ "freshrss-config.service" ];
  };

  services.freshrss = {
    enable = true;
    defaultUser = "lucas";
    passwordFile = config.sops.secrets.freshrss-password.path;
    baseUrl = "https://rss.${config.common.internalDomain}";
    virtualHost = "rss.${config.common.internalDomain}";
  };

  services.nginx.virtualHosts."rss.${config.common.internalDomain}" = utils.mkVirtualHost {
      internal = true;
  };

}