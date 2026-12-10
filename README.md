# paper-reproducer

<p align="center">
  <img src="docs/logo.png" alt="paper-reproducer logo" width="720">
</p>

💡 *Turn a computer vision paper repository into a Pixi-locked environment, retry log, and audit-ready report.*

<p align="center">
  <a href="README.ja.md">日本語</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#example-output">Example Output</a> ·
  <a href="#commercial-boundary">Commercial Boundary</a>
</p>

<p align="center">
  <a href="https://opensource.org/licenses/Apache-2.0"><img alt="License: Apache 2.0" src="https://img.shields.io/badge/License-Apache_2.0-blue.svg"></a>
  <a href="https://www.claude.com/product/claude-code"><img alt="Claude Code plugin" src="https://img.shields.io/badge/Claude_Code-plugin-orange"></a>
  <a href="https://pixi.sh/"><img alt="Pixi powered" src="https://img.shields.io/badge/Pixi-powered-yellow"></a>
  <img alt="Status: early OSS" src="https://img.shields.io/badge/status-early_OSS-2ea44f">
</p>

`paper-reproducer` reproduces CV paper repositories from a GitHub URL using Claude Code or Codex CLI. It clones the target repo, analyzes dependency files, converts the environment to Pixi, runs the available inference or demo path, retries with diagnostics, and writes a reproducibility report.

It is built for the expensive middle of AI consulting and applied research work: deciding whether a paper repo can be made to run, what blocked it, and what evidence can be handed to a client or teammate.

## Demo

<!-- Reserved for the demo video. Suggested flow: ./bootstrap.sh <repo> -> /reimplement -> report.html. -->

## Why

Reproducing paper code is rarely blocked by one hard algorithmic problem. It is blocked by a pile of operational details:

- stale `conda` environments, loose `requirements.txt`, Docker-only repos, or missing dependency files
- CUDA, PyTorch, compiler, and system package mismatches
- model weights, datasets, and demo commands scattered across README issues and scripts
- failed attempts that disappear instead of becoming reusable debugging evidence

`paper-reproducer` standardizes that workflow with Pixi, Docker, and a structured audit trail, making each attempt easier to inspect, rerun, and hand off.

## What It Does

1. **Clone and inspect** a target GitHub repository.
2. **Classify dependencies** across conda, pip, pyproject, setup files, Dockerfiles, or source imports.
3. **Build a Pixi environment** with locked Python, CUDA, compiler, and package choices.
4. **Run inference or demos** when the repo exposes a feasible path.
5. **Retry with diagnostics** instead of stopping at the first environment failure.
6. **Generate reports** for human review, machine processing, and future reproduction attempts.
7. **Serve the results**: the report and a generated Gradio inference WebUI, reachable from outside the container.

## Quick Start

Prerequisites:

- Docker
- A Claude Code or Codex account (only the selected CLI is installed in the Docker image)
- Python 3
- NVIDIA Container Toolkit for GPU workloads
- `tmux` and `flock` for batch mode

```bash
$ git clone https://github.com/DenDen047/paper-reproducer.git
$ cd paper-reproducer
$ ./bootstrap.sh --lang en https://github.com/some-user/some-paper.git
```

When Claude Code opens inside the container, run:

```text
/reimplement
```

For Japanese reports, omit `--lang en` or pass `--lang ja`.

### Using Codex

Choose Codex with `--agent codex`:

```bash
./bootstrap.sh --agent codex --lang en https://github.com/some-user/some-paper.git
```

When Codex opens inside the container, run:

```text
$paper-reproduce:reimplement
```

Codex reads the same skills, schemas, and report templates as Claude Code. Images are separate: `paper-reproduce-codex` and `paper-reproduce-claude`. Each contains only its selected CLI. `IMAGE_NAME` overrides the image name; an image for another agent is rebuilt automatically. Claude Code remains the default; select it explicitly with `--agent claude`.

The host's `${CODEX_HOME:-~/.codex}` is mounted read-write so Codex can reuse settings, login credentials, and refreshed tokens. Model and reasoning settings come from its `config.toml`. Codex uses file-based credentials inside the container. If your host login is stored in the OS keyring, create a file-based login first:

```bash
codex -c 'cli_auth_credentials_store="file"' login
# Or authenticate with an API key through stdin:
printenv OPENAI_API_KEY | codex -c 'cli_auth_credentials_store="file"' login --with-api-key
```

