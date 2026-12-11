"""Optional request tracing with OpenTelemetry, for SigNoz or any OTLP backend.

Off unless OTEL_EXPORTER_OTLP_ENDPOINT is set. Settings come from the standard
OpenTelemetry environment variables (put them in kb.env or .env, never in code):

  OTEL_EXPORTER_OTLP_ENDPOINT   SigNoz Cloud: https://ingest.<region>.signoz.cloud:443
                                self-hosted:  http://<host>:4318
  OTEL_EXPORTER_OTLP_HEADERS    SigNoz Cloud only: signoz-ingestion-key=<key>
  OTEL_SERVICE_NAME             e.g. kb-prod or kb-staging (default: kb)

Spans hold the method, URL path, route, status and timing of each request, and the
logged-in username as enduser.id. Request and response bodies and headers (questions,
answers, passwords) are not recorded.
"""
from __future__ import annotations

import os

_provider = None


def setup(app) -> bool:
    """Instrument the FastAPI app if an endpoint is configured. Returns True if on."""
    global _provider
    if not os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT", "").strip():
        return False
    from opentelemetry import trace
    from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
    from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
    from opentelemetry.sdk.resources import Resource
    from opentelemetry.sdk.trace import TracerProvider
    from opentelemetry.sdk.trace.export import BatchSpanProcessor

    os.environ.setdefault("OTEL_SERVICE_NAME", "kb")
    _provider = TracerProvider(resource=Resource.create())
    _provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(_provider)
    FastAPIInstrumentor.instrument_app(app, tracer_provider=_provider, excluded_urls="api/health")
    return True


def set_user(name) -> None:
    """Record who made the current request (only after a successful login)."""
    if _provider is None or not name:
        return
    from opentelemetry import trace
    trace.get_current_span().set_attribute("enduser.id", str(name))


def shutdown() -> None:
    """Send any spans still buffered; call when the server stops."""
    if _provider is not None:
        _provider.shutdown()
