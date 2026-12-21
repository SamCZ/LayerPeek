"""A stand-in for an ELEGOO printer's HTTP interface on this machine, for trying the app's notifications.

usage: fakeprinter.py [--port 8080]
It answers GET /info and GET /status like a Jupiter 2. What it "does" is set from outside:
    curl -s 127.0.0.1:8080/_set/printing        (also: idle, paused, finished, stopped, error, receiving)
    curl -s "127.0.0.1:8080/_set/printing?left=20&file=hull.goo"
"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

STATE = {"name": "idle", "since": time.time(), "left": 3600, "file": "test_part.goo", "total": 1200, "base": 300}


def status():
    name, age = STATE["name"], time.time() - STATE["since"]
    machine, step, error = 0, 0, 0
    file, layer, total, ticks, left = "", 0, 0, 0, 0
    if name != "idle" and name != "receiving":
        file, total = STATE["file"], STATE["total"]
        ticks = STATE["base"] + int(age)
        layer = min(total, 100 + int(age))
        left = max(STATE["left"] - int(age), 0)
    if name == "printing":
        machine, step = 1, [2, 3, 4][int(age) % 3]
    elif name == "paused":
        machine, step = 1, 6
    elif name == "error":
        machine, step, error = 1, 3, 2
    elif name == "stopped":
        machine, step = 0, 8
    elif name == "finished":
        machine, step, layer, left = 0, 9, total, 0
    elif name == "receiving":
        machine = 2
    return {"status": {"CurrentStatus": machine, "TempOfUVLED": 21, "TempOfResin": 24.5, "TempOfResinTarget": 30,
                       "PrintInfo": {"Status": step, "ErrorNumber": error, "Filename": file, "CurrentLayer": layer,
                                     "TotalLayer": total, "CurrentTicks": ticks, "LeftTicks": left}}}


INFO = {"name": "Stand-in", "brand": "ELEGOO", "model": "ELEGOO Jupiter 2", "sn": "STANDIN0001", "firmware": "00.00.00.01",
        "APIProtocol": "0.0.1", "ip": "127.0.0.1", "resolutionX": 15120, "resolutionY": 6230, "file_support": ["GOO 5.0"],
        "capabilities": [], "camera": True}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/info":
            body = INFO
        elif url.path == "/status":
            body = status()
        elif url.path.startswith("/_set/"):
            query = parse_qs(url.query)
            STATE.update(name=url.path[len("/_set/"):], since=time.time())
            if "left" in query:
                STATE["left"] = int(query["left"][0])
            if "file" in query:
                STATE["file"] = query["file"][0]
            print(time.strftime("%H:%M:%S"), "now:", STATE["name"], flush=True)
            body = status()
        else:
            self.send_error(404)
            return
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def main():
    port = int(sys.argv[sys.argv.index("--port") + 1]) if "--port" in sys.argv else 8080
    print(f"stand-in printer on 127.0.0.1:{port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


main()
