import os
import socket
import time
from contextlib import asynccontextmanager

import pymysql
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

DB = dict(
    user=os.environ["MYSQL_USER"],
    password=os.environ["MYSQL_PASSWORD"],
    database=os.environ["MYSQL_DATABASE"],
    cursorclass=pymysql.cursors.DictCursor,
    autocommit=True,
    connect_timeout=5,
)
WRITE_HOST = os.environ.get("MYSQL_WRITE_HOST", "mysql-0.mysql")
READ_HOST = os.environ.get("MYSQL_READ_HOST", "mysql-read")
POD_NAME = os.environ.get("POD_NAME", socket.gethostname())


def connect(host):
    return pymysql.connect(host=host, **DB)


def init_db():
    """Create the table on the primary. Retry while MySQL is still starting."""
    for _ in range(30):
        try:
            conn = connect(WRITE_HOST)
            with conn, conn.cursor() as cur:
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS tasks (
                        id INT AUTO_INCREMENT PRIMARY KEY,
                        title VARCHAR(200) NOT NULL,
                        done BOOLEAN NOT NULL DEFAULT FALSE,
                        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    )
                    """
                )
            print("Database ready", flush=True)
            return
        except pymysql.MySQLError as err:
            print(f"Database not ready ({err}), retrying in 2 s", flush=True)
            time.sleep(2)
    raise RuntimeError("Could not reach the database")


@asynccontextmanager
async def lifespan(app):
    init_db()
    yield


app = FastAPI(title="Task app on replicated MySQL", lifespan=lifespan)


class TaskIn(BaseModel):
    title: str = Field(min_length=1, max_length=200)


@app.get("/healthz")
def healthz():
    """Liveness: the app process is alive."""
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    """Readiness: the app can reach the primary database."""
    try:
        conn = connect(WRITE_HOST)
        with conn, conn.cursor() as cur:
            cur.execute("SELECT 1")
        return {"status": "ready"}
    except pymysql.MySQLError:
        raise HTTPException(status_code=503, detail="database not reachable")


@app.get("/api/tasks")
def list_tasks():
    """Reads go to the replicas through the mysql-read Service."""
    conn = connect(READ_HOST)
    with conn, conn.cursor() as cur:
        cur.execute("SELECT @@hostname AS host")
        read_from = cur.fetchone()["host"]
        cur.execute("SELECT id, title, done, created_at FROM tasks ORDER BY id DESC")
        tasks = cur.fetchall()
    for task in tasks:
        task["done"] = bool(task["done"])
        task["created_at"] = str(task["created_at"])
    return {"tasks": tasks, "read_from": read_from, "served_by": POD_NAME}


@app.post("/api/tasks", status_code=201)
def add_task(task: TaskIn):
    """Writes always go to the primary, mysql-0."""
    conn = connect(WRITE_HOST)
    with conn, conn.cursor() as cur:
        cur.execute("INSERT INTO tasks (title) VALUES (%s)", (task.title.strip(),))
        return {"id": cur.lastrowid, "written_to": WRITE_HOST}


@app.patch("/api/tasks/{task_id}")
def toggle_task(task_id: int):
    conn = connect(WRITE_HOST)
    with conn, conn.cursor() as cur:
        cur.execute("UPDATE tasks SET done = NOT done WHERE id = %s", (task_id,))
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="task not found")
    return {"id": task_id, "toggled": True}


@app.delete("/api/tasks/{task_id}")
def delete_task(task_id: int):
    conn = connect(WRITE_HOST)
    with conn, conn.cursor() as cur:
        cur.execute("DELETE FROM tasks WHERE id = %s", (task_id,))
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="task not found")
    return {"id": task_id, "deleted": True}


@app.get("/")
def index():
    return FileResponse(os.path.join(os.path.dirname(__file__), "static", "index.html"))
