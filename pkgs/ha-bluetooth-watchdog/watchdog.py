#!/usr/bin/env python3
"""Restart Home Assistant when its Bluetooth scanner is stuck on a gone adapter.

A USB adapter that resets can come back under another name (hci1 as hci0).
Home Assistant keeps scanning under the old one, so it hears no BLE sensor
until it is restarted.
"""

import os
import re
import subprocess
import sys

UNIT = "home-assistant.service"
STUCK = re.compile(r"Failed to start Bluetooth: adapter '(hci\d+)' not found")
# Home Assistant retries every 30 s; fewer errors can be a reset in progress.
THRESHOLD = 3


def needs_restart(lines, adapters):
    """True when the scanner keeps asking for a name no present adapter has."""
    gone = [m.group(1) for m in map(STUCK.search, lines) if m and m.group(1) not in adapters]
    # With no adapter at all a restart would not help.
    return bool(adapters) and len(gone) >= THRESHOLD


def output(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def present_adapters():
    try:
        return set(os.listdir("/sys/class/bluetooth"))
    except FileNotFoundError:
        return set()


def main():
    # Only this run of Home Assistant: errors from before a restart don't count.
    run = output("systemctl", "show", "--property=InvocationID", "--value", UNIT).strip()
    if not run:
        return 0
    lines = output(
        "journalctl", f"_SYSTEMD_INVOCATION_ID={run}", "--since=-5min", "--output=cat"
    ).splitlines()
    if needs_restart(lines, present_adapters()):
        print("the Bluetooth adapter changed name, restarting Home Assistant", flush=True)
        subprocess.run(["systemctl", "try-restart", UNIT], check=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
