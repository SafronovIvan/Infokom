import asyncio
import random
import time
import json
from datetime import datetime
from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, PlainTextResponse
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST

# ---------- OpenTelemetry ----------
from opentelemetry import trace
from opentelemetry.exporter.jaeger.thrift import JaegerExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.sdk.resources import SERVICE_NAME, Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

# Настройка OpenTelemetry
resource = Resource(attributes={SERVICE_NAME: "demo-service"})
provider = TracerProvider(resource=resource)

# Настройка экспорта в Jaeger
jaeger_exporter = JaegerExporter(
    agent_host_name="localhost",  # для локального запуска
    agent_port=6831,
)
provider.add_span_processor(BatchSpanProcessor(jaeger_exporter))
trace.set_tracer_provider(provider)

tracer = trace.get_tracer(__name__)

# ---------- Простой JSON-логгер с trace_id ----------
def log(level, message, **kwargs):
    # Получаем текущий span и trace_id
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

# ---------- FastAPI приложение ----------
app = FastAPI()

# ---------- Middleware для логирования и метрик ----------
@app.middleware("http")
async def log_and_metrics(request: Request, call_next):
    start_time = time.perf_counter()
    endpoint = request.url.path

    # Создаём span для запроса
    with tracer.start_as_current_span(f"HTTP {request.method} {endpoint}") as span:
        span.set_attribute("http.method", request.method)
        span.set_attribute("http.url", str(request.url))
        span.set_attribute("http.route", endpoint)
        
        log("info", "Request started", method=request.method, path=endpoint)

        try:
            response = await call_next(request)
            span.set_attribute("http.status_code", response.status_code)
        except Exception as e:
            log("error", "Request exception", error=str(e))
            span.set_attribute("error", True)
            span.set_attribute("error.message", str(e))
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

# ---------- Инструментируем FastAPI ----------
FastAPIInstrumentor.instrument_app(app)

# ---------- Пути к файлам ----------
BASE_DIR = Path(__file__).parent
HTML_FILE = BASE_DIR / "web.html"
CSS_FILE = BASE_DIR / "design.css"

# ---------- Эндпоинты ----------
@app.get("/", response_class=HTMLResponse)
async def root():
    with tracer.start_as_current_span("root_endpoint") as span:
        span.set_attribute("http.route", "/")
        try:
            html_content = HTML_FILE.read_text(encoding="utf-8")
            log("info", "Root page served")
            return HTMLResponse(html_content)
        except FileNotFoundError:
            log("error", "HTML file not found", file=str(HTML_FILE))
            return HTMLResponse(f"<h1>Файл web.html не найден!</h1><p>Путь: {HTML_FILE}</p>", status_code=404)
        except Exception as e:
            log("error", "Error reading HTML file", error=str(e))
            return HTMLResponse(f"<h1>Ошибка чтения файла</h1><pre>{str(e)}</pre>", status_code=500)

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
        log("error", "Manual error triggered", endpoint="/error")
        return PlainTextResponse("Internal Server Error", status_code=500)

@app.post("/delay")
async def create_delay():
    with tracer.start_as_current_span("delay_endpoint") as span:
        span.set_attribute("http.route", "/delay")
        delay = random.uniform(1.0, 3.0)
        await asyncio.sleep(delay)
        log("info", f"Delayed response after {delay:.2f}s", endpoint="/delay")
        span.set_attribute("delay_seconds", delay)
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