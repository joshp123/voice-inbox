"""Read the private local inbox, optionally filtering by collection or text."""
import sqlite3
import sys
from inbox import BASE

query = " ".join(sys.argv[1:]).casefold()
with sqlite3.connect((BASE / "inbox.sqlite").as_uri() + "?mode=ro", uri=True) as db:
    for created, status, item, transcript in db.execute(
        "SELECT created,coalesce(destination,'pending'),item,transcript FROM notes ORDER BY rowid"
    ):
        text = item or transcript or "[audio saved]"
        if query in (status + " " + text).casefold():
            print(created, "UTC", status, "\n", text)
