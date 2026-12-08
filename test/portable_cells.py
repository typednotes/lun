"""Exercise Lun's file-backed portable graph registry and authenticated HTTP."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

binary = Path(sys.argv[1]).resolve(strict=True)
fixtures = Path(sys.argv[2]).resolve(strict=True)
with tempfile.TemporaryDirectory(prefix="lun-precompiled-graph-") as temporary:
    scratch = Path(temporary)
    plan_dir = scratch / "plans"
    plan_dir.mkdir()
    plan_file = plan_dir / "increment.json"
    plan = json.loads((fixtures / "plan.json").read_text())
    events = json.loads((fixtures / "events.json").read_text())
    query = dict(method="POST", path="/v0/cell-graphs/increment", body=dict(events=events))
    env = dict(os.environ, LUN_WORKDIR=str(scratch / "work"), LUN_TOKEN="test-portable-cells",
               LUN_CELL_GRAPH_DIR=str(plan_dir), LUN_CELL_GRAPH_KEYRING=str(fixtures / "compiler.gpg"))
    packages = scratch / "packages"
    packages.mkdir()
    env["LUN_CELL_PACKAGE_DIR"] = str(packages)
    for key in ("LUN_CELL_SIGNING_KEY", "LUN_CELL_SIGNING_HOME", "LUN_CELL_KEYRING"):
        env.pop(key, None)

    def select(filename):
        plan["placements"][0]["package"] = json.loads((fixtures / filename).read_text())
        publish()

    def publish():
        staged = plan_dir / "next.json"
        staged.write_text(json.dumps(plan))
        staged.replace(plan_file)

    def verify(trace):
        assert [x["next"] for x in trace["nodes"][-1]["events"]] == [42, 2**60+2]

    select("increment.json")
    with subprocess.Popen([binary, "cli"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=env) as cli:
        def request():
            cli.stdin.write(json.dumps(query) + "\n")
            cli.stdin.flush()
            return json.loads(cli.stdout.readline())
        first = request()
        assert first["status"] == 200, first
        verify(first["body"])
        plan["placements"][0]["package"]["pin"] = "0" * 64
        publish()
        assert request()["status"] == 422
        select("increment-new.json")
        second = request()
        assert second["status"] == 200, second
        verify(second["body"])
        select("increment-archive.json")
        archived = request()
        assert archived["status"] == 200, archived
        verify(archived["body"])
        locked = json.loads((fixtures / "locked-plan.json").read_text())
        selected = locked["closure"]["packages"].pop()
        plan = locked
        publish()
        assert request()["status"] == 422  # Missing exact package from the store.
        original = json.loads((fixtures / "increment-archive.json").read_text())
        assert original["pin"] == selected["pin"]
        archive = Path(original["location"])
        shutil.copyfile(archive, packages / (selected["pin"] + ".cell"))
        cached = request()
        assert cached["status"] == 200, cached
        verify(cached["body"])
        cli.stdin.close()
        assert cli.wait(timeout=10) == 1  # includes the intentional bad pin

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        env["LUN_PORT"] = str(sock.getsockname()[1])
    with subprocess.Popen([binary, "serve"], env=env, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as server:
        try:
            base = f"http://127.0.0.1:{env['LUN_PORT']}"
            for i in range(50):
                try:
                    with urllib.request.urlopen(base+"/_health", timeout=1) as response:
                        if response.status == 200:
                            break
                except OSError:
                    time.sleep(.1)
            def post(token=None):
                headers = {"Content-Type":"application/json"}
                if token is not None:
                    headers["Authorization"] = f"Bearer {token}"
                req = urllib.request.Request(base + query["path"], json.dumps(query["body"]).encode(), headers)
                with urllib.request.urlopen(req,timeout=10) as response:
                    return json.load(response)
            try:
                post()
            except urllib.error.HTTPError as error:
                assert error.code == 401, error
            else:
                raise AssertionError("the precompiled graph endpoint accepted an unauthenticated request")
            verify(post(env["LUN_TOKEN"]))
        finally:
            server.terminate()
            server.wait(timeout=5)
print("PASS: Lun hot-loads a new signed plan, rejects a bad pin, and requires HTTP authentication")
