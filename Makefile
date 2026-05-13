SHELL := /bin/zsh

PYTHON := .venv/bin/python
PIP := .venv/bin/pip
COLLAPSE_WATCH := .venv/bin/collapse-watch
LOOKBACK_DAYS ?= 365
HORIZON_DAYS ?= 90
LLM_ENDPOINT ?= http://127.0.0.1:8081/v1/chat/completions
LLM_MODELS_ENDPOINT ?= http://127.0.0.1:8081/v1/models
LLM_MODEL ?= qwen2.5-coder-32b-instruct-q4_k_m.gguf

.PHONY: help venv install test export-data state summarize report llm llm-check llm-smoke build clean

help:
	@echo "Targets:"
	@echo "  make venv         Create the local Python virtualenv"
	@echo "  make install      Install the project and dev dependencies"
	@echo "  make test         Run pytest"
	@echo "  make export-data  Export the OpenBB modeling dataset"
	@echo "  make state        Generate serialized forecast state in R"
	@echo "  make summarize    Enrich forecast state with AI summaries in Python"
	@echo "  make report       Render the PDF report from state_plus_ai"
	@echo "  make llm-check    Verify the local LLM endpoint is responding"
	@echo "  make llm-smoke    Verify chat completions actually work"
	@echo "  make build        Fail-fast build that requires a working local LLM"
	@echo "  make llm          Start the local llama.cpp server"
	@echo "  make clean        Remove generated report artifacts"

venv:
	python3 -m venv .venv

install: venv
	$(PIP) install --upgrade pip
	$(PIP) install -e '.[dev]'

test:
	$(PYTHON) -m pytest

export-data:
	$(COLLAPSE_WATCH) export-data --lookback-days $(LOOKBACK_DAYS)

state:
	Rscript scripts/generate_report_state.R --data reports/data/modeling_dataset.csv --metadata reports/data/modeling_metadata.json --output reports/state/report_state.json --horizon-days $(HORIZON_DAYS)

summarize:
	$(PYTHON) scripts/summarize_report_state.py --input reports/state/report_state.json --output reports/state/report_state_plus_ai.json --endpoint $(LLM_ENDPOINT) --model $(LLM_MODEL)

report:
	Rscript scripts/render_report_from_state.R --input reports/collapse_watch_report.Rmd --state reports/state/report_state_plus_ai.json --output reports/output/global_macro_energy_systemic_risk_dossier.pdf

llm-check:
	@curl -fsS $(LLM_MODELS_ENDPOINT) >/dev/null 2>&1 || (echo "LLM FAILURE" && exit 1)

llm-smoke:
	@curl -fsS $(LLM_ENDPOINT) \
		-H 'Content-Type: application/json' \
		-d '{"model":"$(LLM_MODEL)","temperature":0,"messages":[{"role":"user","content":"Reply with exactly: OK"}]}' \
		| grep -q '"content"' || (echo "LLM FAILURE" && exit 1)

build: llm-check llm-smoke test export-data state
	$(PYTHON) scripts/summarize_report_state.py --input reports/state/report_state.json --output reports/state/report_state_plus_ai.json --endpoint $(LLM_ENDPOINT) --model $(LLM_MODEL) --require-ai
	Rscript scripts/render_report_from_state.R --input reports/collapse_watch_report.Rmd --state reports/state/report_state_plus_ai.json --output reports/output/global_macro_energy_systemic_risk_dossier.pdf

llm:
	llama-server -m ~/models/qwen2.5-coder-32b-instruct-q4_k_m.gguf -c 4096 --port 8081 -ngl 99 --mlock -fa on -rea off

clean:
	rm -rf reports/output
