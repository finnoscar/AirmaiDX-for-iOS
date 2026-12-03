#!/usr/bin/env python3
"""Standalone USB bridge for a confirmed ADX or HDX controller on Linux."""
from contextlib import ExitStack
from pathlib import Path
import argparse
import os
import re
import selectors
import signal
import sys
import termios
import time

from linux_ports import Buttons, find_cabinet, open_node, read, serial_port, write
from protocol import (ADX_TOUCH, BUTTONS, HDX_LIGHTS, HDX_TOUCH, LEDReplies, LIGHTS_OFF,
                      START_TOUCH, STREAM_REQUEST, SysExReader, TouchReader,
                      led_frame, sysex, valid_light)

HOST_LEASE = 1.5
INPUT_HEARTBEAT = 0.075
TOUCH_STALE = 0.2


class Bridge:
    """Protocol state independent of the Linux file descriptors."""

    def __init__(self, kind, send_midi, send_touch, send_lights=None):
        self.kind = kind
        self.send_midi = send_midi
        self.send_touch = send_touch
        self.send_lights = send_lights
        self.midi_parser = SysExReader()
        self.touch_parser = TouchReader(kind)
        self.led_parser = LEDReplies()
        self.lease_until = 0
        self.last_start = None
        self.latest_touch = None
        self.touch_received = 0
        self.touch_sent = 0
        self.buttons = 0
        self.buttons_sent = 0
        self.led_state = "idle"
        self.led_deadline = 0

    def phone(self, chunk, now):
        for kind, payload in self.midi_parser.feed(chunk):
            if kind == START_TOUCH and not payload:
                if not self.active(now):
                    self.end()
                    self.lease_until = now + HOST_LEASE
                    self.start_touch(now)
                    if self.send_lights:
                        self.send_lights(led_frame(b"\xf0"))
                        self.led_state = "probing"
                        self.led_deadline = now + 1
                else:
                    self.lease_until = now + HOST_LEASE
            elif (kind == HDX_LIGHTS and self.active(now) and self.led_state == "ready"
                  and valid_light(payload)):
                self.send_lights(led_frame(payload))

    def touch(self, chunk, now):
        for frame in self.touch_parser.feed(chunk):
            if not self.active(now):
                continue
            # The high bits in an HDX group are status, not extra touches.
            changed = self.latest_touch is None or any((a ^ b) & 31 for a, b in zip(frame[1:8], self.latest_touch[1:8]))
            self.latest_touch = frame
            self.touch_received = now
            if changed:
                self.publish_touch(now)
                if not self.buttons_sent:
                    self.publish_buttons(now)

    def light_reply(self, chunk, now):
        for reply in self.led_parser.feed(chunk):
            if not self.active(now) or now >= self.led_deadline or len(reply) < 6:
                continue
            if self.led_state == "probing" and reply[4] == 0xf0 and reply[6:].startswith(b"15070-04"):
                self.send_lights(led_frame(b"\x10"))
                self.led_state = "resetting"
                self.led_deadline = now + 1
            elif self.led_state == "resetting" and reply[4] == 0x10:
                self.led_state = "ready"
                self.lights_off()

    def key_state(self, state, now):
        if state != self.buttons:
            self.buttons = state & 0x1ff
            if self.active(now) and self.latest_touch is not None:
                self.publish_buttons(now)

    def tick(self, now):
        if not self.active(now):
            if self.lease_until:
                self.end()
            return
        if self.led_state in ("probing", "resetting") and now >= self.led_deadline:
            self.led_state = "unavailable"
        if self.latest_touch is not None and now - self.touch_received <= TOUCH_STALE:
            if now - self.touch_sent >= INPUT_HEARTBEAT:
                self.publish_touch(now)
        else:
            self.latest_touch = None
            if self.last_start is None or now - self.last_start >= 2:
                self.start_touch(now)
        if self.buttons_sent and now - self.buttons_sent >= INPUT_HEARTBEAT:
            self.publish_buttons(now)

    def active(self, now):
        return now < self.lease_until

    def start_touch(self, now):
        self.send_touch(STREAM_REQUEST)
        self.last_start = now

    def publish_touch(self, now):
        self.send_midi(sysex(self.kind, self.latest_touch))
        self.touch_sent = now

    def publish_buttons(self, now):
        self.send_midi(sysex(BUTTONS, self.buttons.to_bytes(2, "little")))
        self.buttons_sent = now

    def lights_off(self):
        for command in LIGHTS_OFF:
            self.send_lights(led_frame(command))

    def end(self):
        ready = self.led_state == "ready"
        self.led_state = "idle"
        self.lease_until = 0
        self.last_start = None
        self.latest_touch = None
        self.buttons_sent = 0
        if ready:
            self.lights_off()