With no saved login, choose **Sign in with Device Code** in the container. See [Codex authentication](https://learn.chatgpt.com/docs/auth#login-on-headless-devices). For a separate container profile, point `CODEX_HOME` at another directory; host-specific MCP commands, hooks, and absolute paths in the selected configuration need to be usable inside Linux. Only the selected CLI's settings directory is mounted.

Both CLIs run with their internal approval prompts disabled, using Docker as the execution boundary. Their mounted directories remain writable. The bundled Codex skills are discovered through `/etc/codex/skills`, as described in [Codex skill discovery](https://learn.chatgpt.com/docs/build-skills#where-to-save-skills).

### Language models used by a method

When a paper's method calls an LLM or VLM through an API, it can be tried with the Claude API. Put a key in `~/.config/paper-reproducer/anthropic-api-key` (mode 600) on the host, or set `METHOD_ANTHROPIC_API_KEY`; the container receives it as `METHOD_ANTHROPIC_API_KEY`. The agent uses it for methods whose model can be swapped, never for its own sign-in.

## Example Output

Each run leaves an audit trail under the reproduced repository:

| Path | Purpose |
|---|---|
| `reports/analysis.json` | Repository analysis, dependency classification, feasibility notes |
| `reports/attempts.tsv` | Every build/run attempt, action, result, error tier, and duration |
| `reports/environment.json` | Host, OS, CPU, GPU, CUDA, and Python snapshot |
| `reports/report.json` | Machine-readable reproduction result |
| `reports/report.html` | Human-readable report for review or client handoff |
| `reports/samples/` | Input and output samples collected during reproduction |
| `reports/webui/` | Generated inference WebUI (config + fixed Gradio app + its own pixi env) |
| `{repo}-{short_sha}.tar.gz` | Success snapshot archive, written next to the workspace |

The important output is not just "it ran." The important output is a reusable record of what was tried, what worked, what failed, and what should happen next.

## Inference WebUI

When inference reproduction succeeds, `/reimplement` also generates a browser UI for the reproduced model under `reports/webui/` and starts serving it together with the report:

- **CLI-wrapper design**: each request re-runs the Phase-3-verified inference command via subprocess in the repo's pixi environment. Slower than a resident model (weights reload per request), but it works for arbitrary repos because the exact command already succeeded.
- **Config-driven**: `app.py` is a fixed template; everything repo-specific lives in `webui.json` (validated against `schemas/webui.schema.json`). The UI's pixi environment is separate from the paper environment, so gradio never pollutes the reproduction lockfile.
- **Ports**: inside the container the WebUI listens on 7860 and the report server on 8000. `bootstrap.sh` publishes them to host ports (`WEBUI_PORT` / `REPORT_PORT`, auto-incremented when busy) bound to `BIND_ADDR` (default `127.0.0.1`).

Serve an already-reproduced repo any time, without Claude Code:

```bash
$ ./bootstrap.sh --serve some-paper       # repo name under WORKSPACE_DIR, or a URL
```

On a remote GPU box, tunnel the ports and open `http://localhost:7860/`:

```bash
$ ssh -L 7860:localhost:7860 -L 8000:localhost:8000 <gpu-host>
```

## How It Works

```mermaid
flowchart TD
    Start([/reimplement]) --> Read["Read<br/>README, dependency files, scripts, demos"]
    Read --> Classify["Classify<br/>A-F dependency type<br/>conda / pip / pyproject / Docker / setup / source"]
    Classify --> Gate{"Feasible on this machine?<br/>GPU / disk / data / auth"}
    Gate -- No --> Fail["Report blocker<br/>reason + alternatives"]
    Gate -- Yes --> Build["Build<br/>Pixi env + lockfile<br/>retry until resolvable"]
    Build --> Run["Run<br/>download weights<br/>execute inference/demo<br/>adapt for OOM when possible"]
    Run --> Report["Report<br/>HTML + JSON + attempts.tsv + samples"]
    Report --> Serve["Serve<br/>report :8000 + inference WebUI :7860<br/>published outside the container"]
```

## Supported Dependency Types

`paper-reproducer` chooses a conversion strategy from the files found in the target repo.

| Priority | Type | Source files | Strategy |
|---:|---|---|---|
| 1 | A | `environment.yml`, `conda.yaml` | `pixi init --import` plus divide-and-conquer fixes |
| 2 | C | `pyproject.toml` | `pixi init --pyproject` |
| 3 | B | `requirements.txt` | `pixi init` plus PyPI dependency conversion |
| 4 | E | `setup.py`, `setup.cfg` | dependency extraction into Pixi |
| 5 | D | `Dockerfile` only | parse image, apt, pip, CUDA, then converge to A/B strategy |
| 6 | F | no dependency file | import analysis and source mining |

## Batch Mode

Pass multiple URLs or a file of URLs to launch parallel jobs in `tmux`.

```bash
./bootstrap.sh url1.git url2.git url3.git
./bootstrap.sh --repos repos.txt
./bootstrap.sh --agent codex --repos repos.txt
```

In GPU environments, batch mode assigns free GPUs with `--gpus device=N` and `flock` so one GPU slot is used by one job at a time.

Each window is interactive: enter `/reimplement` for Claude Code or `$paper-reproduce:reimplement` for Codex. Add `--headless` to run every job unattended instead (see below).

## Unattended Runs

`--headless` starts the run in a detached container and returns right away. Nobody has to answer prompts or watch a terminal.

```bash
./bootstrap.sh --check-access https://github.com/some-user/some-paper.git   # what must be requested first?
./bootstrap.sh --wait-access --samples ~/samples https://github.com/some-user/some-paper.git
./bootstrap.sh --status
```

- **Progress** is written to `WORKSPACE_DIR/.runs/<repo>/status.json` (`running`, `resuming`, `waiting_usage_limit`, `waiting_access`, `needs_login`, `done`, `failed`); `--status` lists all runs.
- **Early stops**: when the agent ends its turn before the report exists, the same session is resumed (up to `PAPER_REPRODUCER_MAX_RESUMES`, default 5).
- **Usage limits**: the run sleeps until the limit resets, then resumes.
- **Login**: the CLI login is checked before the run starts. A logged-out CLI stops the run with `needs_login`; log in on the host and run the same command again. Finished work is kept.
- **Access requests**: `--check-access` runs the analysis only and writes `reports/access.md`. It lists the gated Hugging Face repos (checked against your token), registration forms, and license-gated assets the paper needs. `--wait-access` does the same, waits without using the GPU until the gated repos are granted, then reproduces.
- **Your own data**: `--samples <dir>` (or `PAPER_REPRODUCER_SAMPLES`) mounts a folder read-only at `/samples`. After the paper-default run, the trained model is run on matching inputs. Files listed in `<dir>/_always.txt` are always included. Results appear in the report as "Your data" samples. Raw outputs stay in `custom_outputs/`.
- **More inputs later**: `./bootstrap.sh --exec <repo> -- <command>` runs a command in the reproduced repo with the same image and mounts, for example `pixi run python tools/infer_one.py ...`.

## License-Gated Assets (SMPL, SMAL, ...)

Some CV papers depend on parametric models — SMPL, SMPL-X, SMPL+H, MANO, FLAME, STAR, SMAL — from the Max Planck Institute (Michael Black lab) that require accepting a per-model license and **cannot be downloaded automatically** (no token-based fetch, unlike HuggingFace).

`paper-reproducer` never downloads, bundles, mirrors, or redistributes these. You provision them once by hand:

1. Register and download each model you need from its site (links and layout in [`paper-reproduce-skills/registry/ASSETS.md`](paper-reproduce-skills/registry/ASSETS.md)).
2. Place them under `manual-assets/` in the repo (gitignored; override with `MANUAL_ASSETS_DIR`).
3. Run `./bootstrap.sh <repo>` as usual — `/reimplement` detects what the repo needs and copies the right files into place. Placed files are gitignored and never enter the success archive.

Check status anytime with `./bootstrap.sh --list-assets`. Missing assets never block a run; the report records exactly what to download and where to put it. Use of these models is governed by their non-commercial research licenses; compliance is the user's responsibility.

## CLI Reference

<!-- AUTO-GENERATED: bootstrap.sh usage() is the source of truth -->

| Option | Purpose |
|---|---|
| `--agent <name>` | Agent CLI: `claude` (default) or `codex` |
| `--repos <file>` | Read target repository URLs from a file |
| `--rebuild` | Force Docker image rebuild |
| `--fresh` | Remove existing clones and clone again |
| `--full` | Include training and quantitative claim verification (both agents) |
| `--lang <code>` | Report language: `ja` or `en` |
| `--serve` | Serve an already-reproduced repo (report + inference WebUI) without Claude Code |
| `--list-assets` | Show manual-asset registry status (license-gated models) and exit |
| `--headless` | Run unattended in a detached container (resume, usage-limit wait, login check) |
| `--check-access` | Analyze only and list what needs a human request (`reports/access.md`) |
| `--wait-access` | Check access, wait until gated repos are granted, then run unattended |
| `--samples <dir>` | Mount your own data at `/samples` and try the trained model on it |
| `--status [repo]` | Show unattended runs and exit |
| `--exec <repo> -- <cmd...>` | Run a command in a reproduced repo with the same image and mounts |
| `-h`, `--help` | Show help |

| Environment variable | Purpose |
|---|---|
| `PAPER_REPRODUCER_AGENT` | Default CLI; overridden by `--agent` |
| `IMAGE_NAME` | Docker image name, default `paper-reproduce-<agent>` |
| `CODEX_HOME` | Host Codex settings and auth directory, default `~/.codex` |
| `WORKSPACE_DIR` | Host clone directory, default `~/paper-reproduce-workspaces` |
| `MANUAL_ASSETS_DIR` | Dir for license-gated assets (SMPL/SMAL, ...), default `./manual-assets` (gitignored) |
| `REPORT_LANG` | Same as `--lang`; overridden by `--lang` |
| `PAPER_REPRODUCER_SAMPLES` | Same as `--samples` |
| `PAPER_REPRODUCER_MAX_RESUMES` | Unattended: resumes after an early stop, default `5` |
| `PAPER_REPRODUCER_MAX_LIMIT_WAITS` | Unattended: usage-limit waits, default `12` |
| `ACCESS_POLL_S` / `ACCESS_WAIT_MAX_S` | `--wait-access`: poll interval and maximum wait in seconds, default `300` / `259200` |
| `WEBUI_PORT` | Host port for the inference WebUI, default `7860` (auto-incremented when busy) |
| `REPORT_PORT` | Host port for the report server, default `8000` (auto-incremented when busy) |
| `BIND_ADDR` | Host bind address for published ports, default `127.0.0.1` (`0.0.0.0` exposes on the LAN) |

<!-- /AUTO-GENERATED -->

## Limitations

- Optimized for computer vision paper repositories for now.
- Does not bypass gated datasets, private model weights, or upstream license restrictions.
- Does not guarantee that a paper claim is fully reproduced; it records the available reproduction path and blockers.
- GPU-heavy papers may still be infeasible on the local machine.
- Target repositories and downloaded assets remain governed by their original licenses.

## Roadmap

- Add a short demo video in this README.
- Publish reproducible case studies from selected CV papers.
- Add richer audit packs for consulting and procurement workflows.
- Harden execution policies for untrusted paper code.
- Add CI handoff templates for teams that want to keep reproduced recipes internally.
- Explore private dashboards and commercial support packages.

## Commercial Boundary

The core `paper-reproducer` repository is Apache-2.0 licensed.

The tool downloads, modifies, and executes third-party paper repositories. Those target repositories are not relicensed by this project; their original licenses and dataset/model terms still apply.

Planned commercial work belongs above the OSS core: private support, audit-pack generation, safer execution profiles, reporting dashboards, and team-specific integration.

## Development

- Develop from the `main` branch.
- Use `feature/<name>` branches for larger changes.
- Follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/).
- Use [Semantic Versioning 2.0.0](https://semver.org/).
- See [CHANGELOG.md](./CHANGELOG.md) for release notes.
- Run tests with `pytest -q tests/` (install with `pixi global install pytest`). Launch tests use fake CLIs and require no Docker, GPU, or account credentials. Use `CODEX_BINARY=codex pytest -q tests/` to also verify discovery with a real Codex CLI. CI additionally builds the image and checks each selected CLI and the absence of the other CLI.

## References

- [Pixi](https://pixi.sh/)
  - [denkiwakame - Pixi Advent Calendar 2024](https://denkiwakame.notion.site/2ba3175c6b6a80d19141f5407c39ad4e?v=2ba3175c6b6a80a7acfe000c6c1b2117)
- [Claude Code](https://www.claude.com/product/claude-code)
- [Codex CLI](https://learn.chatgpt.com/docs/cli)
- [karpathy/autoresearch](https://github.com/karpathy/autoresearch)
