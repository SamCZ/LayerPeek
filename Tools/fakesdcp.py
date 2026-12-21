"""A stand-in for an SDCP V3 printer (UniFormation GK3 Pro and the like) on this machine, for trying the app's
pause, resume and stop buttons without a print at stake.

usage: fakesdcp.py [--camera rtsp://...]
It answers the "M99999" question on UDP port 3000 and speaks SDCP on ws://127.0.0.1:3030/websocket: status,
attributes, the camera request (it has no camera unless --camera names one) and the three requests for a
running print. Those take a moment each, as on a printer: Cmd 129 pauses (pausing, then paused), Cmd 131
continues, Cmd 130 stops (stopping, then stopped). What it "does" is also set from outside, on the same port:
    curl -s "127.0.0.1:3030/_set/printing?left=5400&file=hull.ctb"    (also: idle, paused, finished, stopped, error)
    curl -s 127.0.0.1:3030/_answer/refuse      (answer the three requests with Ack 1; also: silent = neither does
                                                them nor answers, mute = does them without answering, agree)
    curl -s 127.0.0.1:3030/_log                (every request for the print it got so far)
"""
import base64, hashlib, json, socket, socketserver, struct, sys, threading, time
from urllib.parse import urlparse, parse_qs

BRAND = "##STAND_IN_SDCP_ID##"
BOARD = "00standin0000001"
CAMERA = sys.argv[sys.argv.index("--camera") + 1] if "--camera" in sys.argv else ""
NAMES = {0: "status", 1: "attributes", 129: "pause", 130: "stop", 131: "continue", 386: "camera"}

LOCK = threading.Lock()
# "printed": seconds of printing before "since"; the clock only runs while the state is "printing".
STATE = {"name": "idle", "since": time.time(), "printed": 0.0, "left": 3600, "file": "test_part.ctb", "total": 1200, "answer": "agree"}
CLIENTS = []  # (socket, its lock for sending)
LOG = []


def say(text):
    print(time.strftime("%H:%M:%S"), text, flush=True)


def become(name):
    """Called with LOCK held."""
    now = time.time()
    if STATE["name"] == "printing":
        STATE["printed"] += now - STATE["since"]
    STATE.update(name=name, since=now)
    say("now: " + name)


def status_message():
    """Called with LOCK held."""
    name = STATE["name"]
    printed = STATE["printed"] + (time.time() - STATE["since"] if name == "printing" else 0)
    has_job = name != "idle"
    total = STATE["total"] if has_job else 0
    layer = min(total, 100 + int(printed)) if has_job else 0
    step = {"idle": 0, "printing": [2, 3, 4][int(printed) % 3], "pausing": 5, "paused": 6, "stopping": 7, "stopped": 8, "finished": 9, "error": 3}[name]
    if name == "finished":
        layer = total
    info = {"Status": step, "CurrentLayer": layer, "TotalLayer": total, "CurrentTicks": int(printed * 1000) if has_job else 0,
            "TotalTicks": int((printed + STATE["left"]) * 1000) if has_job else 0, "Filename": STATE["file"] if has_job else "",
            "ErrorNumber": 2 if name == "error" else 0, "TaskId": "standin" if has_job else ""}
    machine = [1] if name in ("printing", "pausing", "paused", "stopping", "error") else [0]
    return {"Status": {"CurrentStatus": machine, "PreviousStatus": 0, "PrintScreen": 0, "ReleaseFilm": 0, "TempOfUVLED": 31.5, "TimeLapseStatus": 0,
                       "TempOfBox": 26.0, "TempTargetBox": 30, "PrintInfo": info},
            "MainboardID": BOARD, "TimeStamp": int(time.time()), "Topic": "sdcp/status/" + BOARD}


def attributes_message():
    return {"Attributes": {"Name": "Stand-in", "MachineName": "GK3Pro", "BrandName": "UniFormation GK3", "ProtocolVersion": "V3.0.0",
                           "FirmwareVersion": "V0.0.1", "Resolution": "15120x6230", "XYZsize": "211.68x118.37x240", "MainboardIP": "127.0.0.1",
                           "MainboardID": BOARD, "NumberOfVideoStreamConnected": 0, "MaximumVideoStreamAllowed": 2, "CameraStatus": 1 if CAMERA else 0,
                           "UsbDiskStatus": 0, "RemainingMemory": 4393533440, "Capabilities": ["FILE_TRANSFER", "PRINT_CONTROL", "VIDEO_STREAM"],
                           "SupportFileType": ["CTB"]},
            "MainboardID": BOARD, "TimeStamp": int(time.time()), "Topic": "sdcp/attributes/" + BOARD}


