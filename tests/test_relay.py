"""Run with: python3 -m unittest discover tests"""
import asyncio, os, random, sys, unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import outlook_imap_fix as relay

INNER = b"x {0}\r\ny STARTTLS\n"  # literal content that looks like protocol text
SERVER = (b"* OK [CAPABILITY IMAP4rev1 STARTTLS IDLE] hi\r\n"
          b"* CAPABILITY IMAP4rev1 STARTTLS\r\n"
          b"* 1 FETCH (UID 96 BODY[TEXT] {0}\r\n)\r\n"
          b"* 2 FETCH (BODY[H] {4}\r\nab\r\n BODY[1] {0}\r\n BODY[2] {%d}\r\n%s UID 5)\r\n"
          b"* 3 FETCH (BINARY[1] ~{0}\r\n)\r\n"
          b"A1 OK done\r\n") % (len(INNER), INNER)
CLIENT = (b"* OK [CAPABILITY IMAP4rev1 IDLE] hi\r\n"
          b"* CAPABILITY IMAP4rev1\r\n"
          b'* 1 FETCH (UID 96 BODY[TEXT] "")\r\n'
          b'* 2 FETCH (BODY[H] {4}\r\nab\r\n BODY[1] "" BODY[2] {%d}\r\n%s UID 5)\r\n'
          b"* 3 FETCH (BINARY[1] ~{0}\r\n)\r\n"
          b"A1 OK done\r\n") % (len(INNER), INNER)


class RewriterTest(unittest.TestCase):
    def test_any_chunking(self):
        rnd = random.Random(1)
        for _ in range(2000):
            z, out, i = relay.Rewriter(), b"", 0
            while i < len(SERVER):
                k = rnd.randint(1, rnd.choice([1, 5, 300]))
                out += z.feed(SERVER[i:i + k])
                i += k
            self.assertEqual(out, CLIENT)
            self.assertEqual(z.count, 2)

    def test_large_binary_literals_unchanged(self):
        rnd = random.Random(2)
        data = b"".join(b"* %d FETCH (BODY[] {%d}\r\n%s)\r\n" % (i, n, bytes(rnd.getrandbits(8) for _ in range(n)))
                        for i, n in enumerate([1, 70000, 300000]))
        z = relay.Rewriter()
        self.assertEqual(b"".join(z.feed(data[i:i + 65536]) for i in range(0, len(data), 65536)), data)


class EndToEndTest(unittest.TestCase):
    def test_through_sockets(self):
        async def run():
            got = []

            async def fake_server(r, w):
                got.append(await r.readline())
                w.write(SERVER)
                await w.drain()
                w.close()

            up = await asyncio.start_server(fake_server, "127.0.0.1", 0)
            uport = up.sockets[0].getsockname()[1]
            # Plain text only here: the fake server runs in this process.
            mid = await asyncio.start_server(lambda r, w: relay.handle(r, w, "127.0.0.1", uport, False), "127.0.0.1", 0)
            r, w = await asyncio.open_connection("127.0.0.1", mid.sockets[0].getsockname()[1])
            w.write(b"A1 UID FETCH 96 (UID BODY.PEEK[TEXT])\r\n")
            data = await asyncio.wait_for(r.read(), 5)
            w.close()
            up.close()
            mid.close()
            return got, data

        got, data = asyncio.run(run())
        self.assertEqual(got, [b"A1 UID FETCH 96 (UID BODY.PEEK[TEXT])\r\n"])
        self.assertEqual(data, CLIENT)


if __name__ == "__main__":
    unittest.main()
