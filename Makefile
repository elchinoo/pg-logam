EXTENSION = logam
DATA = logam--1.0.sql logam--1.0--1.1.sql logam--1.1.sql
MODULES = logam
REGRESS = logam counter
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# rebuild when the compatibility header changes
logam.o: logam_compat.h

# The full 1.1 install script is the 1.0 script plus the upgrade script.  It is
# generated so the three files cannot drift apart: edit logam--1.0.sql or
# logam--1.0--1.1.sql, never logam--1.1.sql.
logam--1.1.sql: logam--1.0.sql logam--1.0--1.1.sql
	{ cat logam--1.0.sql; echo; grep -v '^\\echo' logam--1.0--1.1.sql; } > $@

all: logam--1.1.sql
