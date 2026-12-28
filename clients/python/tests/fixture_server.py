"""Pages for browser_suite.py, on a free port of this machine."""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

INDEX = """<!DOCTYPE html><title>Fixture</title>
<ul><li>one</li><li>two</li><li>three</li></ul>
<p data-testid="greeting">  Hello
   there </p>
<label>Name <input id="name"></label>
<label><input type="checkbox"> Agree</label>
<label>Pick <select><option value="a">First</option><option value="b">Second</option><option value="c">Third</option></select></label>
<button id="press">Press me</button>
<button id="disabled" disabled>Disabled</button>
<p id="hidden" hidden>Hidden</p>
<a href="/other">Other page</a>
<p id="log">nothing yet</p>
<script>
const log = (text) => { document.querySelector("#log").textContent = text; };
document.querySelector("#press").onclick = () => log("clicked");
document.querySelector("#name").onkeydown = (event) => { if (event.key === "Enter") log("Enter"); };
function later(ms) {
  setTimeout(() => {
    const button = document.createElement("button");
    Object.assign(button, { id: "late", textContent: "Late", disabled: true, onclick: () => log("late") });
    document.body.append(button);
    setTimeout(() => { button.disabled = false; }, ms);
  }, ms);
}
</script>"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        self.server.requests.append(path)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode("utf-8")
        if path == "/never":
            self.server.stopped.wait(20)
            self.close_connection = True
        elif path == "/":
            self.answer(INDEX)
        elif path == "/other":
            self.answer("<!DOCTYPE html><title>Other</title>")
        elif path in ("/slow", "/endless"):
            self.answer(f"<!DOCTYPE html><title>Slow</title><img src={'/late' if path == '/slow' else '/never'}>")
        elif path == "/late":
            self.server.stopped.wait(0.5)
            self.answer("not here", status=404)
        elif path == "/csp":
            self.answer("<!DOCTYPE html><title>CSP</title>", {"Content-Security-Policy": "default-src 'self'"})
        elif path == "/echo":
            self.answer(json.dumps({"method": self.command, "path": path, "body": body, "x-new": self.headers.get("x-new")}))
        else:
            self.answer("not here", status=404)

    do_POST = do_PUT = do_GET

    def answer(self, body, headers={}, status=200):
        data = body.encode("utf-8")
        self.send_response(status)
        for name, value in {"Content-Type": "text/html; charset=utf-8", "Content-Length": str(len(data)), **headers}.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.requests = []
        self.stopped = threading.Event()

    def handle_error(self, request, client_address):
        pass  # The browser went away.

    def stop(self):
        self.stopped.set()
        self.shutdown()
        self.server_close()


def serve():
    """The server and its address, without a slash at the end."""
    server = Server()
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
    return server, f"http://127.0.0.1:{server.server_address[1]}"
