"""Exercise the launch boundary without Docker, a GPU, or real credentials."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
BOOTSTRAP = ROOT / "bootstrap.sh"
ENTRYPOINT = ROOT / "paper-reproduce-skills/entrypoint.sh"

# tmux executes the generated command through a shell, just like the real server.
FAKE_TOOL = r"""
import json, os, pathlib, subprocess, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ["CALL_LOG"], "a") as stream:
    stream.write(json.dumps([name, *args]) + "\n")
if name == "docker" and args[:2] == ["image", "inspect"]:
    if "--format" in args:
        if "host.uid" in args[-1]:
            print(f"{os.getuid()}:{os.getgid()}")
        elif "skills-hash" in args[-1]:
            print(os.environ.get("IMAGE_SKILLS_HASH", ""))
        else:
            print(os.environ.get("IMAGE_AGENT", args[2].removeprefix("paper-reproduce-")))
elif name == "git" and args[0] == "clone":
    pathlib.Path(args[-1], ".git").mkdir(parents=True)
elif name == "tmux" and args[0] in {"new-session", "new-window"}:
    sys.exit(subprocess.call(["bash", "-c", args[-1]]))
elif name == "flock":
    sys.exit(subprocess.call(args[2:]))
elif name == "nvidia-smi":
    if os.environ.get("FAKE_GPU") != "1":
        sys.exit(1)
    if args == ["-L"]:
        print("GPU 0: test GPU")
    elif args:
        print("0")
elif name == "gh":
    sys.exit(1)
elif name == "docker" and args[:1] == ["ps"]:
    print(os.environ.get("RUNNING_CONTAINERS", ""))
