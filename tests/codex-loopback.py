"""Exercise the installed Codex CLI with a deterministic localhost model fixture."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


CASES = {
    "meeting": ("把这份虚构会议纪要整理成会后待办，保留负责人和期限。",
                "matched", (r"协作\meeting-actions",), "[DEMO-MEETING]"),
    "release": ("给虚构软件做发布检查，仅做技术验收。",
                "matched", (r"发布\release-checklist",), "[DEMO-RELEASE]"),
    "ambiguous": ("帮我给虚构软件做发布检查。",
                  "ambiguous", (r"发布\release-checklist", r"发布\release-announcement"), "请确认是技术验收还是对外公告？"),
    "unrelated": ("给出一个植物拉丁学名的排版示例。",
                  "no-match", (), "属名首字母大写，种加词小写。"),
    "fallback": ("Normalize bibliography identifiers consistently across this draft.",
                 "fallback", (r"writing\bibliography-guide",), "[DEMO-FALLBACK]"),
}
CALL_ID = "skillhub_fixture_call"
SEARCH_ID = "skillhub_fixture_search"
READ_ID = "skillhub_fixture_read"


def find_tool(tools, suffix, namespace=None):
    for tool in tools:
        name = tool.get("name") or ""
        if name.endswith(suffix):
            return name, namespace
        nested = find_tool(tool.get("tools", []), suffix, name or namespace)
        if nested:
            return nested
    return None


def tool_output(body, call_id):
    for item in body.get("input", []):
        if isinstance(item, dict) and item.get("type") == "function_call_output" and item.get("call_id") == call_id:
            return item.get("output")
    return None


def find_payload(payload, key):
    if isinstance(payload, str):
        try:
            return find_payload(json.loads(payload), key)
        except ValueError:
            return None
    if isinstance(payload, list):
        for part in payload:
            result = find_payload(part, key)
            if result:
                return result
    if isinstance(payload, dict):
        if key in payload:
            return payload
        return find_payload(payload.get("text") or payload.get("content"), key)
    return None


def make_call(tool, call_id, arguments):
    name, namespace = tool
    item = {
        "type": "function_call", "id": "fc_" + call_id, "call_id": call_id, "name": name,
        "arguments": json.dumps(arguments, ensure_ascii=False),
    }
    if namespace:
        item["namespace"] = namespace
    return item


class ResponsesFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        if self.path != "/v1/responses" or self.headers.get("Authorization"):
            self.send_error(400)
            return

        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        tools = body.get("tools", [])
        route_tool = find_tool(tools, "route_task")
        read_tool = find_tool(tools, "read_skill")
        task, status, skill_ids, reply = self.server.case
        single = not self.server.split_calls
        final_step = 1 if single else 2
        if status == "fallback":
            final_step = 3
        delivered = tool_output(body, CALL_ID if single else READ_ID)
        marker_seen = "[DEMO-" in json.dumps(body, ensure_ascii=False)
        if status == "matched":
            result_seen = reply in json.dumps(delivered, ensure_ascii=False)
        elif status == "fallback":
            result_seen = reply in json.dumps(tool_output(body, READ_ID), ensure_ascii=False)
        else:
            decision = find_payload(delivered, "status")
            result_seen = bool(decision and decision["status"] == status and not marker_seen
                               and decision.get("selected") is None and "content" in decision and decision["content"] is None
                               and {entry["id"] for entry in decision["candidates"]} == set(skill_ids))
        count = len(self.server.requests)
        self.server.requests.append({"routeTool": bool(route_tool), "marker": marker_seen, "toolOutput": result_seen})
        response_id = f"fixture-response-{count}"

        if count == 0 and route_tool and not marker_seen:
            item = make_call(route_tool, CALL_ID, {"task": task, "readMatched": single})
        elif status == "fallback" and count == 1 and not marker_seen:
            decision = find_payload(tool_output(body, CALL_ID), "status")
            search_tool = find_tool(tools, "search_skills")
            if (not decision or decision["status"] != "no-match" or "content" not in decision
                    or decision["content"] is not None or not search_tool):
                self.send_error(422)
                return
            item = make_call(search_tool, SEARCH_ID, {"query": "bibliography identifiers"})
        elif status == "fallback" and count == 2 and read_tool and not marker_seen:
            search = find_payload(tool_output(body, SEARCH_ID), "skills") or {}
            chosen = next((candidate for candidate in search.get("skills", []) if candidate["id"] in skill_ids), None)
            if not chosen or not re.fullmatch("[0-9a-fA-F]{64}", chosen.get("sha256") or ""):
                self.send_error(422)
                return
            item = make_call(read_tool, READ_ID, {"id": chosen["id"], "expectedSha256": chosen["sha256"]})
        elif not single and count == 1 and read_tool and not marker_seen:
            decision = find_payload(tool_output(body, CALL_ID), "status") or {}
            selected = decision.get("selected") or {}
            if selected.get("id") not in skill_ids or not re.fullmatch("[0-9a-fA-F]{64}", selected.get("sha256", "")):
                self.send_error(422)
                return
            item = make_call(read_tool, READ_ID, {"id": selected["id"], "expectedSha256": selected["sha256"]})
        elif count == final_step and result_seen:
            item = {
                "type": "message", "id": "msg_skill_hub", "role": "assistant",
                "content": [{"type": "output_text", "text": reply}],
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


def verify(codex, pwsh, timeout, split_calls, case_name):
    task, status, skill_ids, reply = CASES[case_name]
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
        if status == "fallback":
            entry = fixture / "examples/skills/writing/bibliography-guide/SKILL.md"
            entry.parent.mkdir(parents=True)
            entry.write_text("---\nname: bibliography-guide\ndescription: Normalize bibliography identifiers.\n---\n\n"
                             + reply + "\n", encoding="utf8")
            subprocess.run(shell + [sample["tool"], "index"], capture_output=True, check=True, timeout=45)
        trace = fixture / "wire-evidence.jsonl"
        home = temp / "codex-home"
        home.mkdir()
        env = dict(os.environ, CODEX_HOME=str(home), NO_PROXY="127.0.0.1,localhost")
        for name in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_BASE_URL"):
            env.pop(name, None)

        with ThreadingHTTPServer(("127.0.0.1", 0), ResponsesFixture) as server:
            server.requests = []
            server.split_calls = split_calls
            server.case = CASES[case_name]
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
                    "-m", "fixture-model", task,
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
            event.get("item", {}).get("type") == "agent_message" and reply == event["item"].get("text")
            for event in events
        )
        evidence = None
        if trace.is_file():
            expected_id = list(skill_ids) if status in ("matched", "fallback") else []
            checked = subprocess.run(
                shell + [sample["tool"], "evidence-check", str(trace), status] + expected_id,
                capture_output=True, timeout=20,
            )
            if checked.stdout.startswith(b"{"):
                evidence = json.loads(checked.stdout)
        expected_requests = 3 if split_calls else 2
        mode = "separate-route-and-read" if split_calls else "combined-route-and-read"
        if status == "fallback":
            expected_requests = 4
            mode = "keyword-fallback-and-read"
        elif status != "matched":
            mode = "route-without-read"
        passed = bool(run.returncode == 0 and completed and applied and evidence and evidence["ok"]
                      and len(requests) == expected_requests and requests[-1]["toolOutput"])
        return {
            "schema": "skill-hub.codex-loopback.v1",
            "ok": passed,
            "client": "installed Codex CLI",
            "provider": "deterministic loopback fixture",
            "case": case_name,
            "mode": mode,
            "cliExit": run.returncode, "requests": requests,
            "turnCompleted": completed, "responseMarker": applied, "evidence": evidence,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", default="codex.exe")
    parser.add_argument("--pwsh", default="pwsh.exe")
    parser.add_argument("--timeout", type=int, choices=range(15, 121), metavar="15-120", default=45)
    parser.add_argument("--case", choices=CASES, default="meeting")
    parser.add_argument("--split-calls", action="store_true", help="Verify the compatible two-tool path")
    args = parser.parse_args()
    if args.split_calls and CASES[args.case][1] != "matched":
        parser.error("--split-calls needs a case with one matching skill.")
    codex = shutil.which(args.codex)
    pwsh = shutil.which(args.pwsh)
    if not codex or not pwsh:
        parser.error("Provide native Codex and PowerShell executables using --codex and --pwsh.")
    try:
        result = verify(str(Path(codex).resolve()), str(Path(pwsh).resolve()), args.timeout, args.split_calls, args.case)
    except subprocess.TimeoutExpired:
        result = {"schema": "skill-hub.codex-loopback.v1", "ok": False, "state": "timeout"}
    print(json.dumps(result, ensure_ascii=True, indent=2))
    return int(not result["ok"])


if __name__ == "__main__":
    raise SystemExit(main())
