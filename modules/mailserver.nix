{
  config,
  pkgs,
  lib,
  self,
  homelabPrivate,
  ...
}:
let
  # Semi-secret data (PII: upstream mail host) is in-tree in
  # homelab-private.nix (scrubbed on the GitHub mirror).
  private = homelabPrivate;
  mail-sync-pkg = pkgs.writeShellApplication {
    name = "mail-sync";

    runtimeInputs = [
      pkgs.imapsync
    ];

    text = ''
      IMAPSYNC_PASSWORD1=$(cat "$CREDENTIALS_DIRECTORY/pw1")
      IMAPSYNC_PASSWORD2=$(cat "$CREDENTIALS_DIRECTORY/pw2")
      export IMAPSYNC_PASSWORD1 IMAPSYNC_PASSWORD2
      imapsync --nolog --tmpdir /tmp \
        --host1 ${private.mailhost} --port1 993 --ssl1 \
        --user1 lucas@romeromail.de \
        --host2 localhost --ssl2 \
        --user2 lucas@romeromail.de \
        --folder INBOX \
        --folder Sent \
        --folder Drafts
    '';
  };
in
{
  imports = [ self.inputs.nixos-mailserver.nixosModules.mailserver ];
  # Postfix is deliberately off: mail is pulled from the upstream host by
  # mail-sync into dovecot, and nothing here sends through a local MTA.
  #
  # nixos-mailserver still attaches wants/requires to systemd.services.postfix
  # and adds postfix.service to the ACME certificate's reloadServices. With
  # services.postfix disabled that leaves a postfix.service unit fragment with
  # no ExecStart ("Unit postfix.service has a bad unit file setting"), and the
  # cert renewal's ExecStartPost
  # `systemctl try-reload-or-restart ... postfix.service` then fails before
  # enqueueing anything — leaving nginx on the old certificate even though the
  # new one was installed.
  #
  # Mask the phantom unit (a disabled unit is a symlink to /dev/null) instead
  # of rewriting reloadServices: systemctl ignores masked units for
  # try-reload-or-restart, so every service that nginx, nixos-mailserver or a
  # future module adds to reloadServices still gets reloaded.
  services.postfix.enable = lib.mkForce false;
  systemd.services.postfix.enable = lib.mkForce false;

  # nixos-mailserver 26.11 removed `mailserver.localDnsResolver` (it was only an
  # indirection for `services.kresd.enable`) and now asserts that the system has
  # a caching, recursive and DNSSEC-validating resolver. This is not cosmetic:
  # Postfix validates DANE for outgoing SMTP (`smtp_dns_support_level =
  # "dnssec"`) and needs the AD bit from the resolver it queries. The default
  # resolver here is systemd-resolved (pulled in by `networking.useNetworkd`),
  # which does no DNSSEC validation and strips AD, so DANE would silently
  # degrade to opportunistic TLS. Run unbound as the local validating resolver
  # instead: its `resolveLocalQueries` prepends 127.0.0.1 to
  # `networking.nameservers`, and with resolved disabled /etc/resolv.conf points
  # straight at unbound.
  #
  # Consequence: hostnames only the router's DNS knew (e.g. `*.fritz.box`) no
  # longer resolve on this machine — internal services here are reached via
  # public names or the `networking.hosts` entries below.
  services.unbound.enable = true;
  services.resolved.enable = false;

  users.users.postfix.group = "postfix";
  users.users.postfix.isSystemUser = true;
  users.groups.postfix = { };

  services.roundcube = {
    enable = true;
    # this is the url of the vhost, not necessarily the same as the fqdn of
    # the mailserver
    hostName = "webmail.${config.common.internalDomain}";
    extraConfig = ''
      # starttls needed for authentication, so the fqdn required to match
      # the certificate
      $config['smtp_host'] = "tls://${config.mailserver.fqdn}";
      $config['smtp_user'] = "%u";
      $config['smtp_pass'] = "%p";
      $config['imap_host'] = "ssl://${config.mailserver.fqdn}:993";
    '';
  };

  services.nginx.virtualHosts.${config.services.roundcube.hostName} = {
    enableACME = false;
    useACMEHost = "${config.common.domain}";

    listenAddresses = [
      config.common.internalIp
    ];
  };

  clan.core.vars.generators.mail-password = {
    files."mailpw".secret = true;
    runtimeInputs = [
      pkgs.mkpasswd
    ];

    prompts.pw.description = "the mail password";
    prompts.pw.type = "hidden";

    script = ''
      cat "$prompts/pw" | mkpasswd -sm bcrypt > "$out/mailpw"
    '';
  };

  mailserver = {
    enable = true;
    stateVersion = 3;
    acmeCertificateName = config.common.domain;
    fqdn = "mx.${config.common.domain}";
    domains = [ "romeromail.de" ];

    fullTextSearch = {
      enable = true;
      # index new email as they arrive
      autoIndex = true;
      #enforced = "body";
      memoryLimit = 2000;
      languages = [
        "en"
        "de"
      ];
    };

    loginAccounts = {
      "lucas@romeromail.de" = {
        hashedPasswordFile = config.clan.core.vars.generators.mail-password.files.mailpw.path;
      };
    };

  };

  systemd.services.mail-sync = {
    description = "Sync mail via imapsync";
    after = [
      "network-online.target"
      "sops-nix.service"
    ];
    wants = [
      "network-online.target"
      "sops-nix.service"
    ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${mail-sync-pkg}/bin/mail-sync";

      LoadCredential = [
        "pw1:${config.sops.secrets.mail-sync-pw1.path}"
        "pw2:${config.sops.secrets.mail-sync-pw2.path}"
      ];
      # Hardening
      DynamicUser = true;
      CapabilityBoundingSet = "";
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      NoNewPrivileges = true;
    };
  };

  systemd.timers.mail-sync = {
    description = "Run mail sync every day";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      Unit = "mail-sync.service";
    };
  };

}
