#!/usr/bin/python3 -I
"""A stand-in for busctl, for the window tests: writes its arguments to $FAKE_BUSCTL_LOG (one JSON
list per call) and succeeds, as systemd would after making the unit."""
import json
import os
import sys

with open(os.environ.get("FAKE_BUSCTL_LOG", "/dev/null"), "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\n")
