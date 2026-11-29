#!/usr/bin/env python3
"""Render Wolf's config.toml from the vendored GStreamer defaults.

Build-time helper for modules/wolf.nix. It combines

  * ./config.v7.toml (Wolf's upstream default config, reduced to [gstreamer]),
  * the [[profiles]] block generated from the module options (passed as JSON so
    the Nix side does not need a TOML writer of its own),
  * hostname / config_version,

and trims Wolf's encoder candidate lists.

Why trim: Wolf advertises a codec as soon as the GStreamer element can be
instantiated, which only proves the plugin is installed, not that the GPU can
actually encode with it. A hardware encoder the driver cannot drive makes Wolf
advertise the codec, Moonlight pick it, the first frame fail with e.g.
"vah265enc: vaEndPicture: internal encoding error", and the client give up with
"lack of video traffic" while audio still plays. Emptying the list makes Wolf
log "Unable to find an HEVC encoder, disabling it" and stop announcing it, so
Moonlight negotiates a codec that works.
"""

import argparse
import json
import sys
import tomllib

import tomli_w

SOFTWARE_ENCODERS = {"x264", "x265", "aom"}

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--gstreamer", required=True, help="vendored [gstreamer] TOML")
parser.add_argument("--profiles", required=True, help="JSON file holding a `profiles` list")
parser.add_argument("--hostname", required=True)
parser.add_argument("--config-version", type=int, required=True)
parser.add_argument("--disable-hevc", action="store_true")
parser.add_argument("--disable-av1", action="store_true")
parser.add_argument("--software-only", action="store_true")
args = parser.parse_args()

with open(args.gstreamer, "rb") as gstreamer_file:
    config = tomllib.load(gstreamer_file)

with open(args.profiles, encoding="utf-8") as profiles_file:
    config["profiles"] = json.load(profiles_file)["profiles"]

config["hostname"] = args.hostname
config["config_version"] = args.config_version

video = config["gstreamer"]["video"]
for codec in ("h264", "hevc", "av1"):
    key = f"{codec}_encoders"
    encoders = video.get(key, [])
    if (codec == "hevc" and args.disable_hevc) or (codec == "av1" and args.disable_av1):
        video[key] = []
        print(f"wolf: not advertising {codec} (disabled in wolf.codecs)", file=sys.stderr)
    elif args.software_only:
        video[key] = [enc for enc in encoders if enc.get("plugin_name") in SOFTWARE_ENCODERS]
        print(
            f"wolf: {codec} encoders limited to "
            f"{[enc['plugin_name'] for enc in video[key]]} (wolf.codecs.softwareOnly)",
            file=sys.stderr,
        )

# Wolf calls h264_encoder.value() unconditionally: h264 must have a candidate.
if not video["h264_encoders"]:
    sys.exit("wolf: no usable h264 encoder left in the GStreamer config")

tomli_w.dump(config, sys.stdout.buffer)
