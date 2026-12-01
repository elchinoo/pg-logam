#!/usr/bin/env python3
"""Reproduce review findings on a disposable empty database.

Usage: python3 test/review.py DBNAME
Use the usual libpq environment. Requires a superuser and a server with
heapnd 1.1, 1.2 and 1.3 installed from the current checkout.
"""

import subprocess
import sys
from contextlib import contextmanager

if len(sys.argv) != 2:
    sys.exit(__doc__)

PSQL = ['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d', sys.argv[1]]
LOCK = """pg_try_advisory_xact_lock(hashtext('heapnd_counter_fold'),
                                    'review_hits'::regclass::oid::int)"""


def sql(statement):
    result = subprocess.run(PSQL, input=statement, text=True, capture_output=True, timeout=15)
    if result.returncode:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.strip()


def expect(label, actual, expected):
    if actual != expected:
        raise RuntimeError(f'{label}: expected {expected!r}, got {actual!r}')
    print(f'PASS {label}', flush=True)


@contextmanager
def connection():
    with subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as psql:
        def execute(statement):
            psql.stdin.write(statement + '\n\\echo review_command_done\n')
            psql.stdin.flush()
            output = []
            for line in psql.stdout:
                if line.rstrip('\n') == 'review_command_done':
                    return '\n'.join(output)
                output.append(line.rstrip('\n'))
            raise RuntimeError('psql disconnected before the command completed')

        try:
            yield execute
        finally:
            psql.stdin.close()


sql("""
CREATE EXTENSION heapnd VERSION '1.1';
CREATE VIEW review_dependent AS SELECT heapnd_counter_fold('pg_class'::regclass);
""")
expect('dependent view survives the current 1.1 to 1.3 upgrade path', sql("""
ALTER EXTENSION heapnd UPDATE TO '1.3';
SELECT extversion, to_regclass('review_dependent') IS NOT NULL
FROM pg_extension WHERE extname = 'heapnd';
"""), '1.3|t')

sql("SELECT heapnd_counter_create('review_hits');")
with connection() as blocker, connection() as folder:
    blocker("""
BEGIN;
LOCK TABLE review_hits_delta_0, review_hits_delta_1 IN ROW EXCLUSIVE MODE;
""")
    expect('autocommit lock timeout returns -1', sql(
        "SELECT heapnd_counter_fold('review_hits', '50ms', true);"), '-1')
    expect('autocommit releases advisory lock', sql(f'SELECT {LOCK};'), 't')
    expect('caught lock timeout returns -1 inside an explicit transaction', folder("""
BEGIN;
SELECT heapnd_counter_fold('review_hits', '50ms', true);
"""), '-1')
    expect('open explicit transaction still holds advisory lock after caught timeout',
           sql(f'SELECT {LOCK};'), 'f')
    blocker('ROLLBACK;')
    expect('busy path returns -1 even after the partition locks are released',
           sql("SELECT heapnd_counter_fold('review_hits', '50ms', true);"), '-1')
    folder('COMMIT;')
    expect('commit releases advisory lock', sql(f'SELECT {LOCK};'), 't')
    blocker("""
BEGIN;
LOCK TABLE review_hits_delta_0, review_hits_delta_1 IN ROW EXCLUSIVE MODE;
""")
    expect('rolled-back savepoint releases advisory lock', folder("""
BEGIN;
SAVEPOINT before_fold;
SELECT heapnd_counter_fold('review_hits', '50ms', true);
ROLLBACK TO before_fold;
"""), '-1')
    expect('another transaction can lock after rollback to savepoint', sql(f'SELECT {LOCK};'), 't')
    folder('ROLLBACK;')
    expect('100 microsecond wait returns -1 before the statement timeout', sql("""
SET statement_timeout = '500ms';
SELECT heapnd_counter_fold('review_hits', '100 microseconds', true);
"""), '-1')
    expect('short timeout in autocommit releases advisory lock', sql(f'SELECT {LOCK};'), 't')


sql("""
INSERT INTO review_hits_base (k,v) VALUES (1,-1);
INSERT INTO review_hits_delta (k,d,g) VALUES (1,9223372036854775807,0),(1,1,0);
""")
expect('the counter total fits bigint', sql('SELECT v FROM review_hits;'), '9223372036854775807')
expect('representable total folds even if the pending subtotal alone exceeds bigint', sql("""
SELECT heapnd_counter_fold('review_hits', force => true);
SELECT v FROM review_hits_base;
SELECT count(*) FROM review_hits_delta;
"""), '1\n9223372036854775807\n0')
sql("INSERT INTO review_hits_delta (k,d,g) VALUES (1,1,0);")
with connection() as folder:
    expect('out-of-range final total fails and leaves the delta intact', folder("""
BEGIN;
DO $$
BEGIN
    PERFORM heapnd_counter_fold('review_hits', force => true);
    RAISE EXCEPTION 'expected numeric_value_out_of_range';
EXCEPTION WHEN numeric_value_out_of_range THEN
    NULL;
END;
$$;
SELECT count(*) FROM review_hits_delta;
"""), '1')
    expect('an error rolled back by the caller releases the lock while the outer transaction stays open',
           sql(f'SELECT {LOCK};'), 't')
    folder('ROLLBACK;')

expect('1.3 rejects an unrelated replacement view in a stale registry', sql("""
DROP VIEW review_hits;
DROP TABLE review_hits_base, review_hits_delta;
CREATE TABLE review_hits_base(k bigint PRIMARY KEY, v bigint);
CREATE TABLE review_hits_delta(k bigint, d bigint, g smallint) PARTITION BY LIST(g);
CREATE TABLE review_hits_delta_0 PARTITION OF review_hits_delta FOR VALUES IN (0);
CREATE TABLE review_hits_delta_1 PARTITION OF review_hits_delta FOR VALUES IN (1);
CREATE VIEW review_hits AS SELECT 'unrelated view' AS tag;
DO $$
BEGIN
    PERFORM heapnd_counter_parts('review_hits');
    RAISE EXCEPTION 'expected object validation failure' USING ERRCODE = 'check_violation';
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%missing or not what heapnd_counter_create made' THEN
        RAISE;
    END IF;
END;
$$;
SELECT 'rejected';
"""), 'rejected')

expect('ordinary role owning its schema cannot create a counter with default grants', sql("""
CREATE ROLE heapnd_review_writer;
CREATE SCHEMA heapnd_review_writer AUTHORIZATION heapnd_review_writer;
SET ROLE heapnd_review_writer;
SET search_path = heapnd_review_writer, public;
DO $$
BEGIN
    PERFORM public.heapnd_counter_create('ordinary');
    RAISE EXCEPTION 'expected insufficient_privilege';
EXCEPTION WHEN insufficient_privilege THEN
    NULL;
END;
$$;
SELECT to_regclass('ordinary') IS NULL;
RESET ROLE;
RESET search_path;
DROP SCHEMA heapnd_review_writer;
DROP ROLE heapnd_review_writer;
"""), 't')
