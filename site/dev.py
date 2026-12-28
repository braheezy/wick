"""Local-only copy editor. Published pages never include this server or its script."""
import hashlib
from html import escape
from html.parser import HTMLParser
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
from string import Template
import sys
from tempfile import NamedTemporaryFile
from threading import Lock
from urllib.parse import urlsplit

import build

out = build.OUT
lock = Lock()


def revision(text):
    return hashlib.sha256(text.encode()).hexdigest()


class Copy(HTMLParser):
    """Index editable prose in page templates, before substituting generated data."""
    def __init__(self, source):
        super().__init__()
        self.source = source
        self.lines = [0]
        for line in source.splitlines(keepends=True):
            self.lines.append(self.lines[-1] + len(line))
        self.fields = []
        self.paragraphs = []
        self.block = None
        self.feed(source)
        self.close()

    def position(self):
        line, column = self.getpos()
        return self.lines[line - 1] + column

    def handle_starttag(self, tag, attrs):
        if tag in ("p", "h1", "h2", "h3", "dd", "dt", "li", "th", "td", "figcaption", "summary", "strong") and not self.block:
            self.block = tag
            self.start = self.position()

    def handle_endtag(self, tag):
        if tag == self.block:
            if tag == "p":
                self.paragraphs.append((self.start, self.position() + len("</p>")))
            self.block = None

    def handle_data(self, data):
        if not self.block:
            return
        start = self.position()
        raw = self.source[start:].split("<", 1)[0]
        # Leave template substitutions (counts, versions) outside editable spans.
        pos = 0
        for token in Template.pattern.finditer(raw):
            self.add(start + pos, raw[pos:token.start()])
            pos = token.end()
        self.add(start + pos, raw[pos:])

    def add(self, start, raw):
        if raw.strip():
            self.fields.append((start + len(raw) - len(raw.lstrip()), start + len(raw.rstrip())))

    def annotate(self):
        inserts = [(start + 2, " data-prose") for start, _ in self.paragraphs]
        for start, end in self.fields:
            inserts.extend([(start, "<span data-copy>"), (end, "</span>")])
        text = self.source
        for pos, marker in sorted(inserts, reverse=True):
            text = text[:pos] + marker + text[pos:]
        return text


def page(slug, values):
    path = build.source_path(slug)
    if path is None:
        return build.render(slug, "", values)
    source = path.read_text()
    html = build.render(slug, Copy(source).annotate(), values)
    version = revision(source)
    script = f'<script src="/_copy.js" data-page="{slug}" data-revision="{version}"></script>'
    return html.replace("</body>", script + "</body>")


def save(data):
    slug, index = data["page"], data["index"]
    path = build.source_path(slug)
    if path is None or type(index) is not int or index < 0:
        raise ValueError
    old = path.read_text()
    if revision(old) != data["revision"]:
        return None
    copy = Copy(old)
    if data["action"] == "remove":
        start, end = copy.paragraphs[index]
        text = ""
    elif data["action"] == "edit" and isinstance(data["text"], str):
        start, end = copy.fields[index]
        text = escape(data["text"].strip(), quote=False).replace("$", "&#36;")
    else:
        raise ValueError
    new = old[:start] + text + old[end:]
    with NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as tmp:
        tmp.write(new)
    staged = Path(tmp.name)
    staged.chmod(path.stat().st_mode)
    if path.read_text() != old:
        staged.unlink()
        return None
    staged.replace(path)
    return revision(new)


class Preview(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(out), **kwargs)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        super().end_headers()

    def respond(self, status, text, mime="text/plain"):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/_copy.js":
            return self.respond(200, (build.SITE / "dev.js").read_text(), "text/javascript")
        slug = "index" if path == "/" else path[1:-5] if path.endswith(".html") else None
        if slug in build.page_names(self.server.values):
            return self.respond(200, page(slug, self.server.values), "text/html")
        super().do_GET()

    def do_POST(self):
        port = self.server.server_port
        host = self.headers.get("Host")
        if (self.path != "/_copy" or host not in (f"127.0.0.1:{port}", f"localhost:{port}")
                or self.headers.get("Origin") != "http://" + host
                or self.headers.get_content_type() != "application/json"):
            return self.send_error(403)
        try:
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 65536:
                raise ValueError
            data = json.loads(self.rfile.read(size))
            with lock:
                version = save(data)
        except (ValueError, KeyError, IndexError, AttributeError, TypeError):
            return self.respond(400, "Invalid edit")
        except OSError:
            return self.respond(500, "Could not write the source file")
        if not version:
            return self.respond(409, "Source changed. Copy your edit and reload.")
        self.respond(200, version)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Preview)
    server.values = build.build()
    print(f"Local editor: http://127.0.0.1:{server.server_port}/")
    server.serve_forever()
