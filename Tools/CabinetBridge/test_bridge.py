import os
from pathlib import Path
import pty
import select
import threading
import time
from tempfile import TemporaryDirectory
import tty
import unittest

from bridge import Bridge, run_session
from linux_ports import Cabinet, Node, find_cabinet
from protocol import (ADX_TOUCH, BUTTONS, HDX_LIGHTS, HDX_TOUCH, LIGHTS_OFF,
                      START_TOUCH, STREAM_REQUEST, SysExReader, led_frame, sysex)


def led_response(command, metadata=b""):
    # A response includes the status byte before the command and report bytes.
    return led_frame(bytes((0, command, 0)) + metadata)


class BridgeTests(unittest.TestCase):
    def test_live_io_loop_over_three_pseudo_terminals(self):
        fds = []

        def terminal():
            master, slave = pty.openpty()
            for fd in (master, slave):
                self.addCleanup(os.close, fd)
                fds.append(fd)
            tty.setraw(slave)
            path = Path(os.ttyname(slave))
            st = os.fstat(slave)
            return master, Node(path, path, (os.major(st.st_rdev), os.minor(st.st_rdev)))

        midi, midi_node = terminal()
        touch, touch_node = terminal()
        led, led_node = terminal()
        cabinet = Cabinet(HDX_TOUCH, touch_node, led_node, ())
        stop = threading.Event()
        errors = []
        output = {}

        def wait_for(fd, pattern):
            pending = output.get(fd, b"")
            deadline = time.monotonic() + 1
            while pattern not in pending and time.monotonic() < deadline:
                if select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
                    pending += os.read(fd, 256)
            self.assertIn(pattern, pending)
            _, _, output[fd] = pending.partition(pattern)

        def run():
            try:
                run_session(cabinet, midi_node.path, stop.is_set)
            except Exception as error:
                errors.append(error)

        thread = threading.Thread(target=run)
        thread.start()
        try:
            os.write(midi, sysex(START_TOUCH))
            wait_for(touch, STREAM_REQUEST)
            wait_for(led, led_frame(b"\xf0"))
            os.write(led, led_response(0xf0, b"15070-04"))
            wait_for(led, led_frame(b"\x10"))
            os.write(led, led_response(0x10))
            wait_for(led, led_frame(LIGHTS_OFF[1]))

            press = bytes((40, 1, 16, 0, 0, 0, 0, 0, 41))
            os.write(touch, press)
            wait_for(midi, sysex(HDX_TOUCH, press))
            command = bytes((0x31, 3, 255, 128, 208))
            os.write(midi, sysex(HDX_LIGHTS, command))
            wait_for(led, led_frame(command))
        finally:
            stop.set()
            thread.join(2)
        self.assertFalse(thread.is_alive())
        self.assertFalse(errors)
        wait_for(led, led_frame(LIGHTS_OFF[1]))

    def test_full_hdx_session_preserves_short_touch_and_turns_off_after_phone_unplug(self):
        midi, touch, led = [], [], []
        bridge = Bridge(HDX_TOUCH, midi.append, touch.append, led.append)
        start = sysex(START_TOUCH)
        bridge.phone(start[:3], 10)
        self.assertEqual(touch, [])
        bridge.phone(start[3:], 10)
        self.assertEqual(touch, [STREAM_REQUEST])
        self.assertEqual(led, [led_frame(b"\xf0")])

        command = bytes((0x31, 7, 224, 0, 128))
        bridge.phone(sysex(HDX_LIGHTS, command), 10.01)
        self.assertEqual(len(led), 1)
        bridge.light_reply(led_response(0xf0, b"15070-04"), 10.02)
        self.assertEqual(led[-1], led_frame(b"\x10"))
        bridge.light_reply(led_response(0x10), 10.03)
        self.assertEqual(led[-2:], [led_frame(c) for c in LIGHTS_OFF])

        pressed = bytes((40, 1, 0, 0, 6, 0, 0, 8, 41))
        release = b"(" + bytes(7) + b")"
        bridge.touch(b"garbage" + pressed[:4], 10.04)
        bridge.touch(pressed[4:] + release, 10.05)
        bridge.key_state(0x141, 10.06)
        decoded = list(SysExReader().feed(b"".join(midi)))
        self.assertEqual(decoded, [(HDX_TOUCH, pressed), (BUTTONS, b"\0\0"),
                                   (HDX_TOUCH, release), (BUTTONS, b"A\1")])

        bridge.phone(sysex(HDX_LIGHTS, command), 10.07)
        self.assertEqual(led[-1], led_frame(command))
        bridge.phone(sysex(HDX_LIGHTS, b"\x10"), 10.08)
        self.assertEqual(led[-1], led_frame(command))
        bridge.phone(start, 10.5)
        self.assertEqual(touch, [STREAM_REQUEST])
        bridge.tick(12.01)
        self.assertEqual(led[-2:], [led_frame(c) for c in LIGHTS_OFF])
        count = len(midi)
        bridge.touch(pressed, 12.02)
        self.assertEqual(len(midi), count)

    def test_adx_rejects_status_bits_and_does_not_repeat_stale_touch(self):
        midi, touch = [], []
        bridge = Bridge(ADX_TOUCH, midi.append, touch.append)
        bridge.phone(sysex(START_TOUCH), 10)
        bridge.touch(bytes((40, 129, 0, 0, 0, 0, 0, 0, 41)), 10.01)
        self.assertEqual(midi, [])
        valid = bytes((40, 1, 0, 0, 0, 0, 0, 0, 41))
        bridge.touch(valid, 10.02)
        bridge.tick(10.1)
        bridge.tick(10.5)
        reports = list(SysExReader().feed(b"".join(midi)))
        self.assertEqual(sum(kind == ADX_TOUCH for kind, _ in reports), 2)
        bridge.phone(sysex(START_TOUCH), 11)
        bridge.tick(12.01)
        self.assertEqual(touch, [STREAM_REQUEST, STREAM_REQUEST])

    def test_unverified_led_board_does_not_get_reset(self):
        led = []
        bridge = Bridge(HDX_TOUCH, lambda _: None, lambda _: None, led.append)
        bridge.phone(sysex(START_TOUCH), 10)
        bridge.light_reply(led_response(0xf0, b"different"), 10.1)
        bridge.tick(11.1)
        bridge.phone(sysex(HDX_LIGHTS, b"\x3c"), 11.2)
        self.assertEqual(led, [led_frame(b"\xf0")])

    def test_tables_match_sysfs_interfaces_independent_of_tty_number(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            usb = root / "bus/usb/devices"
            usb.mkdir(parents=True)
            device = root / "devices/1-2"
            device.mkdir(parents=True)
            (device / "idVendor").write_text("0ca3\n")
            (device / "idProduct").write_text("0021\n")

            def make_interface(number, cls, label=""):
                interface = device / f"1-2:1.{number}"
                interface.mkdir()
                for key, value in {"bInterfaceNumber": f"{number:02x}", "bInterfaceClass": cls,
                                   "bInterfaceSubClass": "02", "interface": label}.items():
                    (interface / key).write_text(value)
                (usb / interface.name).symlink_to(interface)
                return interface

            key = make_interface(0, "03")
            (key / "bInterfaceProtocol").write_text("01")
            touch = make_interface(4, "02", "HDX Touch channel")
            make_interface(5, "0a")
            light = make_interface(6, "02", "HDX LED channel")
            make_interface(7, "0a")
            reader = make_interface(8, "02", "HDX card reader channel")
            make_interface(9, "0a")
            for name, path, dev in (("ttyACM4", touch, "166:4"), ("ttyACM2", light, "166:2"),
                                    ("ttyACM0", reader, "166:0"), ("event8", key, "13:72")):
                group = "input" if name.startswith("event") else "tty"
                entry = root / "class" / group / name
                entry.mkdir(parents=True)
                (entry / "device").symlink_to(path)
                (entry / "dev").write_text(dev)
            selected = find_cabinet(root, Path("/dev"))
            self.assertEqual(selected.touch.path, Path("/dev/ttyACM4"))
            self.assertEqual(selected.lights.path, Path("/dev/ttyACM2"))
            self.assertEqual(selected.keyboards[0].path, Path("/dev/input/event8"))
            os.unlink(usb / "1-2:1.5")
            self.assertIsNone(find_cabinet(root, Path("/dev")))


if __name__ == "__main__":
    unittest.main()
