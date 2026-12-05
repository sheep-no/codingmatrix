"""CORS middleware that stays quiet for disallowed origins.

Starlette's ``CORSMiddleware`` omits only ``Access-Control-Allow-Origin`` when
the request origin is not allowed. It still emits ``Allow-Credentials`` and
``Allow-Methods`` on preflight failures, which makes a rejected origin look
partially approved. This subclass strips every CORS header for those requests.
"""

from __future__ import annotations

from starlette.datastructures import MutableHeaders
from starlette.middleware.cors import CORSMiddleware
from starlette.types import Message, Send


_PREFLIGHT_HEADERS = (
    "Access-Control-Allow-Methods",
    "Access-Control-Max-Age",
    "Access-Control-Allow-Credentials",
    "Access-Control-Allow-Headers",
    "Access-Control-Allow-Private-Network",
)

_SIMPLE_HEADERS = (
    "Access-Control-Allow-Origin",
    "Access-Control-Allow-Credentials",
    "Access-Control-Expose-Headers",
)


class StrictCORSMiddleware(CORSMiddleware):
    """Only advertise CORS capabilities to explicitly allowed origins."""

    def preflight_response(self, request_headers):
        response = super().preflight_response(request_headers)
        if not self.is_allowed_origin(origin=request_headers["origin"]):
            for name in _PREFLIGHT_HEADERS:
                if name in response.headers:
                    del response.headers[name]
        return response

    async def send(
        self,
        message: Message,
        send: Send,
        request_headers,
    ) -> None:
        if message["type"] != "http.response.start":
            await send(message)
            return

        message.setdefault("headers", [])
        headers = MutableHeaders(scope=message)
        origin = request_headers.get("Origin")

        if origin is not None and self.is_allowed_origin(origin=origin):
            headers.update(self.simple_headers)
            if self.allow_all_origins and self.allow_credentials:
                self.allow_explicit_origin(headers, origin)
            elif not self.allow_all_origins:
                self.allow_explicit_origin(headers, origin)
        else:
            for name in _SIMPLE_HEADERS:
                if name in headers:
                    del headers[name]

        await send(message)
