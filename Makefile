.DEFAULT_GOAL := help

# package name from the [project] table in pyproject.toml (other tables also have "name =")
# PACKAGE_MODULE is the import name: "-" and "." become "_" (corelibs-datetime -> corelibs_datetime)
PACKAGE_NAME := $(shell sed -nE '/^\[project\]/,/^\[/ s/^name[[:space:]]*=[[:space:]]*["'\'']([^"'\'']*)["'\''].*/\1/p' pyproject.toml)
ifeq ($(PACKAGE_NAME),)
$(error Could not read [project] name from pyproject.toml)
endif
PACKAGE_MODULE := $(subst .,_,$(subst -,_,$(PACKAGE_NAME)))

# Python versions for test-all: every CPython minor version uv can install
# that matches requires-python in pyproject.toml (uv evaluates the specifier).
#   PYTHON_MAX=3.14        cap the highest version
#   PYTHON_PRERELEASE=1    include alpha/beta/rc versions
#   PYTHON_VERSIONS="3.12"  override the list completely
PYTHON_MAX ?=
PYTHON_PRERELEASE ?=
REQUIRES_PYTHON := $(shell sed -nE 's/^requires-python[[:space:]]*=[[:space:]]*["'\'']([^"'\'']*)["'\''].*/\1/p' pyproject.toml)
PYTHON_VERSION_PATTERN := $(if $(filter 1 yes true,$(PYTHON_PRERELEASE)),[0-9]+((a|b|rc)[0-9]+)?,[0-9]+)
PYTHON_VERSIONS ?= $(if $(REQUIRES_PYTHON),$(shell \
	uv python list '$(REQUIRES_PYTHON)' --only-downloads --all-versions \
	| sed -nE 's/^cpython-([0-9]+)\.([0-9]+)\.$(PYTHON_VERSION_PATTERN)-.*/\1 \2/p' \
	| sort -u -k1,1n -k2,2n \
	| awk -v max='$(PYTHON_MAX)' 'BEGIN { split(max, m, ".") } \
		max == "" || $$1 < m[1] || ($$1 == m[1] && $$2 <= m[2]) { print $$1 "." $$2 }'))

# MARK: help
help:
	@echo "Available targets:"
	@echo "  check           format-check, lint, test"
	@echo "  check-all       format-check, lint-full, test-all"
	@echo "  format          format code with ruff"
	@echo "  format-check    check formatting with ruff"
	@echo "  lint            ruff + ty"
	@echo "  lint-full       ruff + ty + pyright"
	@echo "  lint-ruff       ruff only"
	@echo "  lint-ty         ty only"
	@echo "  lint-pyright    pyright only"
	@echo "  lint-fix        auto-fix with ruff + ty"
	@echo "  lint-fix-ruff   auto-fix with ruff only"
	@echo "  lint-fix-ty     auto-fix with ty only"
	@echo "  python-versions show Python versions used by test-all"
	@echo "  test            run tests: local with Exempi, else in the container, else integration tests skipped"
	@echo "  test-all        test on all supported Python versions"
	@echo "  test-local      run tests locally with uv (integration tests skipped without Exempi)"
	@echo "  test-all-local  test-local on all supported Python versions"
	@echo "  test-container  run tests in the container (docker or podman)"
	@echo "  coverage        tests with coverage report"
	@echo "  coverage-clean  remove coverage output"
	@echo "  clean           remove build/coverage/cache files"
	@echo "  lock-check      verify uv.lock is up to date"
	@echo "  lock            update uv.lock from pyproject.toml"
	@echo "  sync            sync .venv with uv.lock"
	@echo "  upgrade         upgrade all dependencies and sync"
	@echo "  build           clean build into dist/"
	@echo "  publish-check   abort if the pyproject.toml version is already on PYPI_CHECK"
	@echo "  publish         publish-check, publish dist/ to PYPI_PUBLISH"
	@echo "  release         publish-check, lock-check, format-check, lint-full, test-all, build, publish"
	@echo "                  (integration tests must run, skipped is an error)"
	@echo ""
	@echo "Settings (make <target> NAME=value):"
	@echo "  TEST_MODE       auto (default), local or container"
	@echo "  TEST_ARGS       extra pytest arguments, e.g. TEST_ARGS=\"-x tests/integration\""
	@echo "  CONTAINER       container tool, default: docker or podman, the first one found"
	@echo "  PYTHON_MAX      highest Python version for test-all, e.g. PYTHON_MAX=3.14"
	@echo "  PYTHON_PRERELEASE=1  test-all also on alpha/beta/rc Python versions"
	@echo "  PYPI_CHECK      index to check for an existing version, default: https://pypi.org/simple/"
	@echo "  PYPI_PUBLISH    upload URL for publish, default: https://upload.pypi.org/legacy/"
	@echo "  PYTHON_VERSIONS override the Python versions for test-all, e.g. PYTHON_VERSIONS=\"3.11 3.14\""

check: format-check lint test
check-all: format-check lint-full test-all

# MARK: dependencies
lock:
	uv lock

sync:
	uv sync

upgrade:
	uv lock --upgrade
	uv sync

# MARK: format
format-check:
	uv run ruff format --check
format:
	uv run ruff format

# MARK: linting
lint:
	uv run ruff check
	uv run ty check

lint-full:
	uv run ruff check
	uv run ty check
	uv run pyright

lint-ruff:
	uv run ruff check

lint-ty:
	uv run ty check

lint-pyright:
	uv run pyright

lint-fix:
	uv run ruff check --fix
	uv run ty check --fix

lint-fix-ruff:
	uv run ruff check --fix

lint-fix-ty:
	uv run ty check --fix

# MARK: testing
# where the tests run (TEST_MODE=auto, the default):
#   1. Exempi library installed: locally with uv, the integration tests run
#   2. no Exempi, docker or podman found: in the test container (tests/container/Containerfile, has Exempi)
#   3. neither: locally with uv, the integration tests are reported as skipped
# force a mode: make test TEST_MODE=local or TEST_MODE=container
# REQUIRE_INTEGRATION_TESTS=1: skipped integration tests are an error (set for release)
# test-local and test-all-local always run locally with uv
TEST_MODE ?= auto
# development Python version for "make test" in the container (the image is built with this version)
DEV_PYTHON := $(shell cat .python-version 2>/dev/null)
# Exempi is loaded by libxmp on import
EXEMPI_CHECK = uv run --quiet python -c "from libxmp import XMPMeta; XMPMeta()" >/dev/null 2>&1

# sets "mode" to local or container, and prints why
define test_mode
case "$(TEST_MODE)" in \
	local) mode=local; echo ">>> Tests run locally (TEST_MODE=local)";; \
	container) \
		if [ -z "$(CONTAINER)" ]; then echo "TEST_MODE=container: no docker or podman found, set CONTAINER=<tool>"; exit 1; fi; \
		mode=container; echo ">>> Tests run in the container (TEST_MODE=container, $(CONTAINER))";; \
	auto) \
		if $(EXEMPI_CHECK); then \
			mode=local; echo ">>> Exempi found: tests run locally, with the integration tests"; \
		elif [ -n "$(CONTAINER)" ]; then \
			mode=container; echo ">>> Exempi not found: tests run in the container ($(CONTAINER))"; \
		else \
			mode=local; echo ">>> Exempi not found and no docker or podman: the integration tests are SKIPPED"; \
		fi;; \
	*) echo "Unknown TEST_MODE '$(TEST_MODE)': auto, local or container"; exit 1;; \
