"""Two processes share an empty user home and a cacheable loopback endpoint."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
import subprocess
import sys


class Catalog(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests += 1
        data = b'{"resultCount":0,"results":[]}' + b' ' * self.server.requests
        self.send_response(200)
        self.send_header('Cache-Control', 'public, max-age=3600')
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


with HTTPServer(('127.0.0.1', 0), Catalog) as server:
    server.requests = 0
    thread = Thread(target=server.serve_forever)
    thread.start()
    try:
        url = f'http://127.0.0.1:{server.server_port}/catalog'
        for expected in (1, 2):
            subprocess.run([sys.argv[1], '--cache-isolation', url, str(expected)], check=True)
            assert server.requests == expected
    finally:
        server.shutdown()
        thread.join()
print('Process cache isolation passed. Four reads across two processes made two requests and left the system cache empty.')
