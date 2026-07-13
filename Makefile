# Convenience targets for local development and CI.
PYTHON ?= python3
PIP ?= $(PYTHON) -m pip

.PHONY: help install install-dev lint fmt audit test smoke run docker-build docker-run

help:
	@echo "Targets:"
	@echo "  install      install runtime deps"
	@echo "  install-dev  install runtime + dev deps"
	@echo "  lint         ruff check"
	@echo "  fmt          ruff format"
	@echo "  audit        pip-audit + bandit"
	@echo "  test         pytest"
	@echo "  smoke        boot the app and hit /healthz"
	@echo "  run          run the dev server (NOT for production)"
	@echo "  docker-build build the production image"
	@echo "  docker-run   run the production image (requires .env)"

install:
	$(PIP) install -r requirements.txt

install-dev:
	$(PIP) install -r requirements-dev.txt

lint:
	$(PYTHON) -m ruff check app mcp_server

fmt:
	$(PYTHON) -m ruff format app mcp_server

audit:
	-$(PYTHON) -m pip_audit -r requirements.txt --strict
	$(PYTHON) -m bandit -r app -q

test:
	$(PYTHON) -m pytest

smoke:
	APP_ENV=test $(PYTHON) -c "import sys; sys.path.insert(0, 'app'); from app import app; client = app.test_client(); r = client.get('/healthz'); assert r.status_code == 200, r.data; print('healthz OK', r.get_json())"

run:
	APP_ENV=development DEBUG=0 $(PYTHON) app/app.py --host 127.0.0.1

docker-build:
	docker build -f deploy/Dockerfile -t diagnostics-workbench:latest .

docker-run:
	docker compose up --build