def midi_path():
    card = Path("/proc/asound/AirmaiCabinet").resolve()
    number = re.fullmatch(r"card(\d+)", card.name)
    return Path("/dev/snd") / f"midiC{number[1]}D0" if number else None


def run_session(cabinet, midi, stopping):
    baud = termios.B9600 if cabinet.kind == HDX_TOUCH else termios.B115200
    with ExitStack() as stack, selectors.DefaultSelector() as inputs:
        midi_fd = stack.enter_context(open_node(midi, os.O_RDWR))
        touch_fd = stack.enter_context(serial_port(cabinet.touch, baud))
        led_fd = stack.enter_context(serial_port(cabinet.lights, termios.B115200)) if cabinet.lights else None
        bridge = Bridge(cabinet.kind, lambda b: write(midi_fd, b), lambda b: write(touch_fd, b),
                        None if led_fd is None else lambda b: write(led_fd, b))
        key_inputs = []
        for node in cabinet.keyboards:
            key = Buttons(stack.enter_context(open_node(node.path, os.O_RDONLY, node)))
            key_inputs.append(key)
            inputs.register(key.fd, selectors.EVENT_READ, key)
        for key in key_inputs:
            bridge.buttons |= key.state
        inputs.register(midi_fd, selectors.EVENT_READ, bridge.phone)
        inputs.register(touch_fd, selectors.EVENT_READ, bridge.touch)
        if led_fd is not None:
            inputs.register(led_fd, selectors.EVENT_READ, bridge.light_reply)
        print(f"{'HDX' if cabinet.kind == HDX_TOUCH else 'ADX'} ready: touch, "
              f"keyboard interfaces={len(key_inputs)}, HDX LED={'present' if led_fd is not None else 'absent'}", flush=True)
        try:
            while not stopping():
                for event, _ in inputs.select(0.005):
                    data, now = read(event.fd), time.monotonic()
                    if isinstance(event.data, Buttons):
                        event.data.update(data)
                        merged = 0
                        for key in key_inputs:
                            merged |= key.state
                        bridge.key_state(merged, now)
                    else:
                        event.data(data, now)
                bridge.tick(time.monotonic())
        finally:
            try:
                bridge.end()
            except OSError:
                pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--midi", type=Path, help="ALSA MIDI gadget node override")
    parser.add_argument("--list", action="store_true", help="show detected paths without opening any hardware")
    args = parser.parse_args()
    if sys.platform != "linux":
        parser.error("USB device mode requires Linux on a board with a USB device controller")
    if args.list:
        cabinet = find_cabinet()
        if cabinet is None:
            print("Waiting for one matched HDX or ADX controller")
        else:
            print("Touch:", cabinet.touch.path)
            print("Keys:", ", ".join(str(node.path) for node in cabinet.keyboards) or "none")
            print("HDX LED:", cabinet.lights.path if cabinet.lights else "none")
        print("MIDI:", args.midi or midi_path() or "not configured")
        return
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    print("Waiting for USB MIDI and a supported controller", flush=True)
    while not stopping:
        try:
            midi = args.midi or midi_path()
            cabinet = find_cabinet() if midi and midi.exists() else None
            if cabinet:
                run_session(cabinet, midi, lambda: stopping)
        except (OSError, ValueError) as problem:
            print(f"Controller unavailable: {problem}", flush=True)
        if not stopping:
            time.sleep(0.25)


if __name__ == "__main__":
    main()
