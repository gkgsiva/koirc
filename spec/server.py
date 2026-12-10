"""Fake Library server for the specs: OPDS feeds shaped like gkgsiva/library's.
usage: server.py PORT [range]   (with "range" it honours Range requests)"""
import base64, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import quote

MODES = sys.argv[2].split(",") if len(sys.argv) > 2 else []
RANGE = "range" in MODES
V23 = "v23" in MODES          # second format, statuses, covers, status/highlight/next API
NOSTATUS = "nostatus" in MODES  # an older Library without PUT .../status
CUT = "cut" in MODES            # the first transfer of each book stops half way (flaky Wi-Fi)
CUT_DONE = set()
WISH = "wish" in MODES          # Auto download lists (the wishlist)
NOADMIN = "noadmin" in MODES    # ... but this account may not change them
WATCHES = {}                    # id -> {"name":, "text":}
import json
FILES = {1: ("Dune.epub", b"D" * 5000), 2: ("Emma & Co.epub", b"E" * 3000),
         3: ("Shared.epub", b"S" * 2000), 4: ("Broken.epub", None),
         5: ("Loose.epub", b"L" * 1000), 6: ("New.epub", b"N" * 1500), 7: ("Shared.pdf", b"P" * 2500)}
STATUS = {1: "Read", 2: "Reading"}  # Library (Hardcover) status, in v23 mode
CALLS = []  # status, highlight and next calls received
ADDED = []  # ids added at run time with /test/add (book 6 joins folder 11)
FOLDERS = {10: ("Sci/Fi: Classics", [1, 3]), 11: ("Reads", [2, 3, 4])}
TG = "tg" in MODES              # v2.8: a PDF the Library got from Telegram (library:source) and a plain PDF
if TG:
    FILES[8] = ("Scan.pdf", b"G" * 1800)
    FILES[9] = ("Notes.pdf", b"Q" * 900)
    ADDED += [8, 9]
    FOLDERS[11][1].extend([8, 9])
TG9 = "tg9" in MODES            # v2.9: a messy-named Telegram PDF from another group, with a cover
if TG9:
    FILES[10] = ("The_Martian_final (2).pdf", b"M" * 2200)
    ADDED += [10]
    FOLDERS[11][1].append(10)
TGCOLL = "tgcoll" in MODES      # v2.11: a web-made collection mixing a normal book and Telegram books
if TGCOLL:
    FILES[11] = ("Telegram Novel.epub", b"T" * 1300)
    FILES[12] = ("Channel_Scan.pdf", b"C" * 700)
    ADDED += [11, 12]
    FOLDERS[13] = ("Telegram picks", [2, 11, 12])
ACQ = "http://opds-spec.org/acquisition"
V213 = "v213" in MODES          # v2.13: devices, queue, settings, change feed, shelves, stats, wishes
DEV = {"queue": [], "done": [], "stats": [], "settings": {}, "changes": [], "token": 1}
if V213:
    # book 5 is sent to the device (into "Reads"), book 1 is to be removed from it
    DEV["queue"] = [{"id": 1, "action": "send", "download_id": 5, "title": "Loose", "name": "Loose.epub",
                     "size": 1000, "folder": "Reads", "url": "/opds/files/5/Loose.epub"},
                    {"id": 2, "action": "remove", "download_id": 1, "title": "Dune", "name": "Dune.epub"}]
    DEV["settings"] = {"folder_rules": {"Reads": "newest:2"}, "formats": {}, "default_format": None,
                       "telegram_browse_only": None}

def feed(entries, extra=""):
    return ('<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom" xmlns:calibre="http://calibre.name/metadata"><id>x</id><title>T</title>'
            + extra + "".join(entries) + "</feed>").encode()

