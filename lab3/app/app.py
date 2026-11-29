import os
import time
import psycopg
from flask import Flask, request, redirect, jsonify

app = Flask(__name__)

PRIMARY_DSN = os.environ["PRIMARY_DSN"]
REPLICA_DSN = os.environ["REPLICA_DSN"]


def conn(dsn):
    return psycopg.connect(dsn, autocommit=True)


def ensure_table():
    with conn(PRIMARY_DSN) as c, c.cursor() as cur:
        cur.execute("""
            CREATE TABLE IF NOT EXISTS items (
                id serial primary key,
                txt text not null,
                ts timestamptz default now()
            )
        """)


@app.route("/")
def index():
    return """
    <html><head><meta charset="utf-8"><title>Lab4 replication</title></head>
    <body style="font-family: sans-serif; max-width: 900px; margin: 2em auto;">
      <h1>Lab4 — репликация PostgreSQL</h1>
      <p>
        <form action="/create" method="post" style="display:inline">
          <button type="submit">Создать запись</button>
        </form>
        <form action="/load" method="post" style="display:inline">
          <input name="n" value="500" size="5">
          <button type="submit">Налить нагрузку</button>
        </form>
        <a href="/list" style="margin-left:1em">Записи (с реплики)</a>
      </p>
    </body></html>
    """


@app.post("/create")
def create():
    txt = f"note-{int(time.time()*1000)}"
    with conn(PRIMARY_DSN) as c, c.cursor() as cur:
        cur.execute("INSERT INTO items (txt) VALUES (%s)", (txt,))
    return redirect("/")


@app.post("/load")
def load():
    n = int(request.form.get("n", 500))
    with conn(PRIMARY_DSN) as c, c.cursor() as cur:
        for i in range(n):
            cur.execute("INSERT INTO items (txt) VALUES (%s)", (f"load-{time.time_ns()}-{i}",))
    return redirect("/")


@app.get("/list")
def list_items():
    with conn(REPLICA_DSN) as c, c.cursor() as cur:
        cur.execute("SELECT id, txt, ts FROM items ORDER BY id DESC LIMIT 50")
        rows = cur.fetchall()
    items = "".join(
        f"<tr><td>{r[0]}</td><td>{r[1]}</td><td>{r[2]}</td></tr>" for r in rows
    )
    return f"""
    <html><head><meta charset="utf-8"><title>Items</title></head>
    <body style="font-family: sans-serif; max-width: 900px; margin: 2em auto;">
      <h1>Записи (читаем с реплики)</h1>
      <p><a href="/">← назад</a></p>
      <table border="1" cellpadding="4">
        <tr><th>id</th><th>txt</th><th>ts</th></tr>
        {items}
      </table>
    </body></html>
    """


@app.get("/api/items")
def api_items():
    with conn(REPLICA_DSN) as c, c.cursor() as cur:
        cur.execute("SELECT id, txt, ts FROM items ORDER BY id DESC LIMIT 50")
        rows = cur.fetchall()
    return jsonify([{"id": r[0], "txt": r[1], "ts": r[2].isoformat()} for r in rows])


if __name__ == "__main__":
    # подождать, пока primary будет готов
    for _ in range(30):
        try:
            ensure_table()
            break
        except Exception as e:
            print("waiting for primary:", e, flush=True)
            time.sleep(1)
    app.run(host="0.0.0.0", port=5000)
