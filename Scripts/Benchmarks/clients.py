"""Six clients against a temporary XCTest service. Run from AgentTests only."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time
import uuid

instance = str(uuid.UUID(os.environ["HW_TEST_INSTANCE"]))
helper = sys.argv[1]
clients = []
sampler = Path(__file__).with_name("measure")


def send(client, method, params, token=None):
    frame = dict(jsonrpc="2.0", method=method, params=params)
    if token is not None:
        frame["id"] = token
    client.stdin.write(json.dumps(frame).encode() + b"\n")
    client.stdin.flush()


def receive(client, token):
    if not select.select([client.stdout], [], [], 5)[0]:
        raise TimeoutError("No MCP reply")
    reply = json.loads(client.stdout.readline())
    if reply.get("id") != token or "result" not in reply or reply["result"].get("isError"):
        raise RuntimeError("Unexpected MCP response")


def measure(stage, query=False):
    print("client_load=" + stage, flush=True)
    pids = [os.getppid()] + [client.pid for client in clients]
    with subprocess.Popen([sampler, "15", *map(str, pids)]) as probe:
        count = 0
        latencies = []
        while query and probe.poll() is None:
            start = time.monotonic()
            count += 1
            for client in clients:
                send(client, "tools/call", {"name": "highwater_health"}, count)
            for client in clients:
                receive(client, count)
            latencies.append(time.monotonic() - start)
            time.sleep(max(0, 1 - latencies[-1]))
        if probe.wait(timeout=30):
            raise RuntimeError("Incomplete client measurement")
        if latencies:
            print(f"six_client_batches={count} max_batch_ms={max(latencies)*1000:.2f}", flush=True)


measure("baseline")
try:
    for _ in range(6):
        client = subprocess.Popen([helper, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  env={"HW_TEST_INSTANCE": instance}, bufsize=0)
        clients.append(client)
        send(client, "initialize", {"protocolVersion": "2025-11-25"}, 0)
        receive(client, 0)
        send(client, "notifications/initialized", {})
    measure("idle")
    measure("query", query=True)
    for client in clients:
        send(client, "resources/subscribe", {"uri": "highwater://events"}, 100)
        receive(client, 100)
        if not select.select([client.stdout], [], [], 5)[0]:
            raise TimeoutError("Missing subscription notification")
        notice = json.loads(client.stdout.readline())
        if notice.get("method") != "notifications/resources/updated":
            raise RuntimeError("Invalid resource notification")
    measure("subscribed")
finally:
    for client in clients:
        client.stdin.close()
    for client in clients:
        try:
            client.wait(timeout=3)
        except subprocess.TimeoutExpired:
            client.kill()
            client.wait()
        client.stdout.close()
if any(client.returncode for client in clients):
    raise RuntimeError("A helper failed to exit cleanly")
clients.clear()
measure("disconnected")
