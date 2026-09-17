import asyncio
import random
import time
import json
import os
from datetime import datetime
from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, PlainTextResponse
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST

# ---------- OpenTelemetry ----------
from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.sdk.resources import SERVICE_NAME, Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace import Status, StatusCode

# Настройка OpenTelemetry
resource = Resource(attributes={SERVICE_NAME: "demo-service"})
provider = TracerProvider(resource=resource)

# Читаем endpoint из переменной окружения (в compose: http://jaeger:4318)
otlp_endpoint = os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://jaeger:4318")
# OTLP HTTP exporter ждёт полный путь до /v1/traces
if not otlp_endpoint.endswith("/v1/traces"):
    otlp_endpoint = otlp_endpoint.rstrip("/") + "/v1/traces"

try:
    otlp_exporter = OTLPSpanExporter(endpoint=otlp_endpoint)
    provider.add_span_processor(BatchSpanProcessor(otlp_exporter))
    print(f"✅ OTLP exporter configured → {otlp_endpoint}")
except Exception as e:
    print(f"⚠️ OTLP exporter не настроен: {e}")

trace.set_tracer_provider(provider)
tracer = trace.get_tracer(__name__)

# ---------- Логгер с trace_id ----------
def log(level, message, **kwargs):
    current_span = trace.get_current_span()
    trace_id = None
    if current_span:
        span_context = current_span.get_span_context()
        if span_context and span_context.is_valid:
            trace_id = f"{span_context.trace_id:032x}"

    log_entry = {
        "level": level,
        "message": message,
        "timestamp": datetime.utcnow().isoformat(),
        "trace_id": trace_id or "no-trace",
        **kwargs
    }
    print(json.dumps(log_entry, ensure_ascii=False), flush=True)

# ---------- Prometheus метрики ----------
REQUESTS = Counter("http_requests_total", "Total HTTP requests", ["endpoint", "method"])
ERRORS = Counter("http_errors_total", "Total HTTP errors", ["endpoint", "status"])
HISTOGRAM = Histogram(
    "http_request_duration_seconds",
    "HTTP request duration in seconds",
    ["endpoint"],
    buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10),
)

# ---------- FastAPI ----------
app = FastAPI()

# Инструментируем FastAPI
FastAPIInstrumentor.instrument_app(app)

# ---------- Middleware ----------
@app.middleware("http")
async def log_and_metrics(request: Request, call_next):
    start_time = time.perf_counter()
    endpoint = request.url.path

    with tracer.start_as_current_span(f"HTTP {request.method} {endpoint}") as span:
        span.set_attribute("http.method", request.method)
        span.set_attribute("http.url", str(request.url))

        log("info", "Request started", method=request.method, path=endpoint)

        try:
            response = await call_next(request)
            span.set_attribute("http.status_code", response.status_code)
        except Exception as e:
            log("error", "Request exception", error=str(e))
            span.set_attribute("error", True)
            span.set_status(Status(StatusCode.ERROR, str(e)))
            raise

        duration = time.perf_counter() - start_time
        span.set_attribute("http.duration_ms", duration * 1000)

        log("info", "Request finished",
            method=request.method,
            path=endpoint,
            status=response.status_code,
            duration_ms=round(duration * 1000, 2)
        )

        REQUESTS.labels(endpoint=endpoint, method=request.method).inc()
        HISTOGRAM.labels(endpoint=endpoint).observe(duration)
        if response.status_code >= 400:
            ERRORS.labels(endpoint=endpoint, status=response.status_code).inc()

        return response

# ---------- Пути к файлам ----------
BASE_DIR = Path(__file__).parent
HTML_FILE = BASE_DIR / "web.html"
CSS_FILE = BASE_DIR / "design.css"

# ---------- Эндпоинты ----------
@app.get("/", response_class=HTMLResponse)
async def root():
    try:
        html_content = HTML_FILE.read_text(encoding="utf-8")
        return HTMLResponse(html_content)
    except FileNotFoundError:
        log("error", "HTML file not found", file=str(HTML_FILE))
        return HTMLResponse(f"<h1>Файл web.html не найден!</h1>", status_code=404)

@app.get("/design.css", response_class=PlainTextResponse)
async def css():
    try:
        css_content = CSS_FILE.read_text(encoding="utf-8")
        return PlainTextResponse(css_content, media_type="text/css")
    except FileNotFoundError:
        return PlainTextResponse("/* design.css not found */", status_code=404)

@app.get("/metrics")
async def metrics():
    return PlainTextResponse(generate_latest(), media_type=CONTENT_TYPE_LATEST)

@app.post("/error")
async def create_error():
    with tracer.start_as_current_span("error_endpoint") as span:
        span.set_attribute("http.route", "/error")
        span.set_status(Status(StatusCode.ERROR, "Manual error triggered"))
        span.record_exception(RuntimeError("Manual error triggered"))
        log("error", "Manual error triggered", endpoint="/error")
        return PlainTextResponse("Internal Server Error", status_code=500)

@app.post("/delay")
async def create_delay():
    with tracer.start_as_current_span("delay_endpoint") as span:
        span.set_attribute("http.route", "/delay")
        delay = random.uniform(1.0, 3.0)
        span.set_attribute("delay_seconds", delay)

        # Вложенный спан — медленная операция, видно в водопаде Jaeger
        with tracer.start_as_current_span("slow-dependency") as slow_span:
            slow_span.set_attribute("dependency.name", "fake-slow-service")
            slow_span.set_attribute("dependency.delay_seconds", delay)
            await asyncio.sleep(delay)
            slow_span.set_attribute("dependency.status", "completed")

        log("info", f"Delayed response after {delay:.2f}s", endpoint="/delay")
        return {"status": "ok", "delay_seconds": round(delay, 2)}

@app.post("/load")
async def generate_load():
    with tracer.start_as_current_span("load_endpoint") as span:
        span.set_attribute("http.route", "/load")
        import httpx

        async def fire_request():
            async with httpx.AsyncClient() as client:
                resp = await client.post("http://localhost:8000/delay", timeout=10.0)
                return resp.status_code, resp.elapsed.total_seconds()

        tasks = [fire_request() for _ in range(50)]
        results = await asyncio.gather(*tasks, return_exceptions=True)

        ok = 0
        errors = 0
        total_time = 0.0
        for r in results:
            if isinstance(r, Exception):
                errors += 1
            else:
                status, elapsed = r
                if status == 200:
                    ok += 1
                else:
                    errors += 1
                total_time += elapsed

        log("info", "Load test completed", total=len(results), ok=ok, errors=errors)
        span.set_attribute("load.total", len(results))
        span.set_attribute("load.ok", ok)
        span.set_attribute("load.errors", errors)

        return {
            "total": len(results),
            "ok": ok,
            "errors": errors,
            "avg_duration_ms": round((total_time / len(results)) * 1000, 2) if results else 0,
        }