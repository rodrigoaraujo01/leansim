#!/usr/bin/env python3
"""Drive the built leansim over newline-delimited MCP. Run from the repo root."""
import base64
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import uuid

server = subprocess.Popen([".build/debug/leansim", "mcp"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True)
name = "leansim-test-" + str(uuid.uuid4())
device = None
request_id = 0
transcript = []
screenshot = Path(".build/phase1-demo.png")


def record(prefix, obj):
    line = prefix + " " + json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    transcript.append(line)
    print(line, flush=True)


def rpc(method, params, notify=False):
    global request_id
    request = {"jsonrpc": "2.0", "method": method, "params": params}
    if not notify:
        request_id += 1
        request["id"] = request_id
    record("→", request)
    server.stdin.write(json.dumps(request) + "\n")
    server.stdin.flush()
    if notify:
        return
    while True:
        response = json.loads(server.stdout.readline())
        if "id" in response:
            break
    assert response["id"] == request_id and "result" in response, response
    result = response["result"]
    assert not result.get("isError"), result
    if method == "tools/list":
        record("←", {"id": request_id, "tools": [t["name"] for t in result["tools"]]})
    elif params.get("name") not in ("ui_tree", "screenshot"):
        record("←", response)
    return result


def call(tool, **kwargs):
    args = {"device": device or name, **kwargs}
    result = rpc("tools/call", {"name": tool, "arguments": args})
    return result["content"][0]


def labels(obj):
    if isinstance(obj, list):
        for child in obj:
            yield from labels(child)
    elif isinstance(obj, dict):
        if obj.get("AXLabel"):
            yield obj["AXLabel"]
        yield from labels(obj.get("children", []))


def check_tree(stage, required):
    raw = call("ui_tree")["text"]
    tree = json.loads(raw)
    Path(f".build/{stage}.json").write_text(raw)
    found = list(labels(tree))
    record("←", {"id": request_id, "AXLabel": found[:40]})
    assert set(required).issubset(found), found


try:
    rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                       "clientInfo": {"name": "phase1-demo", "version": "1"}})
    rpc("notifications/initialized", {}, notify=True)
    rpc("tools/list", {})
    device = call("create_lean_device", model="iPhone 18 Pro",
                  runtime="com.apple.CoreSimulator.SimRuntime.iOS-27-2", profile="stock")["text"]
    uuid.UUID(device)
    call("boot")
    call("launch", bundle="com.apple.Preferences", args=["-AppleLanguages", "(en)"])
    call("wait_for", text="General", timeout=60)
    check_tree("settings", ["General"])
    call("tap", label="General")
    call("wait_for", id="com.apple.settings.general.about", timeout=15)
    check_tree("general", ["General", "About", "Keyboard"])
    image = call("screenshot", scale=0.5, path=str(screenshot))
    assert image["type"] == "image" and image["mimeType"] == "image/png"
    png = base64.b64decode(image["data"], validate=True)
    assert png.startswith(b"\x89PNG\r\n\x1a\n") and screenshot.read_bytes() == png
    record("←", {"id": request_id, "type": image["type"], "mimeType": image["mimeType"],
                 "pixels": struct.unpack(">II", png[16:24]), "bytes": len(png),
                 "sha256": hashlib.sha256(png).hexdigest()})
finally:
    try:
        if device:
            try:
                call("shutdown")
            finally:
                call("delete")
    finally:
        server.stdin.close()
        server.wait(timeout=10)

Path("docs/phase1-demo.md").write_text(
    "# Phase 1 headless Settings demo\n\n"
    "Run `swift build` and `python3 scripts/phase1-demo.py` from the repository root. "
    "The script starts `leansim mcp` and uses only its stdio tools for simulator operations. "
    "It checks for General, About and Keyboard after the tap, then verifies that the saved "
    "PNG matches the returned image byte for byte.\n\n"
    "Requests and responses are shown in order. The tool list is reduced to names, "
    "trees to their first 40 nonempty AXLabel values, and image data to dimensions, size and SHA-256.\n\n"
    "```text\n" + "\n".join(transcript) + "\n```\n")
