from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from urllib.error import URLError, HTTPError
from urllib.request import Request, urlopen


def ask_llm(endpoint: str, model: str, title: str, context: list[str], table_rows: list[dict]) -> str:
    prompt = "\n".join(
        [
            f"You are writing a short analytical note for a report section titled: {title}",
            "",
            "Use the table below to produce 3-5 concise sentences.",
            "Focus on trend, risk, forecast shape, and what deserves monitoring next.",
            "Do not mention being an AI model.",
            "",
            "Context:",
            *context,
            "",
            "Tabular data:",
            json.dumps(table_rows, indent=2),
        ]
    )
    payload = {
        "model": model,
        "temperature": 0.2,
        "messages": [
            {"role": "system", "content": "You write sober market-risk report commentary."},
            {"role": "user", "content": prompt},
        ],
    }
    req = Request(
        endpoint,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urlopen(req, timeout=120) as response:
        parsed = json.loads(response.read().decode("utf-8"))
    choices = parsed.get("choices") or []
    if not choices:
        raise RuntimeError("LLM response missing choices")
    first = choices[0]
    if isinstance(first, dict):
        message = first.get("message")
        if isinstance(message, dict) and "content" in message:
            return str(message["content"])
        if "text" in first:
            return str(first["text"])
    raise RuntimeError("LLM response missing message content")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", default="reports/state/report_state.json")
    parser.add_argument("--output", default="reports/state/report_state_plus_ai.json")
    parser.add_argument("--endpoint", default="http://127.0.0.1:8081/v1/chat/completions")
    parser.add_argument("--model", default="qwen2.5-coder-32b-instruct-q4_k_m.gguf")
    parser.add_argument("--require-ai", action="store_true")
    args = parser.parse_args()

    state = json.loads(Path(args.input).read_text())
    ai_requests = state.get("ai_requests", {})
    tables = state.get("tables", {})
    ai_analysis: dict[str, str] = {}

    for key, request in ai_requests.items():
        table_rows = tables.get(request["table_key"], [])
        try:
            ai_analysis[key] = ask_llm(
                args.endpoint,
                args.model,
                request["title"],
                request.get("context", []),
                table_rows,
            )
        except (URLError, HTTPError, TimeoutError, RuntimeError) as exc:
            if args.require_ai:
                print("LLM FAILURE", file=sys.stderr)
                print(str(exc), file=sys.stderr)
                return 1
            ai_analysis[key] = f"AI analysis unavailable: {exc}"

    state["ai_analysis"] = ai_analysis
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output).write_text(json.dumps(state, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
