"""Wire formats shared by the AirmaiDX iOS test app and the wired bridge."""

HEADER = b"\x7dAMDX\x01"
START_TOUCH, HDX_TOUCH, ADX_TOUCH, HDX_LIGHTS, BUTTONS = range(1, 6)
STREAM_REQUEST = b"{STAT}"
LIGHTS_OFF = (bytes((0x32, 0, 8, 0, 0, 0, 0, 0)), b"\x3c")


def sysex(kind, payload=b""):
    if not START_TOUCH <= kind <= BUTTONS or len(payload) > 9:
        raise ValueError("invalid cabinet message")
    nibbles = bytes(n for byte in payload for n in (byte >> 4, byte & 15))
    return b"\xf0" + HEADER + bytes((kind,)) + nibbles + b"\xf7"


class SysExReader:
    def __init__(self):
        self.pending = None

    def feed(self, chunk):
        for byte in chunk:
            if byte == 0xf0:
                self.pending = bytearray()
            elif byte == 0xf7:
                message, self.pending = self.pending, None
                if not message or not message.startswith(HEADER) or len(message) < 7:
                    continue
                kind, encoded = message[6], message[7:]
                if not START_TOUCH <= kind <= BUTTONS or len(encoded) % 2 or any(n > 15 for n in encoded):
                    continue
                yield kind, bytes(encoded[i] << 4 | encoded[i + 1] for i in range(0, len(encoded), 2))
            elif byte >= 0xf8:  # MIDI realtime bytes may occur inside a SysEx frame.
                continue
            elif self.pending is not None:
                if byte >= 0x80 or len(self.pending) == 25:
                    self.pending = None
                else:
                    self.pending.append(byte)


class TouchReader:
    def __init__(self, kind):
        self.kind = kind
        self.pending = bytearray()

    def feed(self, chunk):
        self.pending.extend(chunk)
        while self.pending:
            start = self.pending.find(b"(")
            if start < 0:
                self.pending.clear()
                return
            if start:
                del self.pending[:start]
            if len(self.pending) < 9:
                return
            frame = self.pending[:9]
            valid = frame[8] == 0x29
            if self.kind == ADX_TOUCH:
                valid = valid and all(value <= 31 for value in frame[1:7]) and frame[7] <= 15
            del self.pending[:9 if valid else 1]
            if valid:
                yield bytes(frame)


def valid_light(command):
    if len(command) == 5 and command[0] == 0x31:
        return command[1] < 8
    if len(command) == 8 and command[0] in (0x32, 0x33):
        return command[1] < command[2] <= 8 and command[3] == 0
    return command == b"\x3c"


def led_frame(command):
    body = bytes((17, 1, len(command))) + command
    data = bytearray(b"\xe0")
    for byte in body + bytes((sum(body) & 255,)):
        if byte in (0xd0, 0xe0):
            data.extend((0xd0, byte - 1))
        else:
            data.append(byte)
    return bytes(data)


class LEDReplies:
    def __init__(self):
        self.pending = None
        self.escaped = False

    def feed(self, chunk):
        for byte in chunk:
            if byte == 0xe0 and not self.escaped:
                self.pending = bytearray()
                continue
            if self.pending is None:
                continue
            if self.escaped:
                byte = (byte + 1) & 255
                self.escaped = False
            elif byte == 0xd0:
                self.escaped = True
                continue
            self.pending.append(byte)
            if len(self.pending) < 3:
                continue
            length = self.pending[2] + 4
            if not 5 <= length <= 256:
                self.pending = None
            elif len(self.pending) == length:
                reply, self.pending = self.pending, None
                if sum(reply[:-1]) & 255 == reply[-1]:
                    yield bytes(reply[:-1])
