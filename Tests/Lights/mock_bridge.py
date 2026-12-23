"""A stand-in Hue Bridge for the tests: pairing, rooms, lamps. HTTPS with a certificate, else HTTP.

    python3 mock_bridge.py PORT [CERT KEY]
"""
import json, ssl, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BRIDGE, KEY = "001788fffe123456", "test-key"
state = {"asks": 0, "puts": []}

def lamp(i, dev, on, bri, color=True, mirek=None):
    d = {"id": i, "owner": {"rid": dev, "rtype": "device"}, "metadata": {"name": i.title()},
         "on": {"on": on}, "dimming": {"brightness": bri}, "type": "light",
         "color_temperature": {"mirek": mirek, "mirek_valid": mirek is not None}}
    if color:
        d["color"] = {"xy": {"x": 0.45, "y": 0.41}}
    return d

lamps = {l["id"]: l for l in [lamp("desk", "d1", True, 80.0, mirek=366), lamp("floor", "d2", False, 40.0),
                             lamp("white", "d3", True, 55.0, color=False), lamp("hall", "d4", True, 20.0)]}
rooms = [{"id": "r1", "metadata": {"name": "Living room"},
          "children": [{"rid": d, "rtype": "device"} for d in ("d1", "d2", "d3", "switch")]},
         {"id": "r2", "metadata": {"name": "Empty"}, "children": []}]
zones = [{"id": "z1", "metadata": {"name": "Downstairs"},
          "children": [{"rid": "desk", "rtype": "light"}, {"rid": "hall", "rtype": "light"}]}]

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, body, code=200):
        d = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(d)))
        self.end_headers()
        self.wfile.write(d)
    def body(self):
        return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
    def do_GET(self):
        if self.path == "/api/0/config": return self.reply({"name": "Mock", "bridgeid": BRIDGE.upper()})
        if self.path == "/log": return self.reply(state["puts"])
        if self.headers.get("hue-application-key") != KEY: return self.reply({"errors": []}, 403)
        kind = self.path.rsplit("/", 1)[-1]
        data = {"light": list(lamps.values()), "room": rooms, "zone": zones}.get(kind)
        self.reply({"errors": [], "data": data} if data is not None else {}, 200 if data is not None else 404)
    def do_POST(self):
        self.body()
        state["asks"] += 1
        if state["asks"] < 3:
            return self.reply([{"error": {"type": 101, "address": "", "description": "link button not pressed"}}])
        self.reply([{"success": {"username": KEY}}])
    def do_PUT(self):
        b = self.body()
        if self.headers.get("hue-application-key") != KEY: return self.reply({}, 403)
        i = self.path.rsplit("/", 1)[-1]
        state["puts"].append([i, b])
        l = lamps[i]
        if "on" in b: l["on"] = b["on"]
        if "dimming" in b: l["dimming"] = b["dimming"]
        if "color" in b: l["color"] = b["color"]; l["color_temperature"] = {"mirek": None, "mirek_valid": False}
        if "color_temperature" in b: l["color_temperature"] = {**b["color_temperature"], "mirek_valid": True}
        self.reply({"errors": [], "data": [{"rid": i, "rtype": "light"}]})

s = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
if len(sys.argv) > 3:
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(sys.argv[2], sys.argv[3])
    s.socket = c.wrap_socket(s.socket, server_side=True)
s.serve_forever()