esac
endef

test:
	@$(test_mode); \
	if [ "$$mode" = container ]; then \
		if [ -z "$(DEV_PYTHON)" ]; then echo "No Python version in .python-version"; exit 1; fi; \
		$(call container_test,$(DEV_PYTHON)); \
	else \
		uv run pytest $(TEST_ARGS); \
	fi

test-all:
	@if [ -z "$(strip $(PYTHON_VERSIONS))" ]; then echo "No Python versions found"; exit 1; fi
	@$(test_mode); \
	for v in $(PYTHON_VERSIONS); do \
		if [ "$$mode" = container ]; then \
			$(call container_test,$$v) || exit 1; \
		else \
			echo "=== Python $$v ==="; \
			uv run --isolated --python $$v pytest -q $(TEST_ARGS) || exit 1; \
		fi; \
	done

test-local:
	uv run pytest $(TEST_ARGS)

test-all-local:
	@$(MAKE) --no-print-directory test-all TEST_MODE=local

# MARK: test container
# docker or podman, the first one found, override with: make test CONTAINER=podman
# pytest arguments: make test TEST_ARGS="-x tests/integration"
# one image per Python version: reverse-geolocate-test:py3.11, ...
CONTAINER ?= $(shell command -v docker 2>/dev/null || command -v podman 2>/dev/null)
CONTAINER_IMAGE ?= reverse-geolocate-test
CONTAINER_FILE = tests/container/Containerfile
TEST_ARGS ?=

