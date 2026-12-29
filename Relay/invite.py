"""Pipe just the inbox endpoint and write key to the signed pairing app."""
import json
import subprocess
import sys
from inbox import BASE

if sys.stdout.isatty():
    raise SystemExit("Pipe this into the signed Pair helper.")
host = json.loads(subprocess.check_output(["tailscale", "status", "--json"]))["Self"]["DNSName"].rstrip(".")
print(json.dumps(dict(url=f"https://{host}:8797", key=json.loads((BASE / "config.json").read_text())["key"])))
