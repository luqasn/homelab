#!/usr/bin/env python3
"""Render Wolf's runtime config from the Nix-generated baseline.

Wolf *owns* its config file at runtime: pairing a Moonlight client (or changing
per-client settings through the Wolf UI/API) rewrites the whole TOML file. But
the apps, the hostname and the GStreamer pipelines are managed declaratively in
modules/wolf.nix.

This script merges both at Wolf start-up (it runs as the `preStart` of
docker-wolf.service, i.e. before the container starts, so nothing else touches
the file concurrently):

  * hostname, config_version, profiles and gstreamer are taken from the
    generated baseline, so changes under modules/wolf/ apply on the next
    `nixos-rebuild switch` (or `clan machines update`);
  * `uuid` and `paired_clients` are carried over from the file on disk, so
    already-paired clients and their settings survive restarts and deploys.

Usage: seed-config.py <generated.toml> <config.toml>
"""

import os
import sys
import tomllib
import uuid

import tomli_w

generated_path, target_path = sys.argv[1], sys.argv[2]

with open(generated_path, "rb") as generated_file:
    new_config = tomllib.load(generated_file)

existing_config = {}
if os.path.exists(target_path):
    try:
        with open(target_path, "rb") as target_file:
            existing_config = tomllib.load(target_file)
    except (OSError, tomllib.TOMLDecodeError) as error:
        # A corrupt file is not fatal: Wolf regenerates everything it can. The
        # only loss is the pairing table, which has to be re-paired anyway.
        print(f"warning: ignoring unreadable {target_path}: {error}", file=sys.stderr)

# Moonlight identifies a host by this UUID; keeping it stable means clients do
# not treat the host as a different machine after a config regeneration.
new_config["uuid"] = existing_config.get("uuid") or str(uuid.uuid4())
new_config["paired_clients"] = existing_config.get("paired_clients", [])

if existing_config.get("config_version") not in (None, new_config.get("config_version")):
    print(
        f"warning: {target_path} is written for config_version "
        f"{existing_config.get('config_version')} but the generated baseline uses "
        f"{new_config.get('config_version')}; Wolf will migrate it on start "
        "(pairings and apps are kept, gstreamer pipelines reset to the image's "
        "defaults). Bump wolf.configVersion / re-sync modules/wolf/config.v7.toml.",
        file=sys.stderr,
    )

os.makedirs(os.path.dirname(target_path), exist_ok=True)
tmp_path = f"{target_path}.tmp"
with open(tmp_path, "wb") as target_file:
    tomli_w.dump(new_config, target_file)
# Atomic replace: Wolf reads the file on start, a half-written file would make
# it fall back to the built-in defaults and lose the pairing table.
os.replace(tmp_path, target_path)