# --- WebSocket frames (text only, which is all SDCP uses)

def read_exact(sock, count):
    data = b""
    while len(data) < count:
        part = sock.recv(count - len(data))
        if not part:
            raise ConnectionError("closed")
        data += part
    return data


def read_frame(sock):
    first, second = read_exact(sock, 2)
    length = second & 0x7F
    if length == 126:
        length = struct.unpack(">H", read_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack(">Q", read_exact(sock, 8))[0]
    mask = read_exact(sock, 4) if second & 0x80 else b""
    payload = bytearray(read_exact(sock, length))
    if mask:
        for index in range(length):
            payload[index] ^= mask[index % 4]
    return first & 0x0F, bytes(payload)


def send_frame(client, opcode, payload):
    sock, lock = client
    head = bytes([0x80 | opcode])
    if len(payload) < 126:
        head += bytes([len(payload)])
    elif len(payload) < 65536:
        head += bytes([126]) + struct.pack(">H", len(payload))
    else:
        head += bytes([127]) + struct.pack(">Q", len(payload))
    with lock:
        sock.sendall(head + payload)


def send_json(client, message):
    try:
        send_frame(client, 0x1, json.dumps(message, separators=(",", ":")).encode())
    except OSError:
        pass


def push_status():
    """Tells everybody who is connected what the printer is doing now, as a printer does when that changes."""
    with LOCK:
        message, clients = status_message(), list(CLIENTS)
    for client in clients:
        send_json(client, message)


# --- What the printer is asked

def answer_request(client, text):
    if not text:
        return  # a sign of life
    try:
        root = json.loads(text)
        data = root["Data"]
        cmd, args, request = data["Cmd"], data["Data"], data["RequestID"]
        if root["Id"] != BRAND or data["MainboardID"] != BOARD or not isinstance(cmd, int) or not isinstance(args, dict):
            raise ValueError("not addressed to this printer")
    except (ValueError, KeyError, TypeError) as problem:
        say("NOT UNDERSTOOD (%s): %s" % (problem, text[:200]))
        with LOCK:
            LOG.append({"time": time.strftime("%H:%M:%S"), "cmd": None, "text": text[:200]})
        return

    ack, extra, changed = 0, {}, False
    with LOCK:
        name, mode = STATE["name"], STATE["answer"]
        if cmd in (129, 130, 131):
            if args:
                ack = 1  # these take no members
            elif mode == "refuse":
                ack = 1
            elif mode == "silent":
                ack = None
            elif cmd == 129 and name == "printing":
                become("pausing")
                changed = True
            elif cmd == 131 and name == "paused":
                become("printing")
                changed = True
            elif cmd == 130 and name in ("printing", "pausing", "paused", "error"):
                become("stopping")
                changed = True
            else:
                ack = 1
            if mode == "mute":
                ack = None  # does what it is asked, without a word
            LOG.append({"time": time.strftime("%H:%M:%S"), "cmd": cmd, "what": NAMES[cmd], "while": name, "ack": ack, "done": changed})
            say("asked to %s while %s -> %s%s" % (NAMES[cmd], name, "no answer" if ack is None else "Ack %d" % ack,
                                                 ", and does it" if changed else ""))
        elif cmd == 386:
            if CAMERA and args.get("Enable") == 1:
                extra["VideoUrl"] = CAMERA
            elif not CAMERA:
                ack = 2  # no camera
        elif cmd not in (0, 1):
            ack = 1
            say("asked for Cmd %s, which this stand-in does not do" % cmd)
    if ack is not None:
        send_json(client, {"Id": BRAND, "Data": {"Cmd": cmd, "Data": dict({"Ack": ack}, **extra), "RequestID": request, "MainboardID": BOARD,
                                                  "TimeStamp": int(time.time())}, "Topic": "sdcp/response/" + BOARD})
    if cmd == 0:
        with LOCK:
            message = status_message()
        send_json(client, message)
    elif cmd == 1:
        send_json(client, attributes_message())
    if changed:
        push_status()


def set_from_outside(path, query):
    """The /_... addresses. Returns what to answer."""
    with LOCK:
        if path.startswith("/_set/"):
            name = path[len("/_set/"):]
            if name not in ("idle", "printing", "paused", "finished", "stopped", "error"):
                return {"error": "no such state"}
            if name in ("idle", "printing") and STATE["name"] not in ("printing", "pausing", "paused"):
                STATE["printed"] = 0.0 if name == "idle" else 300.0  # a new job, some way in
            become(name)
            if "left" in query:
                STATE["left"] = int(query["left"][0])
            if "file" in query:
                STATE["file"] = query["file"][0]
        elif path.startswith("/_answer/"):
            mode = path[len("/_answer/"):]
            if mode not in ("agree", "refuse", "silent", "mute"):
                return {"error": "no such way of answering"}
            STATE["answer"] = mode
            say("answers from now on: " + mode)
            return {"answer": mode}
        elif path == "/_log":
            return {"requests": list(LOG)}
        else:
            return None
    push_status()
    with LOCK:
        return status_message()


class Connection(socketserver.BaseRequestHandler):
    def handle(self):
        sock = self.request
        head = b""
        while b"\r\n\r\n" not in head:
            part = sock.recv(4096)
            if not part:
                return
            head += part
        lines = head.split(b"\r\n\r\n")[0].decode("latin-1").split("\r\n")
        target = lines[0].split(" ")[1] if len(lines[0].split(" ")) > 1 else "/"
        headers = {line.split(":", 1)[0].strip().lower(): line.split(":", 1)[1].strip() for line in lines[1:] if ":" in line}

        if headers.get("upgrade", "").lower() != "websocket":
            url = urlparse(target)
            body = set_from_outside(url.path, parse_qs(url.query))
            data = json.dumps(body).encode() if body is not None else b"not found"
            sock.sendall(("HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
                          % ("200 OK" if body is not None else "404 Not Found", len(data))).encode() + data)
            return

        accept = base64.b64encode(hashlib.sha1((headers.get("sec-websocket-key", "") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        sock.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())
        client = (sock, threading.Lock())
        with LOCK:
            CLIENTS.append(client)
        say("connected: %s:%d" % self.client_address)
        try:
            while True:
                opcode, payload = read_frame(sock)
                if opcode == 0x8:  # close
                    try:
                        send_frame(client, 0x8, payload[:2])
                    except OSError:
                        pass
                    break
                if opcode == 0x9:  # ping
                    send_frame(client, 0xA, payload)
                elif opcode == 0x1:
                    answer_request(client, payload.decode("utf-8", "replace"))
        except (ConnectionError, OSError):
            pass
        finally:
            with LOCK:
                if client in CLIENTS:
                    CLIENTS.remove(client)
            say("gone: %s:%d" % self.client_address)


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def discovery():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 3000))
    answer = json.dumps({"Id": BRAND, "Data": {"Name": "Stand-in", "MachineName": "GK3Pro", "BrandName": "UniFormation GK3", "MainboardIP": "127.0.0.1",
                                               "MainboardID": BOARD, "ProtocolVersion": "V3.0.0", "FirmwareVersion": "V0.0.1"}}).encode()
    while True:
        data, sender = sock.recvfrom(2048)
        if data.strip() == b"M99999":
            sock.sendto(answer, sender)


def clockwork():
    """Pausing and stopping take two seconds; a running print reports itself every five."""
    last_report = time.time()
    while True:
        time.sleep(0.25)
        changed = False
        with LOCK:
            name, age = STATE["name"], time.time() - STATE["since"]
            if name == "pausing" and age >= 2:
                become("paused")
                changed = True
            elif name == "stopping" and age >= 2:
                become("stopped")
                changed = True
        if changed or (name == "printing" and time.time() - last_report >= 5):
            last_report = time.time()
            push_status()


def main():
    threading.Thread(target=discovery, daemon=True).start()
    threading.Thread(target=clockwork, daemon=True).start()
    say("stand-in SDCP printer on 127.0.0.1 (UDP 3000, ws 3030)")
    Server(("127.0.0.1", 3030), Connection).serve_forever()


main()
