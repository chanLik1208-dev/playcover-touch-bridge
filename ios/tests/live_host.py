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


# A fake game text field: focused from the start with "hi"; text ops edit it; submit closes the keyboard (like most games).
field = {'active': True, 'text': 'hi'}


def fake_native(req):
    if req.get('op') in ('ping', 'stats'):   # not recorded: they run on timers and can land after the final reset
        game = {}
        try:   # the real FrameTap's ftStats() written by tests/frametap_server.m: same clock (CLOCK_UPTIME_RAW) as the packet pts
            game = json.loads(Path(os.environ['FT_STATS_FILE']).read_text())
        except (KeyError, OSError, ValueError):
            pass
        game = {**game, 'nowUs': time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000}
        return {'ok': True, **(game if req['op'] == 'stats' else {'nowUs': game['nowUs'], 'ptsBaseUs': game.get('ptsBaseUs', 0)})}
    requests.append({'op': req.get('op'), 'events': req.get('events'), **({'text': {k: req[k] for k in ('insert', 'backspace', 'submit')}} if req.get('op') == 'text' else {}),
                     **({'viewport': {'w': req['w'], 'h': req['h']}} if req.get('op') == 'viewport' else {})})
    if req.get('op') == 'viewport':
        return {'ok': True, 'viewport': {'w': req['w'], 'h': req['h'], 'applied': True}}
    if req.get('op') == 'text':
        if not field['active']:
            return {'error': 'No text field is focused'}
        field['text'] = field['text'][:len(field['text']) - req['backspace']] + req['insert']
        if req['submit']:
            field['active'] = False
    keyboard = {'active': field['active'], 'text': field['text'] if field['active'] else '', 'secure': False, 'keyboardType': 0, 'returnKeyType': 9}
    return {'windowReady': 1, 'width': 1280, 'height': 720, 'keyboard': keyboard, 'window': {'w': 1280, 'h': 720}, 'drawable': {'w': 2560, 'h': 1440}, 'encoded': {'w': 960, 'h': 540}}   # windowReady is a number like the real bridge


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
