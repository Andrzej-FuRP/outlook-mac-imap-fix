#!/usr/bin/python3
"""Loopback IMAP relay that works around a sync hang in Outlook for Mac.

Outlook stops reading when a server sends an empty body part as a zero-length
literal ({0}). This relay rewrites it as "" (same meaning in IMAP) and removes
STARTTLS from capability lists, because the loopback leg is not encrypted.
Everything else passes through unchanged.

Outlook -> 127.0.0.1:1993 (this Mac only) -> TLS, verified -> your IMAP server
The log holds only connection times, byte counts and rewrite counts.
"""
import argparse, asyncio, logging, logging.handlers, os, re, socket, ssl, sys, time

LITERAL = re.compile(rb"(~?)\{(\d+)\+?\}\r?\n$")
MAXLINE = 32 * 1024 * 1024
log = logging.getLogger("imapfix")


class Rewriter:
    """Stateful server-to-client filter; never touches bytes inside a literal."""

    def __init__(self):
        self.buf = bytearray()
        self.need = 0
        self.count = 0

    def feed(self, data):
        out = []
        pos, end = 0, len(data)
        while pos < end:
            if self.need:
                k = min(self.need, end - pos)
                out.append(data[pos:pos + k])
                self.need -= k
                pos += k
                continue
            i = data.find(b"\n", pos)
            if i < 0:
                self.buf += data[pos:]
                if len(self.buf) > MAXLINE:
                    raise ValueError("protocol line too long")
                break
            line = bytes(self.buf) + data[pos:i + 1]
            self.buf.clear()
            pos = i + 1
            m = LITERAL.search(line)
            if m and int(m[2]) == 0 and not m[1]:
                self.buf += line[:m.start()] + b'""'
                self.count += 1
                continue
            if m:
                self.need = int(m[2])
            if line.startswith(b"* CAPABILITY ") or b"[CAPABILITY " in line[:64]:
                line = line.replace(b" STARTTLS", b"")
            out.append(line)
        return b"".join(out)


def keepalive(writer):
    s = writer.get_extra_info("socket")
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        s.setsockopt(socket.IPPROTO_TCP, getattr(socket, "TCP_KEEPALIVE", 0x10), 60)
        s.setsockopt(socket.IPPROTO_TCP, getattr(socket, "TCP_KEEPINTVL", 0x101), 15)
        s.setsockopt(socket.IPPROTO_TCP, getattr(socket, "TCP_KEEPCNT", 0x102), 4)
    except OSError:
        pass


async def pump(reader, writer, stat, key, fix=None):
    while True:
        data = await reader.read(65536)
        if not data:
            return
        stat[key] += len(data)
        if fix:
            data = fix.feed(data)
        if data:
            writer.write(data)
            await writer.drain()


async def handle(cr, cw, host, port, tls):
    start, stat, fix, uw = time.time(), {"rx": 0, "tx": 0}, Rewriter(), None
    why = "closed"
    try:
        ctx = ssl.create_default_context() if tls else None
        ur, uw = await asyncio.wait_for(asyncio.open_connection(host, port, ssl=ctx), 20)
        keepalive(uw)
        tasks = {asyncio.ensure_future(pump(cr, uw, stat, "tx")): "client closed",
                 asyncio.ensure_future(pump(ur, cw, stat, "rx", fix)): "server closed"}
        done, rest = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for t in rest:
            t.cancel()
        await asyncio.gather(*rest, return_exceptions=True)
        t = done.pop()
        why = tasks[t] + (" (%s)" % type(t.exception()).__name__ if t.exception() else "")
        for t in done:
            t.exception()
    except Exception as e:
        why = "upstream failed: %s" % type(e).__name__
    finally:
        for w in (cw, uw):
            if w:
                try:
                    w.close()
                except Exception:
                    pass
        log.info("%s after %.0fs rx=%d tx=%d rewritten=%d", why, time.time() - start, stat["rx"], stat["tx"], fix.count)


async def serve(host, port, listen, tls=True):
    server = await asyncio.start_server(lambda r, w: handle(r, w, host, port, tls), ["127.0.0.1", "::1"], listen)
    log.info("listening on loopback port %d for %s:%d", listen, host, port)
    async with server:
        await server.serve_forever()


def main():
    p = argparse.ArgumentParser(description="Loopback IMAP relay for Outlook for Mac (rewrites {0} as \"\").")
    p.add_argument("host", help="your IMAP server, e.g. imap.example.com")
    p.add_argument("--server-port", type=int, default=993, help="IMAP over TLS port on the server (default 993)")
    p.add_argument("--port", type=int, default=1993, help="local port for Outlook (default 1993)")
    p.add_argument("--log", help="log file (default: standard error)")
    a = p.parse_args()
    os.umask(0o077)
    h = logging.handlers.RotatingFileHandler(a.log, maxBytes=500000, backupCount=1) if a.log else logging.StreamHandler()
    h.setFormatter(logging.Formatter("%(asctime)s %(message)s"))
    log.addHandler(h)
    log.setLevel(logging.INFO)
    try:
        asyncio.run(serve(a.host, a.server_port, a.port))
    except KeyboardInterrupt:
        pass
    except OSError as e:
        log.error("cannot start: %s", e)
        sys.exit(1)


if __name__ == "__main__":
    main()
