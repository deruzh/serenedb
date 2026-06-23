#!/usr/bin/env bash
#
# Reproducible join-order benchmark for SereneDB's ported DPHyp hypergraph
# optimizer (the `use_dq_join_order` GUC).
#
# It is fully self-contained and recreatable:
#   * data is generated inside the database with generate_series + CREATE TABLE
#     AS (no external files, deterministic for a given --scale),
#   * each query is run under three join-order strategies and timed,
#   * the optimized plan (join order) is captured with EXPLAIN.
#
# Strategies:
#   naive  : join_order_algorithm = syntactic , use_dq_join_order = off
#   native : join_order_algorithm = cost      , use_dq_join_order = off
#   dphyp  : join_order_algorithm = cost      , use_dq_join_order = on
#
# Requirements: a running serened and `psql` on PATH.
#   ./build/bin/serened ./build_dir --server.endpoint='pgsql+tcp://0.0.0.0:7777'
#
# Usage:
#   resources/join_order_benchmark/benchmark.sh \
#       --host localhost --port 7777 --user postgres --db postgres \
#       --scale 10 --repeats 5 --out /tmp/join_order
#
set -euo pipefail

HOST=localhost
PORT=7777
USER=postgres
DB=postgres
SCALE=1          # 1 ~ SF0.1 (lineitem 600k); use 10 for ~SF1 (lineitem 6M)
REPEATS=5
OUT=/tmp/join_order

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2;;
    --port) PORT="$2"; shift 2;;
    --user) USER="$2"; shift 2;;
    --db) DB="$2"; shift 2;;
    --scale) SCALE="$2"; shift 2;;
    --repeats) REPEATS="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

command -v psql >/dev/null || { echo "psql not found on PATH" >&2; exit 1; }

PSQL=(psql "host=${HOST} port=${PORT} user=${USER} dbname=${DB}"
      -v ON_ERROR_STOP=1 -X -q)

mkdir -p "${OUT}/plans"
CSV="${OUT}/results.csv"

# Row counts scaled from a TPC-H-like shape (big fact, small dimensions).
REGION=5
NATION=25
CUSTOMER=$((15000 * SCALE))
ORDERS=$((150000 * SCALE))
LINEITEM=$((600000 * SCALE))

# SereneDB's generate_series (presto sequence) caps at 10000 rows per call, so
# large tables are built by cross-joining a small inner series (CHUNK rows) with
# an outer series. All big counts are multiples of CHUNK.
CHUNK=5000
CUST_OUT=$((CUSTOMER / CHUNK))
ORD_OUT=$((ORDERS / CHUNK))
LINE_OUT=$((LINEITEM / CHUNK))

echo ">> Loading synthetic data (scale=${SCALE}: lineitem=${LINEITEM}, orders=${ORDERS}, customer=${CUSTOMER}) ..."
# SereneDB supports CREATE TABLE (+PK) and INSERT ... SELECT FROM generate_series,
# but NOT CREATE TABLE AS, so populate with INSERT ... SELECT.
"${PSQL[@]}" <<SQL
DROP TABLE IF EXISTS lineitem;
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS customer;
DROP TABLE IF EXISTS nation;
DROP TABLE IF EXISTS region;

CREATE TABLE region (r_regionkey BIGINT PRIMARY KEY);
INSERT INTO region SELECT x FROM generate_series(0, ${REGION}-1) AS t(x);

CREATE TABLE nation (n_nationkey BIGINT PRIMARY KEY, n_regionkey BIGINT);
INSERT INTO nation SELECT x, x % ${REGION} FROM generate_series(0, ${NATION}-1) AS t(x);

CREATE TABLE customer (c_custkey BIGINT PRIMARY KEY, c_nationkey BIGINT);
INSERT INTO customer
  SELECT k, k % ${NATION}
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${CUST_OUT}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

CREATE TABLE orders (o_orderkey BIGINT PRIMARY KEY, o_custkey BIGINT);
INSERT INTO orders
  SELECT k, (k % ${CUSTOMER}) + 1
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${ORD_OUT}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

CREATE TABLE lineitem (l_linenumber BIGINT PRIMARY KEY, l_orderkey BIGINT);
INSERT INTO lineitem
  SELECT k, (k % ${ORDERS}) + 1
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${LINE_OUT}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;
SQL

# --- queries (inner-join only, where DPHyp applies) -------------------------
declare -A QUERIES
QUERIES[q3_cust_nation_region]="
SELECT count(*) FROM customer c
  JOIN nation n ON c.c_nationkey = n.n_nationkey
  JOIN region r ON n.n_regionkey = r.r_regionkey;"
QUERIES[q4_orders_cust_nation_region]="
SELECT count(*) FROM orders o
  JOIN customer c ON o.o_custkey = c.c_custkey
  JOIN nation n ON c.c_nationkey = n.n_nationkey
  JOIN region r ON n.n_regionkey = r.r_regionkey;"
QUERIES[q5_lineitem_orders_cust_nation_region]="
SELECT count(*) FROM lineitem l
  JOIN orders o ON l.l_orderkey = o.o_orderkey
  JOIN customer c ON o.o_custkey = c.c_custkey
  JOIN nation n ON c.c_nationkey = n.n_nationkey
  JOIN region r ON n.n_regionkey = r.r_regionkey;"

settings_for() {
  case "$1" in
    naive)  echo "SET join_order_algorithm = 'syntactic'; SET use_dq_join_order = false;";;
    native) echo "SET join_order_algorithm = 'cost';      SET use_dq_join_order = false;";;
    dphyp)  echo "SET join_order_algorithm = 'cost';      SET use_dq_join_order = true;";;
  esac
}

# Median of a whitespace-separated list of numbers.
median() { tr ' ' '\n' | sort -n | awk '{a[NR]=$1} END{print (NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2}'; }

echo "query,strategy,median_ms,rows" > "${CSV}"
echo ">> Benchmarking (${REPEATS} repeats + 1 warmup per cell) ..."

for qname in q3_cust_nation_region q4_orders_cust_nation_region q5_lineitem_orders_cust_nation_region; do
  sql="${QUERIES[$qname]}"
  for strat in naive native dphyp; do
    pre="$(settings_for "$strat")"

    # Capture the optimized plan (join order) once.
    "${PSQL[@]}" <<SQL > "${OUT}/plans/${qname}_${strat}.txt" 2>&1 || true
${pre}
EXPLAIN (EXECUTION) ${sql}
SQL

    # Timed runs: 1 warmup + REPEATS measured. \timing prints "Time: X ms";
    # the query is the last statement so the last Time line is its runtime.
    times=""
    rows=""
    for ((r=0; r<=REPEATS; r++)); do
      outp="$("${PSQL[@]}" <<SQL
\timing on
${pre}
${sql}
SQL
)"
      [[ $r -eq 0 ]] && continue   # warmup
      t="$(printf '%s\n' "$outp" | grep -oE 'Time: [0-9.]+ ms' | tail -1 | grep -oE '[0-9.]+')"
      rows="$(printf '%s\n' "$outp" | grep -oE '^[[:space:]]*[0-9]+[[:space:]]*$' | head -1 | tr -d ' ')"
      times="${times} ${t}"
    done
    med="$(printf '%s' "${times# }" | median)"
    echo "${qname},${strat},${med},${rows}" | tee -a "${CSV}"
  done
done

echo
echo ">> CSV:   ${CSV}"
echo ">> Plans: ${OUT}/plans/  (EXPLAIN output per query/strategy — diff naive vs dphyp for the join order)"