def book(i):
    n, d = FILES[i]
    folders = "".join(f'<category term="{fn}" label="{fn}"/>' for fn, ids in (v for v in FOLDERS.values()) if i in ids)
    cat = '<category term="Dune Saga" label="Series: Dune Saga #1"/><calibre:series>Dune Saga</calibre:series><calibre:series_index>1.0</calibre:series_index>' if i == 1 else ""
    if V23 and i == 6:
        cat = '<calibre:series>Dune Saga</calibre:series><calibre:series_index>2.0</calibre:series_index>'
    extra = ""
    if i == 10:
        extra += '<link rel="http://opds-spec.org/image" href="/covers/1.jpg" type="image/jpeg"/>'
    if V23:
        if STATUS.get(i):
            extra += f"<library:status>{STATUS[i]}</library:status>"
        if i == 3:  # this account's own status and rating (newer servers)
            extra += "<library:status>Reading</library:status><library:reading_status>dnf</library:reading_status><library:my_rating>3.5</library:my_rating>"
        if i == 1:
            extra += '<link rel="http://opds-spec.org/image" href="/covers/1.jpg" type="image/jpeg"/>'
        if i == 3:  # the PDF is listed first; the EPUB is the one taken
            extra += f'<link rel="{ACQ}" href="/opds/files/7/Shared.pdf" type="application/pdf" length="2500"/>'
    if V213 and i == 2:
        extra += "<library:display_title>Emma and Company</library:display_title>"
    au = '<author><name>Frank Herbert</name></author>' if i == 1 else '<author><name>Jane Austen</name></author>'
    prog = PROGRESS.get(i)
    lib = f'<library:progress>{prog[0] if prog else 0}</library:progress><library:added>2026-11-0{i}T00:00:00Z</library:added>'
    if prog:
        lib += f'<library:last_read>{prog[1]}</library:last_read>'
    return (f'<entry><title>{n}</title><summary type="text">About {n}</summary><updated>2026-11-0{i}T00:00:00Z</updated>{au}<id>urn:b{i}</id>{cat}{folders}{lib}{extra}<link rel="{ACQ}" href="/opds/files/{i}/{quote(n)}" '
            f'type="{"application/pdf" if n.endswith(".pdf") else "application/epub+zip"}"'
            + (' library:source="telegram"' if i in (8, 10, 11, 12) else "")
            # v2.9 (Library v1.58.0): the Telegram group and the file's own page count
            + (' library:group="mybooks" library:pages="12"' if i == 8 else "")
            + (' library:group="pdfgroup"' if i == 10 else "")
            + (f' length="{len(d)}"' if d and i != 2 else "") + "/></entry>")

