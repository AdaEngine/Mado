import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import webbrowser


def main():
    parser = argparse.ArgumentParser(description="Serve the Mado web demo on localhost.")
    parser.add_argument("--no-browser", action="store_true", help="Start the server without opening a browser.")
    options = parser.parse_args()

    address = ("127.0.0.1", 8080)
    url = f"http://{address[0]}:{address[1]}/"
    handler = partial(SimpleHTTPRequestHandler, directory=Path(__file__).resolve().parent)
    with ThreadingHTTPServer(address, handler) as server:
        print(f"Mado is running at {url}", flush=True)
        if not options.no_browser:
            webbrowser.open(url)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
