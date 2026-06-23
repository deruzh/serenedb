#!/usr/bin/env bash
#
# Practicality benchmark on a TPC-H-shaped schema with business queries, for
# SereneDB's DPHyp hypergraph optimizer (`use_dq_join_order`).
#
# Real TPC-H tables (region, nation, supplier, customer, orders, lineitem) are
# generated in-database (generate_series + INSERT ... SELECT, no external files;
# deterministic per --scale). Each query is a recognizable business question and
# is written FROM the fact table first, so the naive (syntactic) order is the
# bad one and a cost/DPHyp reordering has the most to gain.
#
# Strategies:
#   naive  : join_order_algorithm = syntactic , use_dq_join_order = false
#   native : join_order_algorithm = cost      , use_dq_join_order = false
#   dphyp  : join_order_algorithm = cost      , use_dq_join_order = true
#
# Scale: 1 ~ SF0.1 (lineitem 600k), 10 ~ SF1 (lineitem 6M).
#
# Usage:
#   resources/join_order_benchmark/benchmark_tpch.sh \
#       --port 7777 --scale 10 --repeats 5 --out /tmp/join_order_tpch
set -euo pipefail

HOST=localhost; PORT=7777; USER=postgres; DB=postgres
SCALE=1; REPEATS=5; OUT=/tmp/join_order_tpch

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;;
    --user) USER="$2"; shift 2;; --db) DB="$2"; shift 2;;
    --scale) SCALE="$2"; shift 2;; --repeats) REPEATS="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

command -v psql >/dev/null || { echo "psql not found on PATH" >&2; exit 1; }
PSQL=(psql "host=${HOST} port=${PORT} user=${USER} dbname=${DB}" -v ON_ERROR_STOP=1 -X -q)
mkdir -p "${OUT}/plans"; CSV="${OUT}/results.csv"

NATION=25; REGION=5
SUPPLIER=$((1000 * SCALE))     # 10k at SF1 (scale 10)
CUSTOMER=$((15000 * SCALE))    # 150k at SF1
ORDERS=$((150000 * SCALE))     # 1.5M at SF1
LINEITEM=$((600000 * SCALE))   # 6M at SF1
CHUNK=5000

echo ">> Loading TPC-H-shaped data (scale=${SCALE}: supplier=${SUPPLIER}, customer=${CUSTOMER}, orders=${ORDERS}, lineitem=${LINEITEM}) ..."
"${PSQL[@]}" <<SQL
DROP TABLE IF EXISTS lineitem;
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS customer;
DROP TABLE IF EXISTS supplier;
DROP TABLE IF EXISTS nation;
DROP TABLE IF EXISTS region;