# build the image for Python $(1) and run the full test suite in it
define container_test
echo "=== Python $(1) (container) ===" && \
$(CONTAINER) build --quiet --file $(CONTAINER_FILE) --build-arg PYTHON_VERSION=$(1) --tag $(CONTAINER_IMAGE):py$(1) . >/dev/null && \
$(CONTAINER) run --rm $(CONTAINER_IMAGE):py$(1) $(TEST_ARGS)
endef

# always in the container
test-container:
	@$(MAKE) --no-print-directory test TEST_MODE=container

python-versions:
	@echo $(PYTHON_VERSIONS)

# MARK: coverage
# run all tests with coverage (terminal, html in htmlcov/, xml in coverage.xml)
coverage:
	uv run pytest --cov=$(PACKAGE_MODULE) --cov-context=test --cov-report=term-missing --cov-report=html --cov-report=xml

coverage-clean:
	rm -rf htmlcov .coverage .coverage.* coverage.xml

# MARK: cleanup
clean: coverage-clean
	rm -rf dist .pytest_cache .ruff_cache
	find . -type d -name __pycache__ -not -path "./.venv/*" -exec rm -rf {} +

# MARK: build and publish
lock-check:
	uv lock --check

build:
	rm -rf dist
	uv build

# package index: PYPI_CHECK (simple index, to check if a version exists), PYPI_PUBLISH (upload URL)
# override both for another index, e.g. Test PyPI:
#   make publish PYPI_CHECK=https://test.pypi.org/simple/ PYPI_PUBLISH=https://test.pypi.org/legacy/
PYPI_CHECK ?= https://pypi.org/simple/
PYPI_PUBLISH ?= https://upload.pypi.org/legacy/
# without a trailing "/", and the host for uv auth (scheme://host)
PYPI_CHECK_URL = $(patsubst %/,%,$(PYPI_CHECK))
PYPI_CHECK_HOST = $(shell echo '$(PYPI_CHECK)' | sed -E 's|^([a-z]+://[^/]+).*|\1|')

# abort if the version in pyproject.toml is already on the index (PYPI_CHECK)
# a token from "uv auth login <host>" is used if there is one (private index), pypi.org needs none
# the token is passed to curl via stdin config, so it is not visible in the process list
publish-check:
	@version="$$(uv version --short)" || exit 1; \
	token="$$(uv auth token $(PYPI_CHECK_HOST) 2>/dev/null)" || token=""; \
	if [ -n "$$token" ]; then auth="user = \"__token__:$$token\""; else auth=""; fi; \
	index="$$(mktemp)"; \
	status="$$(printf '%s\n' "$$auth" \
		| curl -s -K - -o "$$index" -w '%{http_code}' "$(PYPI_CHECK_URL)/$(PACKAGE_NAME)/")"; \
	if [ "$$status" = "404" ]; then \
		rm -f "$$index"; echo "$(PACKAGE_NAME) $$version: not published yet (first release)"; exit 0; \
	fi; \
	if [ "$$status" != "200" ]; then \
		rm -f "$$index"; echo "Cannot read the index $(PYPI_CHECK_URL)/$(PACKAGE_NAME)/ (HTTP $$status)"; exit 1; \
	fi; \
	if grep -qF -e "$(PACKAGE_MODULE)-$$version-" -e "$(PACKAGE_MODULE)-$$version.tar.gz" "$$index"; then \
		rm -f "$$index"; echo "$(PACKAGE_NAME) $$version is already published on $(PYPI_CHECK_URL), update the version in pyproject.toml"; exit 1; \
	fi; \
	rm -f "$$index"; \
	echo "$(PACKAGE_NAME) $$version: not published yet on $(PYPI_CHECK_URL)"

publish: publish-check
	uv publish --publish-url $(PYPI_PUBLISH) --check-url $(PYPI_CHECK) --username __token__

# full release: version check first (abort before running all checks), lock check, checks, all Python versions,
# clean build, publish
# skipped integration tests are an error for a release
release: export REQUIRE_INTEGRATION_TESTS = 1
release: publish-check lock-check format-check lint-full test-all build publish

.PHONY: help check check-all \
	lock sync upgrade lock-check \
	format format-check \
	lint lint-full lint-ruff lint-ty lint-pyright lint-fix lint-fix-ruff lint-fix-ty \
	test test-all test-local test-all-local test-container python-versions \
	coverage coverage-clean clean \
	build publish-check publish release
