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

Usage: python3 release/local_server.py [port]   (default 8070)
"""
import http.server
import json
import os
import re
import ssl
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.join(REPO, 'dist', 'local')
CERT = os.path.join(REPO, 'keys', 'local_ota_server.crt')
KEY = os.path.join(REPO, 'keys', 'local_ota_server.key')
FILES = {'/latest.txt': 'text/plain', '/firmware.bin': 'application/octet-stream'}
FAULTS = os.path.join(ROOT, 'faults.json')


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

    def do_GET(self):
        if self.path not in FILES:
            return self.send_error(404)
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
