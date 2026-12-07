.DEFAULT_GOAL := all

.PHONY: all install installcheck check clean uninstall install-strip
all install installcheck check clean uninstall install-strip:
	+$(MAKE) -C extension $@

.PHONY: postgres stock verify-postgres
postgres:
	tools/build-postgres.sh heapnd

stock:
	tools/build-postgres.sh stock

verify-postgres:
	tools/verify-postgres.sh

PYTHON ?= python3
RESEARCH_TASKS := build-stock build-heapnd verify-source test-postgres test-extension \
	test-core qualify differential classifier adaptive workload performance maintenance \
	expiry heat fdp device trace-export trace

RESEARCH_TASKS += $(addprefix legacy-,baseline bulk churn churn_diag counter hintbits hotrow insert_scale io ttl)

.PHONY: research-list $(addprefix research-,$(RESEARCH_TASKS))
research-list:
	$(PYTHON) tools/research.py list

$(addprefix research-,$(RESEARCH_TASKS)): research-%:
	$(PYTHON) tools/research.py run $* $(RESEARCH_ARGS)


.PHONY: research-verify research-report
research-verify:
	$(PYTHON) tools/research.py verify "$(RUN)"

research-report:
	$(PYTHON) bench/core/classify-gates.py "$(CSV)" $(REPORT_ARGS)
