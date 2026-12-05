"""Exercise the installed Codex CLI with a deterministic localhost model fixture."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


TASK = "把这份虚构会议纪要整理成会后待办，保留负责人和期限。"
SKILL = r"协作\meeting-actions"
MARKER = "[DEMO-MEETING]"
CALL_ID = "skillhub_fixture_call"


def find_route_tool(tools, namespace=None):
    for tool in tools:
        name = tool.get("name") or ""
        if name.endswith("route_task"):
            return name, namespace
        nested = find_route_tool(tool.get("tools", []), name or namespace)
        if nested:
            return nested
    return None


class ResponsesFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        if self.path != "/v1/responses" or self.headers.get("Authorization"):
            self.send_error(400)
            return

        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        route_tool = find_route_tool(body.get("tools", []))
        result_seen = any(
            isinstance(item, dict)
            and item.get("type") == "function_call_output"
            and item.get("call_id") == CALL_ID
            and MARKER in json.dumps(item, ensure_ascii=False)
            for item in body.get("input", [])
        )
        marker_seen = MARKER in json.dumps(body, ensure_ascii=False)
        count = len(self.server.requests)
        self.server.requests.append({"routeTool": bool(route_tool), "marker": marker_seen, "toolOutput": result_seen})
        response_id = f"fixture-response-{count}"

        if count == 0 and route_tool and not marker_seen:
            name, namespace = route_tool
            item = {
                "type": "function_call", "id": "fc_skill_hub", "call_id": CALL_ID, "name": name,
                "arguments": json.dumps({"task": TASK, "readMatched": True}, ensure_ascii=False),
            }
            if namespace:
                item["namespace"] = namespace
        elif count == 1 and result_seen:
            item = {
                "type": "message", "id": "msg_skill_hub", "role": "assistant",
                "content": [{"type": "output_text", "text": MARKER}],
            }
        else:
            self.send_error(422)
            return

        frames = [
            {"type": "response.created", "response": {"id": response_id}},
            {"type": "response.output_item.done", "item": item},
            {"type": "response.completed", "response": {
                "id": response_id, "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2},
            }},
        ]
        payload = "".join(
            f"event: {frame['type']}\ndata: {json.dumps(frame, ensure_ascii=False)}\n\n" for frame in frames
        ).encode("utf8")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def verify(codex, pwsh, timeout):
    release = Path(__file__).resolve().parent.parent
    shell = [pwsh, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]
    with tempfile.TemporaryDirectory(prefix="skill-hub-codex-wire-") as directory:
        temp = Path(directory)
        fixture = temp / "sample"
        setup = subprocess.run(
            shell + [str(release / "examples/setup-demo.ps1"), "-Destination", str(fixture)],
            capture_output=True, check=True, timeout=90,
        )
        sample = json.loads(setup.stdout)
        trace = fixture / "wire-evidence.jsonl"
        home = temp / "codex-home"
        home.mkdir()
        env = dict(os.environ, CODEX_HOME=str(home), NO_PROXY="127.0.0.1,localhost")
        for name in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_BASE_URL"):
            env.pop(name, None)

        with ThreadingHTTPServer(("127.0.0.1", 0), ResponsesFixture) as server:
            server.requests = []
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                provider = (
                    f'name="Skill Hub Fixture",base_url="http://127.0.0.1:{server.server_port}/v1",'
                    'wire_api="responses",requires_openai_auth=false,supports_websockets=false,'
                    'request_max_retries=0,stream_max_retries=0,stream_idle_timeout_ms=10000'
                )
                mcp_args = shell[1:] + [sample["tool"], "mcp", "-Evidence", str(trace)]
                command = [
                    codex, "exec", "--ignore-user-config", "--ephemeral", "--json",
                    "--skip-git-repo-check", "--sandbox", "read-only", "-C", sample["project"],
                    "-c", 'model_provider="skill_hub_fixture"',
                    "-c", "model_providers.skill_hub_fixture={" + provider + "}",
                    "-c", "mcp_servers.skill_hub.command=" + json.dumps(pwsh),
                    "-c", "mcp_servers.skill_hub.required=true",
                    "-c", "mcp_servers.skill_hub.args=" + json.dumps(mcp_args, ensure_ascii=False),
                    "-m", "fixture-model", TASK,
                ]
                run = subprocess.run(command, env=env, capture_output=True, timeout=timeout)
                requests = server.requests
            finally:
                server.shutdown()
                worker.join(5)

        events = []
        for line in run.stdout.splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                continue
        completed = any(event.get("type") == "turn.completed" for event in events)
        applied = any(
            event.get("item", {}).get("type") == "agent_message" and MARKER in event["item"].get("text", "")
            for event in events
        )
        evidence = None
        if trace.is_file():
            checked = subprocess.run(
                shell + [sample["tool"], "evidence-check", str(trace), "matched", SKILL],
                capture_output=True, timeout=20,
            )
            if checked.stdout.startswith(b"{"):
                evidence = json.loads(checked.stdout)
        passed = bool(run.returncode == 0 and completed and applied and evidence and evidence["ok"]
                      and len(requests) == 2 and requests[-1]["toolOutput"])
        return {
            "schema": "skill-hub.codex-loopback.v1",
            "ok": passed,
            "client": "installed Codex CLI",
            "provider": "deterministic loopback fixture",
            "cliExit": run.returncode, "requests": requests,
            "turnCompleted": completed, "responseMarker": applied, "evidence": evidence,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", default="codex.exe")
    parser.add_argument("--pwsh", default="pwsh.exe")
    parser.add_argument("--timeout", type=int, choices=range(15, 121), metavar="15-120", default=45)
    args = parser.parse_args()
    codex = shutil.which(args.codex)
    pwsh = shutil.which(args.pwsh)
    if not codex or not pwsh:
        parser.error("Provide native Codex and PowerShell executables using --codex and --pwsh.")
    try:
        result = verify(str(Path(codex).resolve()), str(Path(pwsh).resolve()), args.timeout)
    except subprocess.TimeoutExpired:
        result = {"schema": "skill-hub.codex-loopback.v1", "ok": False, "state": "timeout"}
    print(json.dumps(result, ensure_ascii=True, indent=2))
    return int(not result["ok"])


if __name__ == "__main__":
    raise SystemExit(main())
