#!/usr/bin/env python3
"""Test update server for PLATFORM=local.

Serves dist/local/ (latest.txt and firmware.bin, written by release/local.sh)
over HTTPS with the certificate from 'make local-cert'. Supports HTTP Range
requests, because ota_core downloads firmware in 16 KB ranges.

Usage: python3 release/local_server.py [port]   (default 8070)
"""
import http.server
import os
import re
import ssl
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.join(REPO, 'dist', 'local')
CERT = os.path.join(REPO, 'keys', 'local_ota_server.crt')
KEY = os.path.join(REPO, 'keys', 'local_ota_server.key')
FILES = {'/latest.txt': 'text/plain', '/firmware.bin': 'application/octet-stream'}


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


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8070
    os.makedirs(ROOT, exist_ok=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    server = http.server.ThreadingHTTPServer(('0.0.0.0', port), Handler)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    print(f'[update server] serving {ROOT} on https://0.0.0.0:{port}', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
