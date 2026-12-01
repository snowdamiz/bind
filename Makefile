.PHONY: eval-grouping migrate
eval-grouping:
	python3 -B -m evals.grouping run

migrate:
	./scripts/migrate
