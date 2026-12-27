"""Deterministic output and subprocess behavior for process tests."""
import os
import signal
import subprocess
import sys
import time

mode = sys.argv[1]
if mode == "streams":
    os.write(1, b"Manado \xf0\x9f")
    os.write(2, b"x" * 2000000)
    os.write(1, b"\x8c\x8a\r\n")
    os.write(1, b"x" * 100000 + b"\nlast")
elif mode == "overflow":
    os.write(1, b"{" + b"x" * 2000000)
elif mode == "child":
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
    os.write(1, f"{child.pid}\n".encode())
    child.wait()
