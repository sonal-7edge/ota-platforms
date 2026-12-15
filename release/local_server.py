#!/usr/bin/env python3
"""Test update server for PLATFORM=local.

Serves dist/local/ (latest.txt and firmware.bin, written by release/local.sh)
over HTTPS with the certificate from 'make local-cert'. Supports HTTP Range
requests, because ota_core downloads firmware in 16 KB ranges.

Fault injection, for failure tests: if dist/local/faults.json exists, e.g.
  {"drop_at": 0.5, "times": 1}
the next "times" firmware requests starting at or past that fraction of the
image are answered by closing the connection with no response, as if the
network dropped mid-download. "times" counts down and the file is removed
when it reaches 0.

Staged rollout (SEIII-744): a device that sends its identity
  GET /latest.txt?serial=SIM-0001&version=1.0.0&hw=esp32-devkitv1-qemu
is offered the release only if dist/local/rollout.json allows it:
  {"version": "1.0.2", "cohort": "beta", "percent": 50, "paused": false}
  - cohort: "default" is every device; any other name is looked up in
    dist/local/cohorts.json, e.g. {"beta": ["SIM-0001", "SIM-0002"]}
  - percent: a device is in the first N percent if
    sha256("<version>:<serial>") mod 100 < N, so raising N only adds devices
  - paused: offers the release to nobody, to stop a bad rollout
A device that is not offered the release gets 404, as if nothing were
released. Requests without a serial (older firmware, scripts) get latest.txt
as before. See release/local_rollout.py to change the rollout.

Fleet view: devices POST their status as JSON to /status after every check.
The server keeps the latest one per device, plus its last 20 update events
(updated, rolled back, install failed), in dist/local/fleet.json and shows
them at https://<host>:8070/fleet (HTML) and /fleet.json.

Usage: python3 release/local_server.py [port]   (default 8070)
"""
import hashlib
import html
import http.server
import json
import os
import re
import ssl
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.join(REPO, 'dist', 'local')
CERT = os.path.join(REPO, 'keys', 'local_ota_server.crt')
KEY = os.path.join(REPO, 'keys', 'local_ota_server.key')
FILES = {'/latest.txt': 'text/plain', '/firmware.bin': 'application/octet-stream'}
FAULTS = os.path.join(ROOT, 'faults.json')
ROLLOUT = os.path.join(ROOT, 'rollout.json')
COHORTS = os.path.join(ROOT, 'cohorts.json')
FLEET = os.path.join(ROOT, 'fleet.json')
FLEET_LOCK = threading.Lock()
STATUS_FIELDS = ('hw_rev', 'version', 'partition', 'state', 'secure_boot', 'platform',
                 'last_event', 'event_from', 'event_to', 'event_reason')


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return default


def write_json(path, value):
    """Replaces the file in one step, so a reader never sees half of it."""
    with open(path + '.tmp', 'w') as f:
        json.dump(value, f, indent=1, sort_keys=True)
    os.replace(path + '.tmp', path)


def rollout_bucket(serial, version):
    """0-99, fixed for a device and version, so a rollout widens without reshuffling."""
    return int(hashlib.sha256(f'{version}:{serial}'.encode()).hexdigest(), 16) % 100


def offer_decision(serial, latest):
    """Returns (offered, why) for a device asking about the latest release."""
    rollout = read_json(ROLLOUT, None)
    if rollout is None or rollout.get('version') != latest:
        return True, 'no rollout rules'
    if rollout.get('paused'):
        return False, 'rollout paused'
    cohort = rollout.get('cohort', 'default')
    if cohort != 'default' and serial not in read_json(COHORTS, {}).get(cohort, []):
        return False, f'not in cohort {cohort}'
    percent = int(rollout.get('percent', 100))
    bucket = rollout_bucket(serial, latest)
    if bucket >= percent:
        return False, f'outside the first {percent}% (bucket {bucket})'
    return True, f'cohort {cohort}, bucket {bucket} < {percent}%'


EVENTS_KEPT = 20  # update events kept per device in the fleet view


def fleet_update(serial, **fields):
    """Merges fields into a device's fleet entry. A reported update event
    (updated, rolled_back, install_failed) is also added to the device's event
    history, so it stays visible after the device clears it and reports none."""
    with FLEET_LOCK:
        fleet = read_json(FLEET, {})
        entry = fleet.get(serial, {'serial': serial})
        entry.update(fields)
        event = fields.get('last_event')
        if event and event != 'none':
            item = {k: fields.get(k, '') for k in ('last_event', 'event_from', 'event_to', 'event_reason')}
            history = entry.get('events', [])
            # A device repeats an event until the server accepts it; keep it once.
            if not history or {k: history[-1].get(k) for k in item} != item:
                history.append({'at': time.strftime('%Y-%m-%d %H:%M:%S'), **item})
            entry['events'] = history[-EVENTS_KEPT:]
        fleet[serial] = entry
        write_json(FLEET, fleet)


