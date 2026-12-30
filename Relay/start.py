"""Install or update the local relay. Pairing is separate from the T3 credential."""
import json
import os
from pathlib import Path
import plistlib
import secrets
import shutil
import subprocess
import sys

import chief
from inbox import BASE, T3, session


def main():
    os.umask(0o077)
    if len(sys.argv) != 2:
        raise SystemExit("Pass a dedicated Auto or Supervised T3 thread ID.")
    thread = sys.argv[1]
    if not shutil.which(T3):
        raise SystemExit("Install t3 on PATH or set T3_BIN.")
    try:
        with session() as token:
            chief.snapshot(token, thread)
    except chief.Paused as error:
        raise SystemExit(str(error))
    BASE.mkdir(parents=True, mode=0o700, exist_ok=True)
    file = BASE / "config.json"
    if file.exists():
        config = json.loads(file.read_text())
        if config["thread"] != thread:
            raise SystemExit("Already paired with another thread. Drain the queue before changing it.")
    if not file.exists() or os.environ.get("ROTATE") == "1":
        temp = file.with_suffix(".new")
        with temp.open("x") as f:
            json.dump(dict(thread=thread, key=secrets.token_hex(32)), f)
        temp.replace(file)
    src = Path(__file__).resolve().parent
    for name in ("inbox.py", "chief.py", "read.py", "invite.py"):
        shutil.copyfile(src / name, BASE / name)
    if not (BASE / "Watch.md").exists():
        shutil.copyfile(src / "Watch.md", BASE / "Watch.md")
    shutil.copyfile(src.parent / ".build/route", BASE / "route.new")
    (BASE / "route.new").chmod(0o700)
    (BASE / "route.new").replace(BASE / "route")
    label = "dev.voiceinbox.relay"
    domain = f"gui/{os.getuid()}"
    agents = Path.home() / "Library/LaunchAgents"
    agents.mkdir(exist_ok=True)
    path = agents / (label + ".plist")
    path.write_bytes(plistlib.dumps(dict(Label=label, RunAtLoad=True, KeepAlive=True,
        EnvironmentVariables={"T3_BIN": str(Path(shutil.which(T3)).absolute())},
        ProgramArguments=["/usr/bin/python3", str(BASE / "inbox.py")],
        StandardOutPath=str(BASE / "service.log"), StandardErrorPath=str(BASE / "service.log"))))
    if subprocess.run(["launchctl", "print", domain+"/"+label], capture_output=True).returncode == 0:
        subprocess.run(["launchctl", "bootout", domain+"/"+label], check=True)
    subprocess.run(["launchctl", "bootstrap", domain, str(path)], check=True)


if __name__ == "__main__":
    main()
