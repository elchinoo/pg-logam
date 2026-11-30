EXTENSION = logam
MODULES = logam
# 1.1, 1.2 and 1.3 install scripts are generated: a full install of version N is the install script of
# the previous version plus the upgrade script, so a fresh install and an upgrade cannot differ.
DATA = logam--1.0.sql logam--1.0--1.1.sql logam--1.1--1.2.sql logam--1.2--1.3.sql logam--1.3--1.4.sql
DATA_built = logam--1.1.sql logam--1.2.sql logam--1.3.sql logam--1.4.sql
REGRESS = logam counter
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# rebuild when the compatibility header changes
logam.o: logam_compat.h

# edit logam--1.0.sql or one of the logam--X--Y.sql upgrade scripts, never the generated files
logam--1.1.sql: logam--1.0.sql logam--1.0--1.1.sql
	{ cat logam--1.0.sql; echo; grep -v '^\\echo' logam--1.0--1.1.sql; } > $@

logam--1.2.sql: logam--1.1.sql logam--1.1--1.2.sql
	{ cat logam--1.1.sql; echo; grep -v '^\\echo' logam--1.1--1.2.sql; } > $@

logam--1.3.sql: logam--1.2.sql logam--1.2--1.3.sql
	{ cat logam--1.2.sql; echo; grep -v '^\\echo' logam--1.2--1.3.sql; } > $@

logam--1.4.sql: logam--1.3.sql logam--1.3--1.4.sql
	{ cat logam--1.3.sql; echo; grep -v '^\\echo' logam--1.3--1.4.sql; } > $@
