from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from urllib.error import URLError, HTTPError
from urllib.request import Request, urlopen


def ask_llm(endpoint: str, model: str, title: str, context: list[str], table_rows: list[dict]) -> tuple[str, str]:
    prompt = "\n".join(
        [
            f"You are writing an analytical note for a report section titled: {title}",
            "",
            "Use the provided tabular data to produce a comprehensive interpretation.",
            "You MUST make an opinionated decision about the future trajectory of these signals based on the attached data.",
            "Do not restrict yourself to a specific length. Explain the implications of the data thoroughly.",
            "When analyzing dual-forecasts, explicitly contrast the 12-month Prophet baseline against the 2026-only ARIMA momentum model.",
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
            {"role": "system", "content": "You write sober, highly opinionated, and forward-looking market-risk report commentary."},
            {"role": "user", "content": prompt},
        ],
    }
    req = Request(
        endpoint,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urlopen(req, timeout=300) as response:
        parsed = json.loads(response.read().decode("utf-8"))
    choices = parsed.get("choices") or []
    if not choices:
        raise RuntimeError("LLM response missing choices")
    first = choices[0]
    if isinstance(first, dict):
        message = first.get("message")
        if isinstance(message, dict) and "content" in message:
            return prompt, str(message["content"])
        if "text" in first:
            return prompt, str(first["text"])
    raise RuntimeError("LLM response missing message content")

import concurrent.futures

def process_request(key, request, tables, args):
    table_rows = tables.get(request["table_key"], [])
    try:
        prompt_text, response_text = ask_llm(
            args.endpoint,
            args.model,
            request["title"],
            request.get("context", []),
            table_rows,
        )
        return key, prompt_text, response_text
    except Exception as exc:
        return key, "Prompt generation failed.", f"AI analysis unavailable: {exc}"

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
    ai_prompts: dict[str, str] = {}

    for key, request in ai_requests.items():
        print(f"Generating AI analysis for: {key}...")
        table_rows = tables.get(request["table_key"], [])
        try:
            prompt_text, response_text = ask_llm(
                args.endpoint,
                args.model,
                request["title"],
                request.get("context", []),
                table_rows,
            )
            ai_prompts[key] = prompt_text
            ai_analysis[key] = response_text
            print(f"Successfully generated analysis for: {key}")
        except Exception as exc:
            if args.require_ai:
                print(f"LLM FAILURE on {key}: {exc}", file=sys.stderr)
                return 1
            ai_prompts[key] = "Prompt generation failed."
            ai_analysis[key] = f"AI analysis unavailable: {exc}"
            print(f"Failed to generate analysis for: {key} ({exc})")

    state["ai_analysis"] = ai_analysis
    state["ai_prompts"] = ai_prompts
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output).write_text(json.dumps(state, indent=2))
    print(f"Saved completed state to {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
