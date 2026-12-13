"""JSON-RPC 2.0 messages over a pair of file descriptors, framed as LSP
frames them: a "Content-Length: N" header, a blank line, N bytes of JSON."""

from __future__ import annotations

import json
import os
import select


class Connection:
    def __init__(self, rfd: int, wfd: int):
        self.rfd = rfd
        self.wfd = wfd
        self._buffer = b""
        self._queue: list[dict] = []  # read by poll, not yet by read_message

    def _fill(self, timeout: float | None) -> bool:
        """Reads what is there into the buffer; False if nothing came in
        timeout seconds. EOFError at the end of input."""
        ready, _, _ = select.select([self.rfd], [], [], timeout)
        if not ready:
            return False
        data = os.read(self.rfd, 65536)
        if not data:
            raise EOFError
        self._buffer += data
        return True

    def _complete(self) -> dict | None:
        """The first whole message in the buffer, taken out of it."""
        head_end = self._buffer.find(b"\r\n\r\n")
        if head_end < 0:
            return None
        length = None
        for line in self._buffer[:head_end].split(b"\r\n"):
            name, _, value = line.partition(b":")
            if name.strip().lower() == b"content-length":
                length = int(value.strip())
        if length is None:  # not a frame: skip the header
            self._buffer = self._buffer[head_end + 4:]
            return self._complete()
        body_start = head_end + 4
        if len(self._buffer) < body_start + length:
            return None
        body = self._buffer[body_start:body_start + length]
        self._buffer = self._buffer[body_start + length:]
        return json.loads(body.decode("utf-8"))

    def poll(self) -> list[dict]:
        """The messages waiting for read_message, after reading without
        waiting those that have come in (E6)."""
        new = []
        try:
            while True:
                message = self._complete()
                if message is None and not self._fill(0):
                    break
                if message is not None:
                    new.append(message)
        except EOFError:
            pass   # read_message says so
        self._queue += new
        return list(self._queue)

    def read_message(self, timeout: float | None = None) -> dict | None:
        """The next message; None if none came within timeout seconds
        (None: wait for ever). EOFError at the end of input."""
        if self._queue:
            return self._queue.pop(0)
        while True:
            message = self._complete()
            if message is not None:
                return message
            if not self._fill(timeout):
                return None

    def write_message(self, message: dict) -> None:
        body = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        data = b"Content-Length: %d\r\n\r\n" % len(body) + body
        while data:
            n = os.write(self.wfd, data)
            data = data[n:]
