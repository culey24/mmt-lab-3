import logging
import os
import socket
import sys
import time

import redis
from flask import Flask, jsonify

APP_PORT = int(os.getenv("APP_PORT", "8000"))
REDIS_HOST = os.getenv("REDIS_HOST", "redis")
REDIS_PORT = int(os.getenv("REDIS_PORT", "6379"))
HOSTNAME = socket.gethostname()

logging.basicConfig(stream=sys.stdout, level=logging.INFO,
                    format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("netlab")

app = Flask(__name__)

db = redis.Redis(host=REDIS_HOST, port=REDIS_PORT,
                 socket_connect_timeout=1, socket_timeout=1)


@app.get("/ping")
def ping():
    return jsonify(pong=True, host=HOSTNAME)


@app.get("/counter")
def counter():
    return jsonify(count=db.incr("netlab:counter"), host=HOSTNAME)


@app.get("/redis-ping")
def redis_ping():
    start = time.perf_counter()
    ok = db.ping()
    latency_ms = (time.perf_counter() - start) * 1000
    return jsonify(ok=bool(ok), latency_ms=round(latency_ms, 3))


@app.errorhandler(redis.RedisError)
def redis_error(exc):
    log.error("Redis %s:%s error: %s", REDIS_HOST, REDIS_PORT, exc)
    return jsonify(ok=False, error=type(exc).__name__, host=HOSTNAME), 503


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=APP_PORT, threaded=True)
