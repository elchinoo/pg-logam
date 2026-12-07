EXTENSION = heapnd
MODULES = heapnd
# Versioned install scripts after 1.0 are generated: a full install of version N is the install script of
# the previous version plus the upgrade script, so a fresh install and an upgrade cannot differ.
DATA = heapnd--1.0.sql heapnd--1.0--1.1.sql heapnd--1.1--1.2.sql heapnd--1.2--1.3.sql heapnd--1.3--1.4.sql heapnd--1.4--1.5.sql
DATA_built = heapnd--1.1.sql heapnd--1.2.sql heapnd--1.3.sql heapnd--1.4.sql heapnd--1.5.sql
REGRESS = heapnd counter
REGRESS_OPTS = --inputdir=$(CURDIR)/../test/regression
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# rebuild when the compatibility header changes
heapnd.o: heapnd_compat.h

# edit heapnd--1.0.sql or one of the heapnd--X--Y.sql upgrade scripts, never the generated files
heapnd--1.1.sql: heapnd--1.0.sql heapnd--1.0--1.1.sql
	{ cat heapnd--1.0.sql; echo; grep -v '^\\echo' heapnd--1.0--1.1.sql; } > $@

heapnd--1.2.sql: heapnd--1.1.sql heapnd--1.1--1.2.sql
	{ cat heapnd--1.1.sql; echo; grep -v '^\\echo' heapnd--1.1--1.2.sql; } > $@

heapnd--1.3.sql: heapnd--1.2.sql heapnd--1.2--1.3.sql
	{ cat heapnd--1.2.sql; echo; grep -v '^\\echo' heapnd--1.2--1.3.sql; } > $@

heapnd--1.4.sql: heapnd--1.3.sql heapnd--1.3--1.4.sql
	{ cat heapnd--1.3.sql; echo; grep -v '^\\echo' heapnd--1.3--1.4.sql; } > $@

heapnd--1.5.sql: heapnd--1.4.sql heapnd--1.4--1.5.sql
	{ cat heapnd--1.4.sql; echo; grep -v '^\\echo' heapnd--1.4--1.5.sql; } > $@