def fleet_page():
    fleet = read_json(FLEET, {})
    rollout = read_json(ROLLOUT, {})
    now = time.time()
    cols = ('serial', 'version', 'partition', 'state', 'last update event', 'offered', 'seen')
    rows = []
    for serial in sorted(fleet):
        d = dict(fleet[serial])
        seen = d.get('last_seen')
        d['seen'] = f'{now - seen:.0f} s ago' if seen else 'never'
        d['offered'] = d.get('offer', '')
        ev = (d.get('events') or [None])[-1]
        d['last update event'] = (f"{ev['at']}: {ev['last_event']} {ev['event_from']} -> {ev['event_to']}"
                                  + (f" ({ev['event_reason']})" if ev['event_reason'] else '')) if ev else 'none'
        rows.append('<tr>' + ''.join(f'<td>{html.escape(str(d.get(c, "")))}</td>' for c in cols) + '</tr>')
    summary = html.escape(json.dumps(rollout)) if rollout else 'no rollout rules'
    head = ''.join(f'<th>{c}</th>' for c in cols)
    return (f'<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="5">'
            f'<title>Fleet</title><style>body{{font:14px sans-serif;margin:24px}}'
            f'table{{border-collapse:collapse}}td,th{{border:1px solid #ccc;padding:4px 8px;text-align:left}}'
            f'th{{background:#eee}}</style><h1>Fleet: {len(fleet)} devices</h1>'
            f'<p>Rollout: <code>{summary}</code></p><table><tr>{head}</tr>{"".join(rows)}</table>')


def drop_this_request(start, size):
    """True if faults.json says to cut this firmware request (and counts it)."""
    try:
        with open(FAULTS) as f:
            fault = json.load(f)
    except (FileNotFoundError, ValueError):
        return False
    if start < float(fault.get('drop_at', 0)) * size:
        return False
    times = int(fault.get('times', 1)) - 1
    if times <= 0:
        os.remove(FAULTS)
    else:
        with open(FAULTS, 'w') as f:
            json.dump({**fault, 'times': times}, f)
    return True


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'  # keep-alive, as the device's client expects

    def send_body(self, status, ctype, body):
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if urlsplit(self.path).path != '/status':
            return self.send_error(404)
        try:
            body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
            status = json.loads(body)
            serial = str(status['serial'])
        except (ValueError, KeyError, TypeError):
            return self.send_error(400, 'expected a JSON status with a serial')
        fields = {k: status[k] for k in STATUS_FIELDS if k in status}
        fleet_update(serial, last_seen=time.time(), **fields)
        self.send_body(200, 'text/plain', b'ok\n')

    def do_GET(self):
        url = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == '/fleet':
            return self.send_body(200, 'text/html; charset=utf-8', fleet_page().encode())
        if url.path == '/fleet.json':
            return self.send_body(200, 'application/json', json.dumps(read_json(FLEET, {}), indent=1).encode())
        self.path = url.path
        if self.path not in FILES:
            return self.send_error(404)
        serial = query.get('serial')
        if serial:
            try:
                with open(os.path.join(ROOT, 'latest.txt')) as f:
                    latest = f.read().strip()
            except FileNotFoundError:
                return self.send_error(404, 'nothing released yet')
            offered, why = offer_decision(serial, latest)
            if self.path == '/latest.txt':
                fleet_update(serial, offer=f'{latest}: {"offered" if offered else "not offered"} ({why})')
            if not offered:
                return self.send_error(404, f'{latest} not offered: {why}')
        try:
            with open(os.path.join(ROOT, self.path.lstrip('/')), 'rb') as f:
                data = f.read()
        except FileNotFoundError:
            return self.send_error(404, 'nothing released yet')

        start, end, status = 0, len(data) - 1, 200
        m = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range', ''))
        if m:
            start = int(m.group(1))
            end = min(int(m.group(2)), end) if m.group(2) else end
            if start > end:
                self.send_response(416)
                self.send_header('Content-Range', f'bytes */{len(data)}')
                self.send_header('Content-Length', '0')
                return self.end_headers()
            status = 206

        if self.path == '/firmware.bin' and drop_this_request(start, len(data)):
            sys.stderr.write(f'[update server] fault: dropping connection at byte {start}\n')
            self.close_connection = True
            self.connection.close()
            return

        body = data[start:end + 1]
        self.send_response(status)
        self.send_header('Content-Type', FILES[self.path])
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Accept-Ranges', 'bytes')
        if status == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/{len(data)}')
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        sys.stderr.write('[update server] ' + (fmt % args) + '\n')


class TLSServer(http.server.ThreadingHTTPServer):
    """HTTPS server that does each TLS handshake in that connection's own
    thread, with a timeout. Wrapping the listening socket instead would run
    every handshake inside accept(), so one client that connects and goes
    silent (a device whose network froze) blocks every other device."""

    daemon_threads = True

    def __init__(self, address, handler, ctx):
        super().__init__(address, handler)
        self.ctx = ctx

    def finish_request(self, request, client_address):
        request.settimeout(CLIENT_TIMEOUT_S)
        try:
            request = self.ctx.wrap_socket(request, server_side=True)
        except (ssl.SSLError, OSError) as e:
            sys.stderr.write(f'[update server] TLS handshake failed: {e}\n')
            return
        super().finish_request(request, client_address)


# A client silent this long is dropped, so a stuck one cannot hold a thread forever.
CLIENT_TIMEOUT_S = 30


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8070
    os.makedirs(ROOT, exist_ok=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    server = TLSServer(('0.0.0.0', port), Handler, ctx)
    print(f'[update server] serving {ROOT} on https://0.0.0.0:{port}', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
