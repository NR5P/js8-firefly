# TCI bench

Runs Link705's TCI server code on this machine with a fake radio and in-memory audio, to test a TCI client.
It needs a checkout of https://github.com/AC8L/Link705.

    python3 tools/tcibench/bench.py --link705 <path> [--port 40101] [--host 127.0.0.1] [--max-tx 30] [--announce]

Port 40101 is a working radio, 40102 a radio that does not answer (503), 40103 refuses every client (403).
With `--announce` add `--host 0.0.0.0`: the Bonjour service resolves to this machine's network address, not 127.0.0.1.
Tests that use it: `cd JS8Core && TCI_BENCH_PORT=40101 swift test -c release --filter JS8TCITests`
