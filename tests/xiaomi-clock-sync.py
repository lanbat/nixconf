"""Tests for pkgs/xiaomi-clock-sync; the argument is its source directory."""

import asyncio
import sys
import types
import unittest

sys.path.insert(0, sys.argv.pop(1))


class BleakError(Exception):
    pass


class FlakyClient:
    """The first connection resolves no services, as BlueZ sometimes does."""

    connections = 0
    writes = []

    def __init__(self, address, timeout):
        pass

    async def __aenter__(self):
        FlakyClient.connections += 1
        return self

    async def __aexit__(self, *exc):
        return False

    async def write_gatt_char(self, uuid, payload, response):
        if FlakyClient.connections == 1:
            raise BleakError(f"Characteristic {uuid} was not found!")
        FlakyClient.writes.append(payload)


sys.modules["bleak"] = types.SimpleNamespace(BleakClient=FlakyClient)
sys.modules["bleak.exc"] = types.SimpleNamespace(BleakError=BleakError)

import sync  # noqa: E402


class Sync(unittest.TestCase):
    def test_a_missing_characteristic_is_retried(self):
        sync.RETRY_DELAY = 0
        sync.os.environ["XIAOMI_CLOCK_DEVICES"] = "A4:C1:38:00:00:01"
        self.assertEqual(asyncio.run(sync.main()), 0)
        self.assertEqual(len(FlakyClient.writes), 1)


if __name__ == "__main__":
    unittest.main()
