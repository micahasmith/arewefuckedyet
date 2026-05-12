from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import typer
from rich.console import Console
from rich.table import Table

from collapse_watch.dataset import build_modeling_dataset, write_dataset_bundle
from collapse_watch.openbb_client import OpenBBClient
from collapse_watch.signals import build_report

app = typer.Typer(
    add_completion=False,
    help="Track oil-shock and Hormuz disruption risk with OpenBB.",
    no_args_is_help=True,
)
console = Console()


@app.callback()
def main() -> None:
    """Collapse Watch CLI."""


@app.command()
def run(
    lookback_days: int = typer.Option(180, min=30, help="Historical lookback for oil and shipping data."),
    news_days: int = typer.Option(14, min=2, help="Lookback window for news intensity."),
    json_out: Path | None = typer.Option(None, help="Optional path for a JSON snapshot."),
) -> None:
    """Generate a collapse-watch report."""

    report = build_report(OpenBBClient(), lookback_days=lookback_days, news_days=news_days)

    console.print(f"[bold]Collapse Watch[/bold]  score={report.total_score:.1f}  level={report.level}")
    console.print(report.headline)
    console.print()

    table = Table(show_header=True, header_style="bold")
    table.add_column("Component")
    table.add_column("Score", justify="right")
    table.add_column("Summary")

    for component in report.components:
        label = component.name.replace("_", " ")
        table.add_row(label, f"{component.score:.1f}", component.summary)

    console.print(table)

    if report.warnings:
        console.print()
        console.print("[yellow]Warnings[/yellow]")
        for warning in report.warnings:
            console.print(f"- {warning}")

    if json_out is not None:
        json_out.write_text(json.dumps(report.to_dict(), indent=2, default=str))
        console.print()
        console.print(f"Wrote JSON snapshot to {json_out}")

@app.command("export-data")
def export_data(
    lookback_days: int = typer.Option(365, min=90, help="Historical lookback for the modeling dataset."),
    data_out: Path = typer.Option(
        Path("reports/data/modeling_dataset.csv"),
        help="CSV output path for the modeling dataset.",
    ),
    metadata_out: Path = typer.Option(
        Path("reports/data/modeling_metadata.json"),
        help="JSON output path for dataset warnings and metadata.",
    ),
) -> None:
    """Export the OpenBB dataset consumed by the R Markdown forecast report."""

    bundle = build_modeling_dataset(OpenBBClient(), lookback_days=lookback_days)
    write_dataset_bundle(bundle, data_path=data_out, metadata_path=metadata_out)

    console.print(f"Wrote modeling dataset to {data_out}")
    console.print(f"Wrote metadata to {metadata_out}")
    if bundle.warnings:
        console.print()
        console.print("[yellow]Warnings[/yellow]")
        for warning in bundle.warnings:
            console.print(f"- {warning}")


@app.command("build-report")
def build_report_command(
    lookback_days: int = typer.Option(365, min=90, help="Historical lookback for the modeling dataset."),
    horizon_days: int = typer.Option(90, min=7, help="Forecast horizon in days."),
    data_out: Path = typer.Option(
        Path("reports/data/modeling_dataset.csv"),
        help="Intermediate CSV path for the modeling dataset.",
    ),
    metadata_out: Path = typer.Option(
        Path("reports/data/modeling_metadata.json"),
        help="Intermediate JSON path for dataset warnings and metadata.",
    ),
    output_pdf: Path = typer.Option(
        Path("reports/output/collapse_watch_report.pdf"),
        help="PDF path for the rendered report.",
    ),
    state_out: Path = typer.Option(
        Path("reports/state/report_state.json"),
        help="Serialized forecast state path.",
    ),
    state_plus_ai_out: Path = typer.Option(
        Path("reports/state/report_state_plus_ai.json"),
        help="Serialized enriched forecast state path.",
    ),
) -> None:
    """Export data, generate serialized state, enrich with AI, and render the PDF report."""

    bundle = build_modeling_dataset(OpenBBClient(), lookback_days=lookback_days)
    write_dataset_bundle(bundle, data_path=data_out, metadata_path=metadata_out)

    generate_script = Path("scripts/generate_report_state.R")
    summarize_script = Path("scripts/summarize_report_state.py")
    render_script = Path("scripts/render_report_from_state.R")
    for script in (generate_script, summarize_script, render_script):
        if not script.exists():
            raise typer.BadParameter(f"Missing script at {script}")

    summarize_command = [
        os.environ.get("PYTHON", "python"),
        str(summarize_script),
        "--input",
        str(state_out),
        "--output",
        str(state_plus_ai_out),
        "--endpoint",
        os.environ.get("CW_LLM_ENDPOINT", "http://127.0.0.1:8081/v1/chat/completions"),
        "--model",
        os.environ.get("CW_LLM_MODEL", "qwen2.5-coder-32b-instruct-q4_k_m.gguf"),
    ]
    if os.environ.get("CW_REQUIRE_AI") == "1":
        summarize_command.append("--require-ai")

    render_command = [
        "Rscript",
        str(render_script),
        "--input",
        "reports/collapse_watch_report.Rmd",
        "--state",
        str(state_plus_ai_out),
        "--output",
        str(output_pdf),
    ]
    try:
        step_outputs: list[str] = []
        generate_completed = subprocess.run(
            [
                "Rscript",
                str(generate_script),
                "--data",
                str(data_out),
                "--metadata",
                str(metadata_out),
                "--output",
                str(state_out),
                "--horizon-days",
                str(horizon_days),
            ],
            check=True,
            text=True,
            capture_output=True,
        )
        if generate_completed.stdout.strip():
            step_outputs.append(generate_completed.stdout.strip())

        summarize_completed = subprocess.run(
            summarize_command,
            check=True,
            text=True,
            capture_output=True,
        )
        if summarize_completed.stdout.strip():
            step_outputs.append(summarize_completed.stdout.strip())

        render_completed = subprocess.run(
            render_command,
            check=True,
            text=True,
            capture_output=True,
        )
        if render_completed.stdout.strip():
            step_outputs.append(render_completed.stdout.strip())
    except subprocess.CalledProcessError as exc:
        stderr = exc.stderr.strip()
        stdout = exc.stdout.strip()
        if stdout:
            console.print(stdout)
        if stderr:
            console.print(stderr, style="red")
        raise typer.Exit(code=exc.returncode) from exc

    for output in step_outputs:
        console.print(output)
    console.print(f"Wrote serialized state to {state_out}")
    console.print(f"Wrote enriched state to {state_plus_ai_out}")
    console.print(f"Rendered PDF report to {output_pdf}")


if __name__ == "__main__":
    app()
