
import asyncio
import random
import time
from contextlib import asynccontextmanager
from pathlib import Path

import httpx
import structlog
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, PlainTextResponse
from opentelemetry import trace
from opentelemetry.exporter.jaeger.thrift import JaegerExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.sdk.resources import SERVICE_NAME, Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST
from starlette.middleware.base import BaseHTTPMiddleware

# ---------- Prometheus метрики ----------
REQUESTS = Counter(
    "http_requests_total", "Total HTTP requests", ["endpoint", "method"]
)
ERRORS = Counter(
    "http_errors_total", "Total HTTP errors", ["endpoint", "status"]
)
HISTOGRAM = Histogram(
    "http_request_duration_seconds",
    "HTTP request duration in seconds",
    ["endpoint"],
    buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10),
)

# ---------- OpenTelemetry инициализация ----------
resource = Resource(attributes={SERVICE_NAME: "demo-service"})
provider = TracerProvider(resource=resource)
jaeger_exporter = JaegerExporter(
    agent_host_name="jaeger",  # имя сервиса в docker-compose
    agent_port=6831,
)
provider.add_span_processor(BatchSpanProcessor(jaeger_exporter))
trace.set_tracer_provider(provider)
tracer = trace.get_tracer(__name__)

# ---------- Структурированный логгер ----------
structlog.configure(
    processors=[
        structlog.stdlib.filter_by_level,
        structlog.processors.TimeStamper(fmt="iso"),
        structlog.processors.JSONRenderer(),
    ]
)
logger = structlog.get_logger()

# ---------- FastAPI приложение ----------
@asynccontextmanager
async def lifespan(app: FastAPI):
    # HTTP-клиент для внутренних запросов в /load
    app.state.httpx_client = httpx.AsyncClient(base_url="http://localhost:8000")
    yield
    await app.state.httpx_client.aclose()

app = FastAPI(lifespan=lifespan)

# ---------- Middleware для логирования и метрик ----------
class LoggingMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        start_time = time.perf_counter()
        endpoint = request.url.path

        # Извлекаем trace_id из текущего span
        span = trace.get_current_span()
        trace_id = span.get_span_context().trace_id if span else None
        trace_id_hex = f"{trace_id:032x}" if trace_id else "no-trace"

        logger.info(
            "request_start",
            method=request.method,
            path=endpoint,
            trace_id=trace_id_hex,
        )

        try:
            response = await call_next(request)
        except Exception as e:
            logger.error(
                "request_exception",
                exc_info=e,
                trace_id=trace_id_hex,
            )
            raise

        duration = time.perf_counter() - start_time
        logger.info(
            "request_end",
            method=request.method,
            path=endpoint,
            status=response.status_code,
            duration_ms=round(duration * 1000, 2),
            trace_id=trace_id_hex,
        )

        REQUESTS.labels(endpoint=endpoint, method=request.method).inc()
        HISTOGRAM.labels(endpoint=endpoint).observe(duration)
        if response.status_code >= 400:
            ERRORS.labels(endpoint=endpoint, status=response.status_code).inc()

        return response

app.add_middleware(LoggingMiddleware)

# Инструментирование OpenTelemetry
FastAPIInstrumentor.instrument_app(app, tracer_provider=provider)

# ---------- Статические файлы ----------
HTML_PATH = Path(__file__).parent / "web.html"
CSS_PATH = Path(__file__).parent / "design.css"

@app.get("/", response_class=HTMLResponse)
async def root():
    if not HTML_PATH.exists():
        return HTMLResponse("<h1>web.html not found</h1>", status_code=404)
    return HTMLResponse(HTML_PATH.read_text(encoding="utf-8"))

@app.get("/design.css", response_class=PlainTextResponse)
async def css():
    if not CSS_PATH.exists():
        return PlainTextResponse("/* design.css not found */", status_code=404)
    return PlainTextResponse(CSS_PATH.read_text(encoding="utf-8"), media_type="text/css")

# ---------- Метрики ----------
@app.get("/metrics")
async def metrics():
    return PlainTextResponse(generate_latest(), media_type=CONTENT_TYPE_LATEST)

# ---------- Эндпоинты для кнопок ----------
@app.post("/error")
async def create_error():
    """Возвращает 500 и увеличивает счётчик ошибок."""
    logger.error("Manual error triggered", endpoint="/error")
    return PlainTextResponse("Internal Server Error", status_code=500)

@app.post("/delay")
async def create_delay():
    """Спит 1–3 секунды, затем возвращает успех."""
    delay = random.uniform(1.0, 3.0)
    await asyncio.sleep(delay)
    logger.info(f"Delayed response after {delay:.2f}s", endpoint="/delay")
    return {"status": "ok", "delay_seconds": round(delay, 2)}

@app.post("/load")
async def generate_load():
    """
    Делает 50 параллельных запросов к /delay (имитация нагрузки).
    Возвращает статистику.
    """
    async def fire_request():
        async with app.state.httpx_client as client:
            resp = await client.post("/delay", timeout=10.0)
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

    logger.info(
        "Load test completed",
        total=len(results),
        ok=ok,
        errors=errors,
        avg_duration_ms=round((total_time / len(results)) * 1000, 2) if results else 0,
    )
    return {
        "total": len(results),
        "ok": ok,
        "errors": errors,
        "avg_duration_ms": round((total_time / len(results)) * 1000, 2) if results else 0,
    }