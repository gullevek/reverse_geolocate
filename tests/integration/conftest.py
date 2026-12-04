"""
shared fixtures for the main() integration tests

- XMP files are read/written with the real Exempi library
  without it the test modules can not be imported: each test is reported as skipped (see SkippedIntegrationFile)
- the map lookup is replaced by a fake, no network access
- HOME points to a temporary folder (no real config file is read), the terminal width is fixed
"""

import ast
import os
import shutil
import sys
from collections.abc import Callable
from pathlib import Path

import pytest
from integration_helpers import SAMPLE_FILES, TERMINAL_COLUMNS, FakeLookup, RunResult

# MIN-PY 3.12: import override from typing
from typing_extensions import override


def exempi_available() -> bool:
    """the script needs the Exempi library, it is loaded on import of libxmp"""
    try:
        from libxmp import XMPMeta

        XMPMeta()
    except Exception:  # noqa: BLE001 - any load error means no Exempi
        return False
    return True


EXEMPI_AVAILABLE = exempi_available()
# the test container sets this: the integration tests must run, missing Exempi is an error, not a skip
if not EXEMPI_AVAILABLE and os.environ.get("REQUIRE_INTEGRATION_TESTS", ""):
    raise pytest.UsageError("REQUIRE_INTEGRATION_TESTS is set, but the Exempi library is not available")
# without Exempi the test modules can not be imported (libxmp fails on import)
# they are collected from the source instead and every test is reported as skipped
SKIP_REASON = "Exempi library not available (integration test)"


class SkippedIntegrationTest(pytest.Item):
    """one test function of a module that can not be imported, always skipped"""

    @override
    def runtest(self) -> None:
        pytest.skip(SKIP_REASON)

    @override
    def reportinfo(self) -> tuple[Path, int | None, str]:
        return self.path, None, self.name


class SkippedIntegrationFile(pytest.File):
    """
    collects the test functions from the source (not imported), parametrized tests count once
    from_parent: pytest declares the arguments as untyped **kw, the pyright ignores are for that
    """

    @override
    def collect(self) -> list[pytest.Item]:
        tree = ast.parse(self.path.read_text(encoding="UTF-8"))
        items: list[pytest.Item] = []
        for node in tree.body:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name.startswith("test"):
                items.append(SkippedIntegrationTest.from_parent(self, name=node.name))  # pyright: ignore[reportUnknownMemberType]
            elif isinstance(node, ast.ClassDef) and node.name.startswith("Test"):
                items.extend(
                    SkippedIntegrationTest.from_parent(self, name=f"{node.name}.{sub.name}")  # pyright: ignore[reportUnknownMemberType]
                    for sub in node.body
                    if isinstance(sub, (ast.FunctionDef, ast.AsyncFunctionDef)) and sub.name.startswith("test")
                )
        return items


@pytest.hookimpl(tryfirst=True)
def pytest_pycollect_makemodule(module_path: Path, parent: pytest.Collector) -> pytest.Collector | None:
    """without Exempi: collect the module without importing it"""
    if EXEMPI_AVAILABLE:
        return None
    return SkippedIntegrationFile.from_parent(parent, path=module_path)  # pyright: ignore[reportUnknownMemberType]


def pytest_terminal_summary(terminalreporter: pytest.TerminalReporter) -> None:
    """without Exempi: show that the integration tests did not run and how to run them"""
    if EXEMPI_AVAILABLE:
        return
    terminalreporter.section("integration tests not run", yellow=True)
    terminalreporter.write_line("Exempi library not available: all tests in tests/integration were skipped.")
    terminalreporter.write_line("Install Exempi, or run the tests in a container (install docker or podman): make test")


# MARK: environment
@pytest.fixture(autouse=True)
def isolated_environment(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """no real user config, fixed terminal size"""
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("USERPROFILE", str(home))
    monkeypatch.setenv("COLUMNS", str(TERMINAL_COLUMNS))
    monkeypatch.setenv("LINES", "50")


# MARK: fake lookup
@pytest.fixture(autouse=True)
def lookup(monkeypatch: pytest.MonkeyPatch) -> FakeLookup:
    # imported here, the script module needs Exempi
    from reverse_geolocate.utils import write_run as write_run_module

    fake = FakeLookup()
    monkeypatch.setattr(write_run_module, "reverse_geolocate", fake)
    return fake


# MARK: run main
@pytest.fixture
def run_main(monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> Callable[..., RunResult]:
    """runs main() with the given command line arguments, returns the output and exit code"""

    from reverse_geolocate import reverse_geolocate as reverse_geolocate_module

    def run(*argv: str | Path) -> RunResult:
        monkeypatch.setattr(sys, "argv", ["reverse-geolocate", *(str(arg) for arg in argv)])
        exit_code: int | str | None = None
        try:
            reverse_geolocate_module.main()
        except SystemExit as e:
            exit_code = e.code
        captured = capsys.readouterr()
        return RunResult(out=captured.out, err=captured.err, exit_code=exit_code, lines=captured.out.splitlines())

    return run


# MARK: files
@pytest.fixture
def sample_folder(tmp_path: Path) -> Path:
    """copy of the repository sample XMP files"""
    folder = tmp_path / "samples"
    folder.mkdir()
    for file in SAMPLE_FILES:
        shutil.copy(file, folder / file.name)
    return folder


@pytest.fixture
def snapshot() -> Callable[[Path], dict[Path, bytes]]:
    """content of all files below a folder, to check that nothing was changed or added"""

    def take(folder: Path) -> dict[Path, bytes]:
        return {path: path.read_bytes() for path in sorted(folder.rglob("*")) if path.is_file()}

    return take


# __END__
