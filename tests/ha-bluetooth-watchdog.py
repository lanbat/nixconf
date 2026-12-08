"""Tests for pkgs/ha-bluetooth-watchdog; the argument is its source directory."""

import sys
import unittest

sys.path.insert(0, sys.argv.pop(1))

import watchdog  # noqa: E402

# As habluetooth logs it after the adapter re-enumerated.
STUCK = (
    "habluetooth.scanner_bleak.ScannerStartError: hci1 (6C:4C:BC:3A:A6:41): "
    "Failed to start Bluetooth: adapter 'hci1' not found; Try power cycling the Bluetooth hardware."
)


class NeedsRestart(unittest.TestCase):
    def test_scanner_stuck_on_a_name_the_adapter_left(self):
        self.assertTrue(watchdog.needs_restart([STUCK] * 3, {"hci0"}))

    def test_one_error_while_the_adapter_resets_is_left_alone(self):
        self.assertFalse(watchdog.needs_restart([STUCK], {"hci0"}))

    def test_no_adapter_at_all_is_not_a_restart_loop(self):
        self.assertFalse(watchdog.needs_restart([STUCK] * 10, set()))

    def test_the_name_is_back(self):
        self.assertFalse(watchdog.needs_restart([STUCK] * 10, {"hci1"}))

    def test_quiet_log(self):
        self.assertFalse(watchdog.needs_restart(["Home Assistant started"], {"hci0"}))


if __name__ == "__main__":
    unittest.main()
