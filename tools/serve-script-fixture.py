import argparse
import ssl
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class FixtureHandler(SimpleHTTPRequestHandler):
    extensions_map = {**SimpleHTTPRequestHandler.extensions_map, ".js": "text/javascript"}

    def end_headers(self):
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; img-src 'self'; connect-src 'self'; base-uri 'none'",
        )
        super().end_headers()


def main():
    parser = argparse.ArgumentParser(description="Serve the Stardust script fixture over HTTPS.")
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--port", type=int, default=8443)
    args = parser.parse_args()

    directory = Path(__file__).resolve().parents[1] / "src" / "smoke" / "fixtures" / "script-page"
    handler = partial(FixtureHandler, directory=str(directory))
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(args.cert, args.key)
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler) as server:
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        print(f"https://127.0.0.1:{server.server_port}/", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
