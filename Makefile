# Short commands for the lab. Run "make" to see them.
.PHONY: help up down test rebuild

help:
	@echo "make up       build everything from zero (or update it)"
	@echo "make test     run the smoke test"
	@echo "make down     delete the whole cluster"
	@echo "make rebuild  down + up, timed"

up:
	@./scripts/up.sh

test:
	@./scripts/smoke-test.sh

down:
	@./scripts/down.sh

rebuild:
	@./scripts/down.sh
	@time ./scripts/up.sh