POSITIONS = []
# book id -> (percent, last read ISO time); book 2 was read on another device, book 3 finished
PROGRESS = {2: (0.5, "2026-11-20T10:00:00Z")}
POS_JSON = {2: '{"cfi": "", "percent": 0.5, "updated_at": 1795600800.0, "source": "reader"}',
            3: '{"cfi": "", "percent": 1.0, "updated_at": 1795514400.0, "source": "reader"}'}

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def j(self, code, obj):
        out = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    def do_PUT(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode()
        if self.headers.get("Authorization") is None:
            self.send_response(401); self.end_headers(); return
        if self.path.startswith("/api/downloads/") and self.path.endswith("/status"):
            if NOSTATUS:
                self.send_response(404); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(b"<h1>Not Found</h1>"); return
            CALLS.append("status " + self.path.split("/")[3] + " " + body)
            out = b'{"status": "reading", "rating": null}'
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        if self.path.startswith("/api/downloads/") and self.path.endswith("/position"):
            POSITIONS.append(self.path.split("/")[3] + " " + body)
            out = b'{"ok": true}'
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        self.send_response(404); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode()
        if self.headers.get("Authorization") is None:
            self.send_response(401); self.end_headers(); return
        if V213 and self.path.startswith(("/api/devices", "/api/folders", "/api/wishes")):
            d = json.loads(body or "{}"); parts = self.path.split("/")
            if self.path == "/api/devices":
                CALLS.append("device " + d.get("key", "") + " " + d.get("client", "")); return self.j(201, {"id": 3, "name": d.get("name")})
            if self.path.endswith("/done"):
                DEV["done"].append((int(parts[5]), d.get("ok")))
                DEV["queue"] = [x for x in DEV["queue"] if x["id"] != int(parts[5])]; return self.j(200, {})
            if self.path.endswith("/stats"):
                DEV["stats"].append(d); return self.j(200, {"saved": len(d.get("days", []))})
            if self.path == "/api/folders":
                CALLS.append("newfolder " + d["title"] + " " + d["kind"]); return self.j(201, {"id": 20, "title": d["title"]})
            if self.path.endswith("/books"):
                CALLS.append("shelf add %s %s" % (parts[3], d["download_id"])); return self.j(201, {})
            if self.path == "/api/wishes":
                CALLS.append("wish " + d["title"] + " / " + d.get("author", "")); return self.j(201, {"id": 5, "state": "pending"})
        if self.path.endswith("/highlights"):
            CALLS.append("highlight " + self.path.split("/")[3] + " " + body)
            out = ('{"id": %d, "note": ""}' % (100 + len(CALLS))).encode()
            self.send_response(201); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        if self.path == "/api/autofill/watches":
            if NOADMIN:
                self.send_response(403); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}"); return
            d = json.loads(body); i = 10 + len(WATCHES)
            WATCHES[i] = {"name": d["name"], "text": d["text"]}
            out = json.dumps({"id": i, "kind": "manual", "name": d["name"], "text": d["text"]}).encode()
            self.send_response(201); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out); return
        if self.path == "/api/autofill/run":
            CALLS.append("autofill run " + body)
            self.send_response(202); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}"); return
        if self.path.endswith("/next/queue"):
            CALLS.append("nextqueue " + self.path.split("/")[3])
            out = b'{"ok": true}'
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
            return
        self.send_response(404); self.end_headers()
    def do_DELETE(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(n)
        if V213 and self.path.startswith("/api/folders/"):
            CALLS.append("shelf remove %s %s" % (self.path.split("/")[3], self.path.split("/")[5]))
        if self.path.startswith("/api/autofill/watches/"):
            WATCHES.pop(int(self.path.split("/")[4]), None)
        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    def do_PATCH(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode()
        if self.path.startswith("/api/autofill/watches/"):
            i = int(self.path.split("/")[4]); WATCHES[i]["text"] = json.loads(body)["text"]
            out = json.dumps({"id": i}).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out); return
        CALLS.append("patch " + self.path.split("/")[3] + " " + body)
        out = b'{"ok": true}'
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    def do_GET(self):
        want = "Basic " + base64.b64encode(b"me:pw").decode()
        if self.headers.get("Authorization") not in (want, "Bearer tok"):
            self.send_response(401); self.end_headers(); return
        p, _, q = self.path.partition("?")
        if V213 and p == "/api/devices/3/queue":
            return self.j(200, {"items": DEV["queue"]})
        if V213 and p == "/api/devices/3/settings":
            return self.j(200, DEV["settings"])
        if V213 and p == "/api/changes":
            since = q.split("=", 1)[1] if q.startswith("since=") else None
            changes = DEV["changes"] if since else []
            if since == "old":
                self.send_response(410); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}"); return
            DEV["changes"] = [] if since else DEV["changes"]
            DEV["token"] += 1
            return self.j(200, {"token": "t%d" % DEV["token"], "changes": changes, "more": False})
        if V213 and p == "/api/wishes":
            return self.j(200, {"items": [{"id": 5, "title": t, "author": a, "state": "approved"}
                                          for t, a in [c[5:].split(" / ") for c in CALLS if c.startswith("wish ")]]})
        if V213 and p == "/test/dev":
            return self.j(200, {"done": DEV["done"], "stats": DEV["stats"]})
        if V213 and p == "/test/change":
            DEV["changes"].append({"type": q.split("=", 1)[1], "download_id": 1, "folder": "Reads"}); return self.j(200, {})
        if p == "/test/add":
            ADDED.append(6); FOLDERS[11][1].append(6)
            self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers(); return
        if p == "/test/collect":  # a collection made in the web app from books already there
            FOLDERS[12] = ("Favourites", [1, 2])
            self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers(); return
        if p == "/test/uncollect":
            FOLDERS.pop(12, None)
            self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers(); return
        if p.startswith("/api/downloads/") and p.endswith("/position"):
            i = int(p.split("/")[3])
            body = POS_JSON.get(i, '{}').encode()
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p.startswith("/api/downloads/") and p.endswith("/reading-info"):
            i = int(p.split("/")[3])
            body = (b'{"pages": 321, "pages_source": "pdf"}' if i == 10 else b'{"pages": null}')
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p.startswith("/api/downloads/") and p.endswith("/next"):
            i = int(p.split("/")[3])
            if i == 2:
                body = b'{"next": {"title": "Persuasion", "download_id": null, "owned": false, "unreleased": false}, "auto_queue": false}'
            elif i == 1:
                body = b'{"next": {"title": "New.epub", "download_id": 6, "owned": true, "unreleased": false}, "auto_queue": false}'
            else:
                body = b'{"next": null, "auto_queue": false}'
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/api/autofill":
            if not WISH:
                self.send_response(404); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(b"<h1>Not Found</h1>"); return
            out = json.dumps({"watches": [{"id": i, "kind": "manual", "name": w["name"], "text": w["text"], "enabled": True}
                                          for i, w in WATCHES.items()] + [{"id": 99, "kind": "list", "name": "Other", "text": None}],
                              "can_edit": not NOADMIN}).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out); return
        if p.startswith("/api/autofill/watches/") and p.endswith("/items"):
            w = WATCHES.get(int(p.split("/")[4]))
            items = []
            for line in (w["text"] if w else "").split("\n"):
                if " by " in line:
                    t, a = line.rsplit(" by ", 1)
                    items.append({"key": "m:x", "title": t, "author": a, "status": "owned" if t == "Persuasion" else "waiting",
                                  "last_detail": None if t == "Persuasion" else "no results"})
            out = json.dumps({"items": items}).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out); return
        if p == "/test/watches":
            out = json.dumps(WATCHES).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out); return
        if p == "/api/me":
            body = b'{"id": 1, "username": "me", "is_admin": true, "opds_only": false}'
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/api/v1":
            routes = ["/api/v1/downloads/<int:download_id>/position", "/api/v1/downloads/<int:download_id>/highlights",
                      "/api/v1/downloads/<int:download_id>/next", "/api/v1/autofill/watches"] + ([] if NOSTATUS else ["/api/v1/downloads/<int:download_id>/status"])
            body = ('{"version": "%s", "auth": "x", "routes": [%s]}' % ("1.32.0" if NOSTATUS else "1.33.0",
                    ", ".join('{"methods": "GET", "path": "%s"}' % r for r in routes))).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/covers/1.jpg":
            body = b"JPEGDATA"
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/test/calls":
            body = "\n".join(CALLS).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/test/positions":
            body = "\n".join(POSITIONS).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            return
        if p == "/opds":
            body = feed(['<entry><title>Recently added</title><id>r</id><link rel="subsection" href="/opds/recent"/></entry>',
                         '<entry><title>Folders</title><id>f</id><link rel="subsection" href="/opds/folders"/></entry>'])
        elif p == "/opds/all":
            ids = [1, 2, 3, 5] + ADDED
            page = int(q.split("=")[1]) if q.startswith("page=") else 1
            nxt = f'<link rel="next" href="/opds/all?page={page + 1}"/>' if page * 2 < len(ids) else ""
            body = feed([book(b) for b in ids[(page - 1) * 2: page * 2]], nxt)
        elif p == "/opds/search":
            words = q.split("=", 1)[1].lower().replace("+", " ").split() if q.startswith("q=") else []
            ids = [b for b in [1, 2, 3, 5] + ADDED if all(w in FILES[b][0].lower() for w in words)]
            body = feed([book(b) for b in ids])
        elif p == "/opds/reading":
            body = feed([book(2)])
        elif p == "/opds/recent":
            body = feed([book(b) for b in ADDED[::-1] + [5, 3, 2, 1]])
        elif p == "/opds/folders":
            lf = (lambda i, ids: f'<library:folder id="{i}" kind="{"series" if i == 10 else "list"}" count="{len(ids)}" editable="{"false" if i == 10 else "true"}"/>' if V213 else "")
            body = feed([f'<entry><title>{n.replace("&", "&amp;")}</title><id>f{i}</id><content type="text">{"Series" if i == 10 else "Collection" if i in (12, 13) else "List"} · {len(ids)} books</content>{lf(i, ids)}<link rel="subsection" href="/opds/folders/{i}"/></entry>'
                         for i, (n, ids) in FOLDERS.items()])
        elif p.startswith("/opds/folders/"):
            i = int(p.rsplit("/", 1)[1]); ids = FOLDERS[i][1]
            page = int(q.split("=")[1]) if q.startswith("page=") else 1
            chunk = ids[(page - 1) * 2: page * 2]
            nxt = f'<link rel="next" href="{p}?page={page + 1}"/>' if page * 2 < len(ids) else ""
            body = feed([book(b) for b in chunk], nxt)
        elif p.startswith("/opds/files/"):
            data = FILES[int(p.split("/")[3])][1]
            if data is None:
                self.send_response(500); self.end_headers(); return
            r = self.headers.get("Range")
            total = len(data)
            if RANGE and r:
                s = int(r.split("=")[1].split("-")[0])
                if s >= len(data):
                    self.send_response(416); self.send_header("Content-Range", f"bytes */{total}"); self.end_headers(); return
                self.send_response(206); data = data[s:]
                self.send_header("Content-Range", f"bytes {s}-{total - 1}/{total}")
            else:
                self.send_response(200)
            self.send_header("Content-Length", str(len(data))); self.end_headers()
            if CUT and p not in CUT_DONE:
                CUT_DONE.add(p)
                self.wfile.write(data[:len(data) // 2]); self.wfile.flush()
                self.close_connection = True
                return
            self.wfile.write(data); return
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
