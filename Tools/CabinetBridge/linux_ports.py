"""Find the confirmed controller interfaces and open just those device nodes."""
from contextlib import contextmanager
from dataclasses import dataclass
import errno
import fcntl
import os
from pathlib import Path
import re
import select
import stat
import struct
import termios
import time

from protocol import ADX_TOUCH, HDX_TOUCH

HDX = ("0ca3", "0021")
ADX = {("2e3c", "5767"), ("2e3c", "5768")}
KEYS = (17, 18, 32, 46, 45, 44, 30, 16, 28)  # W E D C X Z A Q Return
EVENT = struct.Struct("@llHHi")


def text(path):
    try:
        return path.read_text().strip()
    except (FileNotFoundError, NotADirectoryError):
        return ""


def ancestors(path):
    return (path, *path.parents)


def is_keyboard(node, device):
    capability = text(node.system_path / "capabilities/key").split()
    try:
        supplies_keys = bool(capability) and any(int(capability[-1], 16) & (1 << key) for key in KEYS)
    except ValueError:
        supplies_keys = False
    return any(
        part.parent == device and text(part / "bInterfaceClass") == "03"
        and (text(part / "bInterfaceProtocol") == "01" or supplies_keys)
        for part in ancestors(node.system_path)
    )


@dataclass(frozen=True)
class Node:
    path: Path
    system_path: Path
    device: tuple[int, int]

    @classmethod
    def from_entry(cls, entry, dev):
        major, separator, minor = text(entry / "dev").partition(":")
        if separator:
            return cls(dev / entry.name, (entry / "device").resolve(strict=True), (int(major), int(minor)))
        return None

    def verify(self, fd):
        st = os.fstat(fd)
        if not stat.S_ISCHR(st.st_mode) or (os.major(st.st_rdev), os.minor(st.st_rdev)) != self.device:
            raise OSError(errno.ENODEV, "device identity changed")


@dataclass(frozen=True)
class Cabinet:
    kind: int
    touch: Node
    lights: Node | None
    keyboards: tuple[Node, ...]


def find_cabinet(sysfs=Path("/sys"), dev=Path("/dev")):
    usb = sysfs / "bus/usb/devices"
    entries = {}
    for interface in usb.glob("*:*"):
        try:
            resolved = interface.resolve(strict=True)
        except FileNotFoundError:
            continue
        number = text(resolved / "bInterfaceNumber")
        if number:
            entries[(resolved.parent, number)] = resolved

    def nodes(path, regex, directory):
        for entry in path.glob("*"):
            if re.fullmatch(regex, entry.name):
                try:
                    node = Node.from_entry(entry, directory)
                    if node is not None:
                        yield node
                except (FileNotFoundError, ValueError):
                    continue

    ttys = tuple(nodes(sysfs / "class/tty", r"ttyACM\d+", dev))
    keyboards = tuple(nodes(sysfs / "class/input", r"event\d+", dev / "input"))

    def serial(device, control, data, label=None):
        ctl = entries.get((device, control))
        payload = entries.get((device, data))
        if ctl is None or payload is None:
            return None
        if text(ctl / "bInterfaceClass") != "02" or text(ctl / "bInterfaceSubClass") != "02":
            return None
        if text(payload / "bInterfaceClass") != "0a" or (label and text(ctl / "interface") != label):
            return None
        matches = [n for n in ttys if ctl in ancestors(n.system_path) or payload in ancestors(n.system_path)]
        return matches[0] if len(matches) == 1 else None

    selected = []
    for device in {parent for parent, _ in entries}:
        identity = (text(device / "idVendor"), text(device / "idProduct"))
        if identity == HDX:
            kind = HDX_TOUCH
            touch = serial(device, "04", "05", "HDX Touch channel")
            lights = serial(device, "06", "07", "HDX LED channel")
        elif identity in ADX:
            kind = ADX_TOUCH
            touch = serial(device, "00", "01")
            lights = None
        else:
            continue
        if touch is None:
            continue
        key_nodes = tuple(n for n in keyboards if is_keyboard(n, device))
        selected.append(Cabinet(kind, touch, lights, key_nodes))
    return selected[0] if len(selected) == 1 else None


@contextmanager
def open_node(path, flags, node=None):
    fd = os.open(path, flags | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        if node is not None:
            node.verify(fd)
        yield fd
    finally:
        os.close(fd)


@contextmanager
def serial_port(node, baud):
    with open_node(node.path, os.O_RDWR | os.O_NOCTTY, node) as fd:
        saved = termios.tcgetattr(fd)
        attrs = termios.tcgetattr(fd)
        attrs[0] = attrs[1] = attrs[3] = 0
        mask = termios.CSIZE | termios.PARENB | termios.CSTOPB | termios.HUPCL
        mask |= getattr(termios, "CRTSCTS", 0)
        attrs[2] = (attrs[2] & ~mask) | termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[4] = attrs[5] = baud
        attrs[6][termios.VMIN] = 0
        attrs[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        try:
            yield fd
        finally:
            try:
                termios.tcsetattr(fd, termios.TCSANOW, saved)
            except OSError:
                pass


def read(fd, size=4096):
    try:
        chunk = os.read(fd, size)
    except BlockingIOError:
        return b""
    if not chunk:
        raise OSError(errno.ENODEV, "device disconnected")
    return chunk


def write(fd, payload, timeout=0.03):
    remaining = memoryview(payload)
    end = time.monotonic() + timeout
    while remaining:
        try:
            count = os.write(fd, remaining)
        except BlockingIOError:
            count = 0
        if count:
            remaining = remaining[count:]
        elif not select.select([], [fd], [], max(0.0, end - time.monotonic()))[1] or time.monotonic() >= end:
            raise TimeoutError("device output did not drain")


class Buttons:
    def __init__(self, fd):
        self.fd = fd
        self.snapshot()

    def snapshot(self):
        data = bytearray(8)
        # Linux EVIOCGKEY(8). Every handled key code is below 64.
        fcntl.ioctl(self.fd, 0x80084518, data, True)
        self.state = sum(bool(data[code // 8] & (1 << (code % 8))) << i for i, code in enumerate(KEYS))
        self.dropped = False

    def update(self, data):
        for _, _, kind, code, value in EVENT.iter_unpack(data):
            if kind == 0 and code == 3:
                self.dropped = True
            elif self.dropped:
                if kind == 0 and code == 0:
                    self.snapshot()
            elif kind == 1 and code in KEYS and value in (0, 1):
                mask = 1 << KEYS.index(code)
                self.state = self.state | mask if value else self.state & ~mask