"""


def skills_hash() -> str:
    """The checksum bootstrap.sh stores as the image label (same pipeline)."""
    pipeline = (
        "cd paper-reproduce-skills && find . -type f ! -path './tests/*' "
        "! -name '*.pyc' ! -name '.DS_Store' | LC_ALL=C sort "
        "| while IFS= read -r f; do cksum \"$f\"; done | cksum | awk '{print $1}'"
    )
    return subprocess.run(
        ["bash", "-c", pipeline], cwd=ROOT, text=True, capture_output=True, check=True
    ).stdout.strip()


@pytest.fixture
def launch_env(tmp_path: Path) -> dict[str, str]:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name in (
        "docker",
        "git",
        "tmux",
        "flock",
        "nvidia-smi",
        "gh",
        "claude",
        "codex",
        "curl",
        "pixi",
    ):
        script = bin_dir / name
        script.write_text(f"#!{sys.executable}\n{FAKE_TOOL}")
        script.chmod(0o755)
    # Do not let the bootstrap inventory probe see the user's asset registry.
    home = tmp_path / "home"
    home.mkdir()
    env = {
        "HOME": str(home),
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "CALL_LOG": str(tmp_path / "calls.jsonl"),
        "WORKSPACE_DIR": str(tmp_path / "work spaces"),
        "LOCK_DIR": str(tmp_path / "gpu locks"),
        "MANUAL_ASSETS_DIR": str(tmp_path / "no-assets"),
        # An image built from the current skills: no rebuild unless a test says so.
        "IMAGE_SKILLS_HASH": skills_hash(),
    }
    return env


def run(
    script: Path, env: dict[str, str], *args: str
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", str(script), *args],
        env=env,
        text=True,
        capture_output=True,
        timeout=30,
        check=False,
    )


def calls(env: dict[str, str], tool: str) -> list[list[str]]:
    path = Path(env["CALL_LOG"])
    records = (
        [json.loads(line) for line in path.read_text().splitlines()]
        if path.exists()
        else []
    )
    return [record[1:] for record in records if record[0] == tool]


@pytest.mark.parametrize("agent", ["claude", "codex"])
@pytest.mark.parametrize("batch", [False, True])
def test_agent_mounts_and_launch(
    launch_env: dict[str, str], agent: str, batch: bool
) -> None:
    home = Path(launch_env["HOME"])
    (home / ".claude.json").write_text("{}")
    codex_home = home / "codex config"
    codex_home.mkdir()
    (codex_home / "auth.json").write_text('{"test": "dummy-credential"}')
    (codex_home / "config.toml").write_text('model = "test-model"\n')
    launch_env["CODEX_HOME"] = str(codex_home)
    urls = (
        ["https://example.test/one.git", "https://example.test/two.git"]
        if batch
        else ["https://example.test/one.git"]
    )
    result = run(BOOTSTRAP, launch_env, "--agent", agent, *urls)
    assert result.returncode == 0, result.stderr
    runs = [args for args in calls(launch_env, "docker") if args[0] == "run"]
    assert len(runs) == len(urls)
    for args in runs:
        assert f"PAPER_REPRODUCER_AGENT={agent}" in args
        assert f"{launch_env['WORKSPACE_DIR']}:/workspaces" in args
        assert "REPORT_LANG=ja" in args
        if agent == "codex":
            assert "--model" not in args and "--effort" not in args
            assert f"{codex_home}:/home/claude/.codex" in args
            assert "CODEX_HOME=/home/claude/.codex" in args
            assert not any(":/home/claude/.claude" in arg for arg in args)
        else:
            assert args[-4:] == ["--model", "opus[1m]", "--effort", "xhigh"]
            assert f"{home}/.claude:/home/claude/.claude" in args
            assert f"{home}/.claude.json:/home/claude/.claude.json" in args
            assert not any(":/home/claude/.codex" in arg for arg in args)
    expected_command = (
        "$paper-reproduce:reimplement" if agent == "codex" else "/reimplement"
    )
    assert expected_command in result.stderr
    assert (
        "dummy-credential"
        not in result.stdout + result.stderr + Path(launch_env["CALL_LOG"]).read_text()
    )


@pytest.mark.parametrize(
    ("selected", "options", "expected"),
    [
        (None, [], "claude"),
        ("codex", [], "codex"),
        ("codex", ["--agent=claude"], "claude"),
    ],
)
def test_agent_default_and_precedence(launch_env, selected, options, expected) -> None:
    if selected:
        launch_env["PAPER_REPRODUCER_AGENT"] = selected
    result = run(BOOTSTRAP, launch_env, *options, "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    launched = next(args for args in calls(launch_env, "docker") if args[0] == "run")
    assert f"PAPER_REPRODUCER_AGENT={expected}" in launched


@pytest.mark.parametrize("options", [["--agent", "invalid"], ["--agent"], ["--agent="]])
def test_invalid_agent_fails_before_side_effects(launch_env, options) -> None:
    result = run(BOOTSTRAP, launch_env, *options)
    assert result.returncode != 0
    assert "--agent" in result.stderr
    assert not Path(launch_env["CALL_LOG"]).exists()


@pytest.mark.parametrize(
    "agent_label", ["codex", "claude", "claude,codex", "<no value>"]
)
def test_old_image_rebuilt_for_codex(launch_env, agent_label) -> None:
    launch_env["IMAGE_AGENT"] = agent_label
    result = run(BOOTSTRAP, launch_env, "--agent=codex", "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    builds = [args for args in calls(launch_env, "docker") if args[0] == "build"]
    assert bool(builds) == (agent_label != "codex")


@pytest.mark.parametrize("agent", ["claude", "codex"])
@pytest.mark.parametrize("image_override", [None, "custom-reproducer:local"])
def test_build_selects_agent_and_image(launch_env, agent, image_override) -> None:
    if image_override:
        launch_env["IMAGE_NAME"] = image_override
    result = run(
        BOOTSTRAP,
        launch_env,
        "--agent",
        agent,
        "--rebuild",
        "https://example.test/one.git",
    )
    assert result.returncode == 0, result.stderr
    image_name = image_override or f"paper-reproduce-{agent}"
    build = next(args for args in calls(launch_env, "docker") if args[0] == "build")
    assert f"AGENT={agent}" in build
    assert build[build.index("-t") + 1] == image_name
    launched = next(args for args in calls(launch_env, "docker") if args[0] == "run")
    assert image_name in launched


@pytest.mark.parametrize("agent", ["claude", "codex"])
def test_dockerfile_runs_only_selected_installer(launch_env, agent) -> None:
    launch_env["AGENT"] = agent
    launch_env["CODEX_VERSION"] = "0.154.0"
    dockerfile = (ROOT / "paper-reproduce-skills/Dockerfile").read_text()
    # Execute the installer RUN commands with recorded stand-ins, without network access.
    commands = [
        line.removeprefix("RUN ")
        for line in dockerfile.replace("\\\n", " ").splitlines()
        if line.startswith("RUN ")
        and any(
            marker in line
            for marker in ("claude.ai/install.sh", "rtk-cli", "CODEX_VERSION")
        )
    ]
    assert commands
    for command in commands:
        subprocess.run(["bash", "-c", command], env=launch_env, check=True, timeout=30)
    if agent == "codex":
        assert calls(launch_env, "pixi") == [["global", "install", "codex=0.154.0"]]
        assert not calls(launch_env, "curl")
    else:
        assert calls(launch_env, "pixi") == [["global", "install", "rtk-cli"]]
        assert calls(launch_env, "curl") == [["-fsSL", "https://claude.ai/install.sh"]]


def test_codex_batch_gpu_lock_and_repo_file(launch_env, tmp_path) -> None:
    launch_env["FAKE_GPU"] = "1"
    repo_file = tmp_path / "repos.txt"
    repo_file.write_text(
        "# list\nhttps://example.test/one.git\n\nhttps://example.test/two.git # note\n"
    )
    result = run(
        BOOTSTRAP, launch_env, "--agent=codex", "--lang=en", "--repos", str(repo_file)
    )
    assert result.returncode == 0, result.stderr
    assert len(calls(launch_env, "flock")) == 2
    for args in calls(launch_env, "flock"):
        assert args[:2] == ["-x", f"{launch_env['LOCK_DIR']}/gpu-0.lock"]
    for args in calls(launch_env, "docker"):
        if args[0] == "run":
            assert "device=0" in args
            assert "REPORT_LANG=en" in args


@pytest.mark.parametrize("agent", ["claude", "codex", None])
def test_entrypoint_dispatch_and_argument_forwarding(launch_env, agent) -> None:
    if agent:
        launch_env["PAPER_REPRODUCER_AGENT"] = agent
    result = run(ENTRYPOINT, launch_env, "--version")
    assert result.returncode == 0, result.stderr
    selected = agent or "claude"
    args = calls(launch_env, selected)[0]
    assert args[-1] == "--version"
    assert not calls(launch_env, "claude" if selected == "codex" else "codex")
    if selected == "codex":
        assert "--dangerously-bypass-approvals-and-sandbox" in args
        assert 'cli_auth_credentials_store="file"' in args
        assert "--plugin-dir" not in args
        assert "--model" not in args and "-m" not in args
    else:
        assert args[:-1] == [
            "--dangerously-skip-permissions",
            "--plugin-dir",
            "/paper-reproduce-skills",
        ]


def test_entrypoint_rejects_unknown_agent(launch_env) -> None:
    launch_env["PAPER_REPRODUCER_AGENT"] = "unknown"
    result = run(ENTRYPOINT, launch_env)
    assert result.returncode != 0
    assert "unsupported agent" in result.stderr
    assert not calls(launch_env, "claude") and not calls(launch_env, "codex")


def test_codex_symlinked_configuration(launch_env) -> None:
    home = Path(launch_env["HOME"])
    config_dir = home / ".codex"
    config_dir.mkdir()
    managed_dir = home / "managed config"
    managed_dir.mkdir()
    config = managed_dir / "config.toml"
    config.write_text('model = "test-model"\n')
    (config_dir / "config.toml").symlink_to(config)
    result = run(BOOTSTRAP, launch_env, "--agent=codex", "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    launched = next(args for args in calls(launch_env, "docker") if args[0] == "run")
    assert f"{managed_dir}:{managed_dir}:ro" in launched
    assert config.read_text() == 'model = "test-model"\n'


@pytest.mark.parametrize("option", ["--help", "--list-assets"])
def test_codex_informational_options_need_no_docker(launch_env, option) -> None:
    result = run(BOOTSTRAP, launch_env, "--agent=codex", option)
    assert result.returncode == 0, result.stderr
    assert not calls(launch_env, "docker")


@pytest.mark.parametrize("agent", ["claude", "codex"])
@pytest.mark.parametrize("batch", [False, True])
def test_full_level_and_claude_model_settings(launch_env, agent, batch) -> None:
    launch_env["REPRODUCE_MODEL"] = "test-model"
    launch_env["REPRODUCE_EFFORT"] = "high"
    urls = ["https://example.test/one.git"]
    if batch:
        urls.append("https://example.test/two.git")
    result = run(BOOTSTRAP, launch_env, "--agent", agent, "--full", *urls)
    assert result.returncode == 0, result.stderr
    runs = [args for args in calls(launch_env, "docker") if args[0] == "run"]
    assert len(runs) == len(urls)
    for args in runs:
        assert "REPRODUCE_LEVEL=full" in args
        if agent == "claude":
            assert args[-4:] == ["--model", "test-model", "--effort", "high"]
        else:
            assert "--model" not in args and "--effort" not in args


def test_changed_skills_rebuild_the_image(launch_env) -> None:
    launch_env["IMAGE_SKILLS_HASH"] = "stale"
    result = run(BOOTSTRAP, launch_env, "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    builds = [args for args in calls(launch_env, "docker") if args[0] == "build"]
    assert builds, "an image built from older skills must be rebuilt"
    assert f"paper-reproducer.skills-hash={skills_hash()}" in builds[0]


@pytest.mark.parametrize("agent", ["claude", "codex"])
@pytest.mark.parametrize(
    ("option", "mode", "wait"),
    [("--headless", "run", "0"), ("--check-access", "check-access", "0"), ("--wait-access", "run", "1")],
)
def test_headless_single_runs_detached(launch_env, agent, option, mode, wait) -> None:
    result = run(BOOTSTRAP, launch_env, "--agent", agent, option, "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    (launched,) = [args for args in calls(launch_env, "docker") if args[0] == "run"]
    assert "-d" in launched and "-it" not in launched
    assert launched[launched.index("--name") + 1] == "paper-reproduce-one"
    assert f"HEADLESS_MODE={mode}" in launched and f"WAIT_ACCESS={wait}" in launched
    image = f"paper-reproduce-{agent}"
    assert launched[launched.index(image) + 1] == "headless"
    if agent == "claude":
        assert launched[-4:] == ["--model", "opus[1m]", "--effort", "xhigh"]
    assert "--status one" in result.stderr


def test_headless_refuses_a_second_copy(launch_env) -> None:
    launch_env["RUNNING_CONTAINERS"] = "paper-reproduce-one"
    result = run(BOOTSTRAP, launch_env, "--headless", "https://example.test/one.git")
    assert result.returncode != 0
    assert "already running" in result.stderr
    assert not [args for args in calls(launch_env, "docker") if args[0] == "run"]


def test_headless_batch_does_not_attach(launch_env) -> None:
    launch_env["FAKE_GPU"] = "1"
    launch_env["PAPER_REPRODUCER_MAX_RESUMES"] = "2"
    result = run(
        BOOTSTRAP, launch_env, "--headless", "https://example.test/one.git", "https://example.test/two.git"
    )
    assert result.returncode == 0, result.stderr
    runs = [args for args in calls(launch_env, "docker") if args[0] == "run"]
    assert len(runs) == 2
    for args, name in zip(runs, ["one", "two"]):
        assert "-it" not in args
        assert args[args.index("--name") + 1] == f"paper-reproduce-{name}"
        assert args[args.index("paper-reproduce-claude") + 1] == "headless"
        assert "PAPER_REPRODUCER_MAX_RESUMES" in args
    assert not [args for args in calls(launch_env, "tmux") if args[0] in {"attach", "switch-client"}]
    assert len(calls(launch_env, "flock")) == 2


@pytest.mark.parametrize(
    "options",
    [["--check-access", "--wait-access"], ["--headless", "--serve"]],
)
def test_conflicting_unattended_options(launch_env, options) -> None:
    result = run(BOOTSTRAP, launch_env, *options, "https://example.test/one.git")
    assert result.returncode != 0
    assert not calls(launch_env, "docker")


@pytest.mark.parametrize("from_env", [False, True])
def test_samples_are_mounted_read_only(launch_env, tmp_path, from_env) -> None:
    samples = tmp_path / "my samples"
    samples.mkdir()
    options = []
    if from_env:
        launch_env["PAPER_REPRODUCER_SAMPLES"] = str(samples)
    else:
        options = ["--samples", str(samples)]
    result = run(BOOTSTRAP, launch_env, *options, "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    launched = next(args for args in calls(launch_env, "docker") if args[0] == "run")
    assert f"{samples}:/samples:ro" in launched
    assert "SAMPLES_DIR=/samples" in launched


@pytest.mark.parametrize("source", ["file", "env", "none"])
def test_method_claude_key_is_passed_by_name_only(launch_env, source) -> None:
    secret = "sk-ant-test-not-a-real-key"
    if source == "file":
        key_file = Path(launch_env["HOME"]) / ".config/paper-reproducer/anthropic-api-key"
        key_file.parent.mkdir(parents=True)
        key_file.write_text(secret + "\n")
    elif source == "env":
        launch_env["METHOD_ANTHROPIC_API_KEY"] = secret
    result = run(BOOTSTRAP, launch_env, "https://example.test/one.git")
    assert result.returncode == 0, result.stderr
    launched = next(args for args in calls(launch_env, "docker") if args[0] == "run")
    assert ("METHOD_ANTHROPIC_API_KEY" in launched) == (source != "none")
    assert "ANTHROPIC_API_KEY" not in launched  # the agent keeps its own sign-in
    assert not any(secret in arg for arg in launched)
    assert secret not in result.stdout + result.stderr


def test_missing_samples_directory_fails(launch_env, tmp_path) -> None:
    result = run(BOOTSTRAP, launch_env, "--samples", str(tmp_path / "nope"), "https://example.test/one.git")
    assert result.returncode != 0
    assert "samples directory not found" in result.stderr
    assert not [args for args in calls(launch_env, "docker") if args[0] == "run"]


def test_exec_runs_a_command_in_the_reproduced_repo(launch_env, tmp_path) -> None:
    (Path(launch_env["WORKSPACE_DIR"]) / "one").mkdir(parents=True)
    samples = tmp_path / "s"
    samples.mkdir()
    result = run(
        BOOTSTRAP, launch_env, "--samples", str(samples),
        "--exec", "one", "--", "pixi", "run", "python", "tools/infer_one.py", "--input", "/samples/a b.jpg",
    )
    assert result.returncode == 0, result.stderr
    (launched,) = [args for args in calls(launch_env, "docker") if args[0] == "run"]
    image = launched.index("paper-reproduce-claude")
    assert launched[image + 1:] == ["exec", "pixi", "run", "python", "tools/infer_one.py", "--input", "/samples/a b.jpg"]
    assert launched[launched.index("-w") + 1] == "/workspaces/one"
    assert f"{samples}:/samples:ro" in launched
    assert not any(":/home/claude/.claude" in arg for arg in launched)


@pytest.mark.parametrize(
    ("args", "message"),
    [(["--exec", "one"], "needs a command"), (["--exec", "missing", "--", "ls"], "no such repo")],
)
def test_exec_errors(launch_env, args, message) -> None:
    (Path(launch_env["WORKSPACE_DIR"]) / "one").mkdir(parents=True)
    result = run(BOOTSTRAP, launch_env, *args)
    assert result.returncode != 0
    assert message in result.stderr
    assert not [a for a in calls(launch_env, "docker") if a[0] == "run"]


def test_status_lists_runs_and_access(launch_env) -> None:
    workspace = Path(launch_env["WORKSPACE_DIR"])
    for repo, state in [("alpha", "running"), ("beta", "access_checked")]:
        run_dir = workspace / ".runs" / repo
        run_dir.mkdir(parents=True)
        (run_dir / "status.json").write_text(json.dumps(
            {"repo": repo, "state": state, "updated_at": "2026-12-09T00:00:00Z", "message": f"{repo} msg"}
        ))
    (workspace / "beta" / "reports").mkdir(parents=True)
    (workspace / "beta" / "reports" / "access.md").write_text("# list\n- [未承認] Weights\n")
    result = run(BOOTSTRAP, launch_env, "--status")
    assert result.returncode == 0, result.stderr
    assert "alpha\trunning (container gone)" in result.stdout
    assert "beta\taccess_checked" in result.stdout and "[未承認] Weights" in result.stdout
    only = run(BOOTSTRAP, launch_env, "--status", "beta")
    assert "alpha" not in only.stdout and "beta" in only.stdout
    launch_env["RUNNING_CONTAINERS"] = "paper-reproduce-alpha"
    live = run(BOOTSTRAP, launch_env, "--status", "alpha")
    assert "container gone" not in live.stdout


@pytest.mark.parametrize("branch", ["headless", "exec"])
def test_entrypoint_unattended_branches(launch_env, tmp_path, branch) -> None:
    if branch == "exec":
        result = run(ENTRYPOINT, launch_env, "exec", "claude", "--version")
        assert result.returncode == 0, result.stderr
        assert calls(launch_env, "claude") == [["--version"]]
    else:
        # The real runner lives under /paper-reproduce-skills; only check the dispatch text.
        text = ENTRYPOINT.read_text()
        assert 'exec bash /paper-reproduce-skills/scripts/headless_run.sh "$@"' in text
