"""Runs Link705's TCI server code on this machine, with a fake radio and in-memory audio.

Three servers on three ports:
P    a working radio on 7074000 Hz in digu; receive audio is a constant 0.25 at 48 kHz.
P+1  a radio that does not answer: every connection gets 503.
P+2  every client is refused with 403.
"""
import argparse
import asyncio
import logging
import signal
import subprocess
import sys
from pathlib import Path

RATE = 48000
BLOCK = 480


class Capture:
    """Receive audio at exactly RATE on average: each read waits for its place
    on a fixed schedule, so a late one is followed by a short wait."""

    async def start(self):
        self.started = asyncio.get_running_loop().time()
        self.blocks = 0

    async def read(self):
        loop = asyncio.get_running_loop()
        self.blocks += 1
        due = self.started + self.blocks * BLOCK / RATE
        await asyncio.sleep(max(0.0, due - loop.time()))
        return [0.25] * BLOCK

    async def stop(self):
        pass


class Playback:
    """Keeps the transmit audio and says what came when the transmission ends."""
    failed = False

    async def start(self):
        self.samples = []

    async def write(self, samples):
        self.samples += samples

    async def stop(self):
        peak = max(map(abs, self.samples), default=0.0)
        print(f"playback: {len(self.samples)} samples, peak {peak}", flush=True)


async def serve(args):
    # Link705's modules, found once main() has put them on the path.
    from fake_tx500mp import FakeTX500MP
    from link705tci.cat_lab599 import Lab599
    from link705tci.catbase import CatError
    from link705tci.server import Server, Settings

    class DeadRadio:
        modes = ("digu",)

        def status(self):
            raise CatError("no answer")

    def server(port, cat):
        settings = Settings(host=args.host, port=port, program="Link705", device="link705-bench",
                            vfo_limits=(100000, 56000000), silence=1.0, max_tx=args.max_tx,
                            poll=0.5, tx_lead=0.3, busy_wait=2.0)
        return Server(settings, cat, capture=Capture, playback=Playback)

    def working_radio():
        driver = Lab599(FakeTX500MP(mode=6), timeout=0.05)
        driver._dig = True
        return driver

    working = server(args.port, working_radio())
    dead = server(args.port + 1, DeadRadio())
    refusing = server(args.port + 2, working_radio())
    refusing.allow = lambda ip: False
    servers = (working, dead, refusing)

    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(sig, stop.set)

    announcer = None
    try:
        for s in servers:
            await s.start()
        if args.announce:
            announcer = subprocess.Popen(
                ["dns-sd", "-R", "Link705 bench", "_tci._tcp", "local", str(args.port)],
                stdout=subprocess.DEVNULL)
        print("bench ready:", *(s.port for s in servers), flush=True)
        await stop.wait()
    finally:
        if announcer is not None:
            announcer.terminate()
            announcer.wait()
        for s in servers:
            await s.close()


def main():
    p = argparse.ArgumentParser(description="Link705's TCI server with a fake radio.")
    p.add_argument("--link705", required=True, type=Path, help="a checkout of Link705")
    p.add_argument("--port", type=int, default=40101, help="the first of three ports")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--max-tx", type=float, default=30.0, help="key-down limit in seconds")
    p.add_argument("--announce", action="store_true",
                   help="announce the first port with Bonjour, as _tci._tcp")
    args = p.parse_args()

    tci = args.link705.expanduser().resolve() / "tci"
    if not (tci / "link705tci").is_dir():
        p.error(f"{args.link705} is not a checkout of Link705")
    sys.path[:0] = [str(tci), str(tci / "tests")]
    sys.dont_write_bytecode = True      # leave the checkout as it was
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    asyncio.run(serve(args))


if __name__ == "__main__":
    main()
