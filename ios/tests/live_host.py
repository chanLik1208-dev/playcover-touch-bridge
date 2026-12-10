"""host.py (the real Handler, TLS, relay) for the iOS live tests. No game: input goes to a recording fake.

  python3 ios/tests/live_host.py full    <port> <video_port> <token> <record.json>   # HTTPS, relays FrameTap on <video_port>
  python3 ios/tests/live_host.py minimal <port> <jpeg file>  <token> <record.json>   # HTTP, serves one JPEG on /frame

Prints READY when listening, writes every /input request (op + events) to <record.json> on exit (SIGTERM).
"""
import json
import os
import signal
import sys
import tempfile
import threading
import time
from pathlib import Path

mode, port, extra, token, record = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
os.environ['PLAYTOUCH_INJECT'] = mode
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import host  # noqa: E402

host.TOKEN = token
host.BUILD = Path(tempfile.mkdtemp())
host.LAN_IP = '127.0.0.1'
host.PORT = port
requests = []


def fake_native(req):
    requests.append({'op': req.get('op'), 'events': req.get('events')})
    return {'windowReady': True, 'width': 1280, 'height': 720}


host.native = fake_native

if mode == 'full':
    host.VIDEO_PORT = int(extra)
    threading.Thread(target=host.stream.run, daemon=True).start()
    context = host.ensure_cert()
else:
    context = None
    jpeg = Path(extra).read_bytes()

    def feed():   # a "new" frame every 100 ms (same JPEG, counter increases)
        while True:
            with host.frames:
                host.latest_frame = jpeg
                host.frame_number += 1
                host.frames.notify_all()
            time.sleep(0.1)
    threading.Thread(target=feed, daemon=True).start()


class Server(host.http.server.ThreadingHTTPServer):
    daemon_threads = True

    def finish_request(self, request, client_address):
        if context:
            try:
                request = context.wrap_socket(request, server_side=True)
            except (host.ssl.SSLError, OSError):
                return
        self.RequestHandlerClass(request, client_address, self)


server = Server(('127.0.0.1', port), host.Handler)


def stop(*_):
    Path(record).write_text(json.dumps(requests))
    os._exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
print('READY', flush=True)
server.serve_forever()
