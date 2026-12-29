"""One-way Watch inbox. Tailscale Serve terminates TLS. The queue is local to the host."""
import hashlib
import hmac
import json
import os
from pathlib import Path
import sqlite3
import struct
import subprocess
import threading
import shutil
import time
import urllib.request
import uuid
from contextlib import contextmanager, closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import chief

BASE = Path.home() / "Library/Application Support/VoiceInbox"
T3 = os.environ.get("T3_BIN") or shutil.which("t3") or str(Path.home() / ".local/bin/t3")
MAX_BYTES = 16 * 1024 * 1024
wake = threading.Event()


@contextmanager
def db():
    with closing(sqlite3.connect(BASE / "inbox.sqlite", timeout=10)) as conn:
        with conn:
            yield conn


def setup():
    with db() as c:
        c.execute("""CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY, checksum TEXT, audio BLOB, transcript TEXT,
            destination TEXT, item TEXT, attempts INTEGER DEFAULT 0, retry INTEGER DEFAULT 0,
            created TEXT DEFAULT CURRENT_TIMESTAMP)""")


def store(note, audio):
    if not 16 <= len(audio) <= MAX_BYTES or audio[4:8] != b'ftyp':
        return 422
    digest = hashlib.sha256(audio).hexdigest()
    with db() as c:
        c.execute("BEGIN IMMEDIATE")
        row = c.execute("SELECT checksum FROM notes WHERE id=?", (note,)).fetchone()
        if row:
            return 200 if hmac.compare_digest(row[0], digest) else 409
        if c.execute("SELECT count(*) FROM notes WHERE destination IS NULL").fetchone()[0] >= 100:
            return 503
        c.execute("INSERT INTO notes(id, checksum, audio) VALUES (?, ?, ?)", (note, digest, audio))
    wake.set()
    return 202


class Inbox(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status):
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    def authorized(self):
        return hmac.compare_digest(self.headers.get("Authorization", "").encode(), self.server.authorization)

    def do_GET(self):
        if self.path != "/ready":
            return self.reply(404)
        self.reply(204 if self.authorized() else 401)

    def do_POST(self):
        if not self.authorized():
            return self.reply(401)
        self.connection.settimeout(20)
        try:
            prefix, raw = self.path.rsplit("/", 1)
            note = str(uuid.UUID(raw))
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(400)
        if prefix != "/note" or not 16 <= length <= MAX_BYTES:
            return self.reply(400)
        audio = self.rfile.read(length)
        self.reply(store(note, audio) if len(audio) == length else 400)


def transcribe(token, audio):
    meta = json.dumps(dict(speechLanguage="en", speechTranslateToEnglish=False,
                           speechCustomWords=[], speechRemoveFillerWords=False,
                           speechSilenceFiltering=True)).encode()
    body = struct.pack("<I", len(meta) | 0x40000000) + meta + audio
    request = urllib.request.Request("http://127.0.0.1:3773/api/voice/transcribe", body, {
        "Content-Type": "application/octet-stream", "Authorization": "Bearer " + token})
    with urllib.request.urlopen(request, timeout=90) as r:
        return json.load(r)["text"].strip()


@contextmanager
def session():
    auth = json.loads(subprocess.check_output([
        T3, "auth", "session", "issue", "--scope", "orchestration:read",
        "--scope", "orchestration:operate", "--ttl", "5m", "--label", "Watch inbox", "--json"
    ], timeout=20))
    try:
        yield auth["token"]
    finally:
        subprocess.run([T3, "auth", "session", "revoke", auth["sessionId"]],
                       stdout=subprocess.DEVNULL, timeout=15, check=True)


def process(config, note, audio, transcript):
    with session() as token:
        if transcript is None:
            transcript = transcribe(token, audio)
            with db() as c:
                c.execute("UPDATE notes SET transcript=? WHERE id=?", (transcript, note))
        answer, quiet_run = (chief.route(token, config["thread"], note, transcript)
                             if transcript else (None, None))
        destination = chief.receipt(answer)
        with db() as c:
            c.execute("""UPDATE notes SET destination=?, item=?, audio=CASE
                         WHEN ? IN ('hold','review') THEN audio END WHERE id=?""",
                      (destination, answer or transcript, destination, note))
        if quiet_run and destination in ("ack", "filed"):
            chief.settle(token, config["thread"], quiet_run)


def worker(config):
    pause = 0
    while True:
        wake.clear()
        with db() as c:
            row = c.execute("""SELECT id,audio,transcript,attempts,retry FROM notes
                WHERE destination IS NULL ORDER BY rowid LIMIT 1""").fetchone()
        if not row or row[4] > time.time():
            wake.wait(10)
            continue
        note, audio, transcript, attempts, _ = row
        try:
            process(config, note, audio, transcript)
            pause = 0
        except chief.Paused as reason:
            # Preserve dictation order across long turns and unresolved T3 prompts.
            pause = min(300, max(10, pause * 2))
            print("Queue paused:", reason, "retry in", pause, "seconds", flush=True)
            wake.wait(pause)
        except Exception as e:
            print("Routing deferred", type(e).__name__, getattr(e, "code", ""), flush=True)
            with db() as c:
                c.execute("""UPDATE notes SET attempts=attempts+1,retry=?,
                    destination=CASE WHEN attempts>=7 THEN 'hold' END
                    WHERE id=? AND destination IS NULL""", (time.time()+min(300, 5*2**attempts), note))


if __name__ == "__main__":
    os.umask(0o077)
    config = json.loads((BASE / "config.json").read_text())
    setup()
    server = ThreadingHTTPServer(("127.0.0.1", 8797), Inbox)
    server.authorization = ("Bearer " + config["key"]).encode()
    threading.Thread(target=worker, args=(config,), daemon=True).start()
    server.serve_forever()
