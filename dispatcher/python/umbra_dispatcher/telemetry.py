"""OpenTelemetry: one CLIENT span per candidate call ("umbra.candidate_call" -> App Insights `dependencies`).

Enabled when APPLICATIONINSIGHTS_CONNECTION_STRING is set and azure-monitor-opentelemetry is installed;
otherwise every call is a cheap no-op.
"""

from __future__ import annotations

import logging
import os
from contextlib import contextmanager
from typing import Any, Iterator

log = logging.getLogger("umbra.dispatcher")

_tracer: Any = None
_configured = False


def configure() -> None:
    global _tracer, _configured
    if _configured:
        return
    _configured = True
    if not os.environ.get("APPLICATIONINSIGHTS_CONNECTION_STRING"):
        return
    try:
        from azure.monitor.opentelemetry import configure_azure_monitor
        from opentelemetry import trace

        # Azure Functions may already have configured the provider; configure_azure_monitor is safe to call once.
        configure_azure_monitor(logger_name="umbra.dispatcher")
        _tracer = trace.get_tracer("umbra.dispatcher")
    except Exception as exc:  # telemetry must never break dispatching
        log.warning("OpenTelemetry not configured: %s", exc)
        _tracer = None


class _Span:
    def __init__(self, span: Any = None, attrs: dict[str, Any] | None = None):
        self._span = span
        self.attributes: dict[str, Any] = dict(attrs or {})

    def finish(self, status: int, latency_ms: float | None, attempts: int = 1, error: str | None = None) -> None:
        self.attributes.update({"umbra.status": int(status), "umbra.latency_ms": float(latency_ms or 0.0), "umbra.attempts": attempts})
        if self._span is None:
            return
        try:
            from opentelemetry.trace import Status, StatusCode

            for k, v in self.attributes.items():
                self._span.set_attribute(k, v)
            if status and status < 400:
                self._span.set_status(Status(StatusCode.OK))
            else:
                self._span.set_status(Status(StatusCode.ERROR, (error or f"status {status}")[:256]))
        except Exception:  # pragma: no cover
            pass


@contextmanager
def candidate_span(candidate: Any, correlation_id: str) -> Iterator[_Span]:
    configure()
    attrs = {
        "umbra.candidate_id": candidate.id,
        "umbra.provider_type": candidate.type,
        "umbra.correlation_id": correlation_id,
        "umbra.model": candidate.model,
    }
    if _tracer is None:
        yield _Span(None, attrs)
        return
    from opentelemetry.trace import SpanKind

    with _tracer.start_as_current_span("umbra.candidate_call", kind=SpanKind.CLIENT, attributes=attrs) as span:
        yield _Span(span, attrs)
