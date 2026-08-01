#!/usr/bin/env python3
"""Mock SOAP backend for exercising an IIS ARR reverse proxy.

The mock advertises its OWN absolute URLs (--advertise) inside the WSDL,
SOAP bodies and Location headers -- exactly the thing the proxy's outbound
rules must rewrite to the public address.

If the client's `Accept-Encoding: gzip` reaches the backend (i.e. the proxy
did NOT strip it), responses are gzip-compressed on purpose: with URL Rewrite
outbound rules enabled this reproduces HTTP 500.52 on the proxy, proving the
Accept-Encoding strip is really needed.

Endpoints:
  GET  /health                -> "ok" (plain text, readiness check)
  GET  /soap                  -> service info XML
  GET  /soap?wsdl             -> WSDL with absolute backend URLs
  POST /soap                  -> SOAP envelope echo (absolute URLs inside)
  POST /soap/upload           -> reports received body size
  GET  /soap/large?mb=N       -> ~N MiB XML response (backend URL in every row)
  GET  /soap/slow?seconds=N   -> response delayed by N seconds
  GET  /soap/redirect         -> 302 with absolute backend Location
  GET  /soap/headers          -> echoes request headers as XML

Stdlib only, Python 3.8+.
"""

import argparse
import gzip
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
from xml.sax.saxutils import escape

WSDL_TEMPLATE = """<?xml version="1.0" encoding="utf-8"?>
<wsdl:definitions xmlns:wsdl="http://schemas.xmlsoap.org/wsdl/"
                  xmlns:soap="http://schemas.xmlsoap.org/wsdl/soap/"
                  xmlns:tns="urn:mock-soap"
                  targetNamespace="urn:mock-soap">
  <wsdl:import namespace="urn:mock-soap" location="{base}/soap?xsd=types" />
  <wsdl:service name="MockService">
    <wsdl:port name="MockPort" binding="tns:MockBinding">
      <soap:address location="{base}/soap" />
    </wsdl:port>
  </wsdl:service>
</wsdl:definitions>
"""

SOAP_RESPONSE_TEMPLATE = """<?xml version="1.0" encoding="utf-8"?>
<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
  <soap:Body>
    <EchoResponse xmlns="urn:mock-soap">
      <receivedBytes>{received}</receivedBytes>
      <documentUrl>{base}/soap/files/report.pdf</documentUrl>
      <wsdlUrl>{base}/soap?wsdl</wsdlUrl>
    </EchoResponse>
  </soap:Body>
</soap:Envelope>
"""

INFO_TEMPLATE = """<?xml version="1.0" encoding="utf-8"?>
<service xmlns="urn:mock-soap">
  <name>MockService</name>
  <wsdl>{base}/soap?wsdl</wsdl>
  <endpoint>{base}/soap</endpoint>
</service>
"""


class MockServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, addr, handler, advertise):
        super().__init__(addr, handler)
        self.advertise = advertise


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "MockSOAP/1.0"

    # -- helpers ---------------------------------------------------------

    @property
    def base(self):
        return self.server.advertise

    def _client_accepts_gzip(self):
        return "gzip" in self.headers.get("Accept-Encoding", "").lower()

    def _send(self, status=200, body=b"", ctype="text/xml; charset=utf-8",
              extra=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        headers = dict(extra or {})
        if body and self._client_accepts_gzip():
            body = gzip.compress(body)
            headers["Content-Encoding"] = "gzip"
        try:
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            for name, value in headers.items():
                self.send_header(name, value)
            self.end_headers()
            if body:
                self.wfile.write(body)
        except ConnectionError:
            pass

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        return self.rfile.read(length) if length > 0 else b""

    def log_message(self, fmt, *args):
        print("%s %s" % (self.address_string(), fmt % args), flush=True)

    # -- GET -------------------------------------------------------------

    def do_GET(self):
        url = urlparse(self.path)
        query = parse_qs(url.query, keep_blank_values=True)
        path = url.path.rstrip("/") or "/"

        if path == "/health":
            self._send(200, "ok", "text/plain; charset=utf-8")
        elif path == "/soap" and "wsdl" in query:
            self._send(200, WSDL_TEMPLATE.format(base=self.base))
        elif path == "/soap" and "xsd" in query:
            self._send(200, '<xs:schema xmlns:xs="http://www.w3.org/2001/'
                            'XMLSchema" targetNamespace="urn:mock-soap" />')
        elif path == "/soap":
            self._send(200, INFO_TEMPLATE.format(base=self.base))
        elif path == "/soap/slow":
            seconds = min(float(query.get("seconds", ["5"])[0]), 900.0)
            time.sleep(seconds)
            self._send(200, "<slow xmlns=\"urn:mock-soap\">"
                            "<sleptSeconds>%s</sleptSeconds>"
                            "<self>%s/soap/slow</self></slow>"
                            % (seconds, self.base))
        elif path == "/soap/large":
            mb = min(int(query.get("mb", ["5"])[0]), 256)
            row = ('<item url="%s/soap/item">' % self.base) + "x" * 950 + "</item>\n"
            rows = int(mb * 1024 * 1024 / len(row.encode("utf-8"))) + 1
            body = ("<large xmlns=\"urn:mock-soap\">\n" + row * rows + "</large>")
            self._send(200, body)
        elif path == "/soap/redirect":
            self._send(302, b"", extra={"Location": "%s/soap?wsdl" % self.base})
        elif path == "/soap/cookie":
            host = urlparse(self.base).hostname or "localhost"
            self._send(200, "<cookie xmlns=\"urn:mock-soap\">"
                            "<issued>true</issued></cookie>",
                       extra={"Set-Cookie":
                              "mocksession=abc123; Domain=%s; Path=/; HttpOnly"
                              % host})
        elif path == "/soap/headers":
            items = "".join(
                "  <header name=\"%s\">%s</header>\n"
                % (escape(k, {'"': "&quot;"}), escape(v))
                for k, v in self.headers.items())
            self._send(200, "<headers xmlns=\"urn:mock-soap\">\n%s</headers>" % items)
        else:
            self._send(404, "<error>not found</error>")

    # -- POST ------------------------------------------------------------

    def do_POST(self):
        body = self._read_body()
        path = urlparse(self.path).path.rstrip("/")

        if path == "/soap":
            self._send(200, SOAP_RESPONSE_TEMPLATE.format(
                received=len(body), base=self.base))
        elif path == "/soap/upload":
            self._send(200, "<upload xmlns=\"urn:mock-soap\">"
                            "<receivedBytes>%d</receivedBytes></upload>" % len(body))
        else:
            self._send(404, "<error>not found</error>")


def main():
    parser = argparse.ArgumentParser(description="Mock SOAP backend")
    parser.add_argument("--port", type=int, default=9090)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--advertise", default=None,
                        help="Base URL the mock puts into WSDL/bodies "
                             "(default: http://localhost:<port>)")
    args = parser.parse_args()

    advertise = (args.advertise or "http://localhost:%d" % args.port).rstrip("/")
    server = MockServer((args.bind, args.port), Handler, advertise)
    print("Mock SOAP backend on http://%s:%d  (advertising %s)"
          % (args.bind, args.port, advertise), flush=True)
    print("  WSDL: http://%s:%d/soap?wsdl" % (args.bind, args.port), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
