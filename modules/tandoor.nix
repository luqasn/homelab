{
  pkgs,
  lib,
  config,
  self,
  ...
}:
let
  utils = import ../lib {
    inherit config;
    inherit lib;
  };
  tandoorHttpPort = 9768;

  # nixpkgs' uv-build keeps moving ahead of the upper bound requests-hardened
  # 1.3.0 declares (currently `uv_build>=0.11.0,<0.12.0`), so its PEP 517
  # build aborts before compiling. The backend is compatible; drop the upper
  # bound until upstream/nixpkgs catches up.
  #
  # Use sed rather than substituteInPlace: the pattern contains `>` and `<`,
  # which the current stdenv turns into sed word-boundary anchors, so
  # substituteInPlace never matches. Replace the base postPatch entirely; its
  # only job is this same substitution. Match the whole `uv_build>=...`
  # requirement (not the bare `build-backend = "uv_build"` entry) so this keeps
  # working when the declared bounds change.
  requestsHardened = pkgs.python3Packages.requests-hardened.overrideAttrs (_: {
    postPatch = ''
      sed -i 's/uv_build>=[^"]*/uv_build>=0.11.0/' pyproject.toml
    '';
  });

  tandoorRecipes = pkgs.tandoor-recipes.overrideAttrs (old: {
    propagatedBuildInputs = map (
      pkg: if lib.getName pkg == "requests-hardened" then requestsHardened else pkg
    ) old.propagatedBuildInputs;
  });
in
{
    services.tandoor-recipes = {
      enable = true;
      package = tandoorRecipes;
      database.createLocally = true;
      port = tandoorHttpPort;

      extraConfig = {
        SECRET_KEY_FILE = config.sops.secrets.tandoor-secret.path;
        GUNICORN_MEDIA = "1";
        ALLOWED_HOSTS = "recipes.${config.common.internalDomain}";
        TZ = "Europe/Berlin";
      };
    };
  services.nginx.virtualHosts."recipes.${config.common.internalDomain}" = utils.mkVirtualHost {
    port = tandoorHttpPort;
    internal = true;
  };
}