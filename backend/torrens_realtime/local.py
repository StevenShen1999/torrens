"""Runs the function on this machine, against the real upstream feed.

    python3 -m torrens_realtime.local          # http://127.0.0.1:8787
    python3 -m torrens_realtime.local 9000     # another port

For trying the contract by hand or from the iOS Simulator. Not used on Lambda.
"""

import base64
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer



def make_server(handler, port: int) -> HTTPServer:
    """An HTTP server on 127.0.0.1 that passes each request to a Lambda handler
    the way a function URL does, and sends back what a function URL would."""

    class Handler(BaseHTTPRequestHandler):
        def _respond(self):
            url = urllib.parse.urlsplit(self.path)
            event = {
                "rawPath": url.path,
                "rawQueryString": url.query,
                # A function URL hands over header names in lower case.
                "headers": {name.lower(): value for name, value in self.headers.items()},
                "requestContext": {"http": {"method": self.command}},
            }
            result = handler(event, None)
            if result.get("isBase64Encoded"):
                body = base64.b64decode(result["body"])
            else:
                body = result["body"].encode("utf-8")
            self.send_response(result["statusCode"])
            for name, value in result["headers"].items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_PATCH = _respond

        def log_message(self, format, *args):
            pass  # the handler already writes one line per request

    # One request at a time, as on Lambda: the cache is not built for threads.
    return HTTPServer(("127.0.0.1", port), Handler)


if __name__ == "__main__":
    import index

    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
    sys.stdout.reconfigure(line_buffering=True)  # show each log line as it is written
    print(f"serving /v1/predictions, /v1/vehicles and /v1/alerts on http://127.0.0.1:{port}")
    make_server(index.handler, port).serve_forever()
