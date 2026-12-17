"""One version of every tool that gates CI, pinned in one file (`requirements-dev.txt`).

Dependabot PR #3 (`Bump ruff from 0.16.5 to 0.17.6`) failed CI immediately on
repository creation because `ruff==0.16.5` was written in both `pyproject.toml`
and `.github/workflows/ci.yml`, and Dependabot only updates one file per PR.
Writing dev pins in `requirements-dev.txt` (referenced dynamically by
`pyproject.toml` and installed directly by `ci.yml`'s fallback branch) ensures
Dependabot, `pip install -e '.[dev]'`, CI, and local pre-commit hooks all share
one version from one file.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

ROOT = Path(__file__).parent.parent
PRE_COMMIT = ROOT / ".pre-commit-config.yaml"
PYPROJECT = ROOT / "pyproject.toml"
CI = ROOT / ".github" / "workflows" / "ci.yml"
REQUIREMENTS_DEV = ROOT / "requirements-dev.txt"

GATING_TOOLS = ["ruff"]


def _dev_dependencies() -> list[str]:
    """Requirement lines in `requirements-dev.txt`, the single dev-pin file."""
    assert REQUIREMENTS_DEV.is_file(), "requirements-dev.txt is missing"
    reqs = []
    for raw in REQUIREMENTS_DEV.read_text().splitlines():
        line = raw.split("#", 1)[0].strip()
        if line:
            reqs.append(line)
    return reqs


def test_dynamic_dev_extra_points_to_requirements_dev():
    """`pip install -e '.[dev]'` must read `requirements-dev.txt` dynamically."""
    text = PYPROJECT.read_text()
    assert re.search(r'^dynamic\s*=\s*\[\s*"optional-dependencies"\s*\]', text, re.MULTILINE), (
        'pyproject.toml must declare dynamic = ["optional-dependencies"]'
    )
    assert not re.search(r"^\[project\.optional-dependencies\]", text, re.MULTILINE), (
        "pyproject.toml must not carry a second static [project.optional-dependencies] table"
    )
    assert re.search(
        r'^dev\s*=\s*\{\s*file\s*=\s*\[\s*"requirements-dev\.txt"\s*\]\s*\}',
        text,
        re.MULTILINE,
    ), "pyproject.toml must point dynamic dev extra to requirements-dev.txt"


def test_pep639_spdx_license_string():
    """Use PEP 639 SPDX string `license = "MIT"` instead of deprecated TOML table."""
    text = PYPROJECT.read_text()
    assert re.search(r'^license\s*=\s*"MIT"\s*$', text, re.MULTILINE), (
        'pyproject.toml must use PEP 639 `license = "MIT"` rather than deprecated `{ text = ... }`'
    )


@pytest.mark.parametrize("tool", GATING_TOOLS)
def test_gating_tool_is_pinned_exactly(tool):
    """`tool==X.Y.Z`, not `tool>=X.Y`."""
    reqs = [r for r in _dev_dependencies() if re.match(rf"^{tool}\b", r)]
    assert reqs, f"{tool} is not in requirements-dev.txt"
    for req in reqs:
        assert "==" in req, f"{req!r} is a floor, not an exact == pin"


@pytest.mark.parametrize("tool", GATING_TOOLS)
def test_gating_tool_has_no_second_version_in_pre_commit(tool):
    """No remote pre-commit hook supplies a tool `requirements-dev.txt` already pins."""
    text = PRE_COMMIT.read_text()
    offenders = [
        line.strip()
        for line in text.splitlines()
        if line.strip().startswith("- repo:") and tool in line
    ]
    assert not offenders, f"{offenders} pins a second {tool} in .pre-commit-config.yaml"


@pytest.mark.parametrize("tool", GATING_TOOLS)
def test_pre_commit_actually_runs_the_tool(tool):
    """The split is not fixed by deleting the local pre-commit hook."""
    text = PRE_COMMIT.read_text()
    assert re.search(rf"^\s*entry:\s*{tool}\b", text, re.MULTILINE), (
        f".pre-commit-config.yaml has no local hook running {tool}"
    )


def _versions_named(tool: str, path: Path) -> set[str]:
    if not path.is_file():
        return set()
    return set(re.findall(rf"{tool}\s*==\s*([0-9][0-9A-Za-z.\-]*)", path.read_text()))


@pytest.mark.parametrize("tool", GATING_TOOLS)
def test_ci_does_not_install_the_tool_unpinned(tool):
    """No bare `pip install ... ruff` anywhere in CI."""
    for line in CI.read_text().splitlines():
        stripped = line.split("#", 1)[0].strip()
        if not stripped.startswith("pip install"):
            continue
        for token in stripped.split():
            token = token.strip("'\"")
            if token == tool:
                pytest.fail(f"CI installs an unpinned {tool}: {stripped!r}")


@pytest.mark.parametrize("tool", GATING_TOOLS)
def test_gating_tool_is_pinned_in_one_file_only(tool):
    """Only `requirements-dev.txt` may name `tool==X.Y.Z` so Dependabot bumps cannot split."""
    named = {}
    for path in (REQUIREMENTS_DEV, PYPROJECT, CI, PRE_COMMIT):
        versions = _versions_named(tool, path)
        if versions:
            named[path.name] = versions
    assert list(named.keys()) == ["requirements-dev.txt"], (
        f"{tool} must be pinned in requirements-dev.txt alone, got: {named}"
    )
    assert len(named["requirements-dev.txt"]) == 1