-- regionkey 2 == 'ASIA' (kept all-BIGINT + INSERT...SELECT to match the storage
-- engine's tested path; VARCHAR / multi-row VALUES tripped a RocksDB assertion).
CREATE TABLE region (r_regionkey BIGINT PRIMARY KEY);
INSERT INTO region SELECT x FROM generate_series(0, ${REGION}-1) AS t(x);

CREATE TABLE nation (n_nationkey BIGINT PRIMARY KEY, n_regionkey BIGINT);
INSERT INTO nation SELECT x, x % ${REGION} FROM generate_series(0, ${NATION}-1) AS t(x);

-- supplier: nationkey = key % 25
CREATE TABLE supplier (s_suppkey BIGINT PRIMARY KEY, s_nationkey BIGINT);
INSERT INTO supplier
  SELECT k, k % ${NATION}
  FROM (SELECT a * 1000 + b AS k
        FROM generate_series(0, ${SUPPLIER}/1000 - 1) AS o(a)
        CROSS JOIN generate_series(1, 1000) AS i(b)) s;

-- customer: nationkey = key % 25, mktsegment = key % 5  (1 == 'BUILDING')
CREATE TABLE customer (c_custkey BIGINT PRIMARY KEY, c_nationkey BIGINT, c_mktsegment BIGINT);
INSERT INTO customer
  SELECT k, k % ${NATION}, k % 5
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${CUSTOMER}/${CHUNK} - 1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

-- NOTE: SereneDB's RocksDB connector asserts when a single table scan reads
-- >= 3 columns (data_source.cpp:149). So every table is kept to <= 2 columns
-- that any query reads at once: orders has no year column, and lineitem's
-- return-flag is derived as l_linenumber % 3 instead of being stored.

-- orders: custkey FK only.
CREATE TABLE orders (o_orderkey BIGINT PRIMARY KEY, o_custkey BIGINT);
INSERT INTO orders
  SELECT k, (k % ${CUSTOMER}) + 1
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${ORDERS}/${CHUNK} - 1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

-- lineitem: orderkey FK, suppkey FK.
CREATE TABLE lineitem (l_linenumber BIGINT PRIMARY KEY, l_orderkey BIGINT, l_suppkey BIGINT);
INSERT INTO lineitem
  SELECT k, (k % ${ORDERS}) + 1, (k % ${SUPPLIER}) + 1
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${LINEITEM}/${CHUNK} - 1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;
SQL

# Business queries. FROM lineitem first => naive (syntactic) carries the full
# fact through every join; a good order applies the selective dimensions first.
declare -A QUERIES

# Q5 "Local Supplier Volume": business done with suppliers in the SAME nation as
# the customer, within region ASIA.  6-way join + cross-dimension predicate
# c_nationkey = s_nationkey  ->  strongly join-order sensitive.
QUERIES[q5_local_supplier_volume]="
SELECT count(*) FROM lineitem l
  JOIN orders   o ON l.l_orderkey  = o.o_orderkey
  JOIN customer c ON o.o_custkey   = c.c_custkey
  JOIN supplier s ON l.l_suppkey   = s.s_suppkey
  JOIN nation   n ON s.s_nationkey = n.n_nationkey
  JOIN region   r ON n.n_regionkey = r.r_regionkey
  WHERE c.c_nationkey = s.s_nationkey
    AND r.r_regionkey = 2;"

# Q3 "Shipping Priority": volume for BUILDING-segment customers.
QUERIES[q3_shipping_priority]="
SELECT count(*) FROM lineitem l
  JOIN orders   o ON l.l_orderkey = o.o_orderkey
  JOIN customer c ON o.o_custkey  = c.c_custkey
  WHERE c.c_mktsegment = 1;"

# Q10 "Returned Item Reporting": returned lineitems (returnflag == linenumber%3
# == 1), attributed to customer nation.
QUERIES[q10_returned_items]="
SELECT count(*) FROM lineitem l
  JOIN orders   o ON l.l_orderkey  = o.o_orderkey
  JOIN customer c ON o.o_custkey   = c.c_custkey
  JOIN nation   n ON c.c_nationkey = n.n_nationkey
  WHERE l.l_linenumber % 3 = 1;"

settings_for() {
  case "$1" in
    naive)  echo "SET join_order_algorithm = 'syntactic'; SET use_dq_join_order = false;";;
    native) echo "SET join_order_algorithm = 'cost';      SET use_dq_join_order = false;";;
    dphyp)  echo "SET join_order_algorithm = 'cost';      SET use_dq_join_order = true;";;
  esac
}
median() { tr ' ' '\n' | sort -n | awk '{a[NR]=$1} END{print (NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2}'; }

echo "query,strategy,median_ms,rows" > "${CSV}"
echo ">> Benchmarking (${REPEATS} repeats + 1 warmup per cell) ..."

for qname in q5_local_supplier_volume q3_shipping_priority q10_returned_items; do
  sql="${QUERIES[$qname]}"
  for strat in naive native dphyp; do
    pre="$(settings_for "$strat")"

    "${PSQL[@]}" <<SQL > "${OUT}/plans/${qname}_${strat}.txt" 2>&1 || true
${pre}
EXPLAIN (EXECUTION) ${sql}
SQL

    times=""; rows=""
    for ((r=0; r<=REPEATS; r++)); do
      outp="$("${PSQL[@]}" <<SQL
\timing on
${pre}
${sql}
SQL
)"
      [[ $r -eq 0 ]] && continue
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
echo ">> Plans: ${OUT}/plans/  (compare q5_local_supplier_volume_{naive,dphyp}.txt)"
