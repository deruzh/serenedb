#!/usr/bin/env bash
#
# Business benchmark with a CLEAR DPHyp win.
#
# Scenario: "promotion-sale category affinity for promotions in PRIORITY regions."
#   - `promotion` and `sale` share a product CATEGORY key with FEW distinct
#     values -> promotion JOIN sale ON cat is MANY-TO-MANY (~ N*N/CATS rows).
#   - the selective dimension `priority_region` joins promotion on a DIFFERENT
#     key (region), so its filter reduces only `promotion`, NOT `sale`. Therefore
#     the join ORDER decides whether the huge many-to-many runs on all data
#     (bad) or on the reduced promotion (good). (If the dimension joined on `cat`
#     too, the filter would push to both facts and order would not matter.)
#
# Business question:
#   SELECT count(*)                                  -- promo x sale co-occurrences
#   FROM promotion p JOIN sale s ON p.cat = s.cat    -- same product category
#                    JOIN priority_region r ON p.region = r.region_id
#   WHERE r.priority < TOP;                          -- promo in a priority region
#
#   naive (syntactic) : promotion JOIN sale FIRST -> huge many-to-many intermediate
#   native / dphyp    : priority_region first -> reduce promotion -> small join
#
# All tables all-BIGINT; every query reads <= 2 columns per table (works around
# the SereneDB RocksDB scan limitation on >= 3-column reads).
#
# Usage:
#   resources/join_order_benchmark/benchmark_affinity.sh \
#       --port 7777 --scale 1 --cats 500 --regions 100 --top 2 --repeats 3
set -euo pipefail

HOST=localhost; PORT=7777; USER=postgres; DB=postgres
SCALE=1; CATS=500; REGIONS=100; TOP=2; REPEATS=3; OUT=/tmp/join_order_aff

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;;
    --user) USER="$2"; shift 2;; --db) DB="$2"; shift 2;;
    --scale) SCALE="$2"; shift 2;; --cats) CATS="$2"; shift 2;;
    --regions) REGIONS="$2"; shift 2;; --top) TOP="$2"; shift 2;;
    --repeats) REPEATS="$2"; shift 2;; --out) OUT="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

command -v psql >/dev/null || { echo "psql not found on PATH" >&2; exit 1; }
PSQL=(psql "host=${HOST} port=${PORT} user=${USER} dbname=${DB}" -v ON_ERROR_STOP=1 -X -q)
mkdir -p "${OUT}/plans"; CSV="${OUT}/results.csv"

N=$((100000 * SCALE))   # rows in promotion and sale
CHUNK=5000
OUTER=$((N / CHUNK))
PERCAT=$((N / CATS))

echo ">> Loading data (scale=${SCALE}: promotion=sale=${N}, categories=${CATS} (~${PERCAT}/cat), regions=${REGIONS}, priority<${TOP}) ..."
echo "   naive promotion*sale ~ $((N * PERCAT)) rows; smart ~ $(( TOP * N / REGIONS * PERCAT )) rows"
"${PSQL[@]}" <<SQL
DROP TABLE IF EXISTS promotion;
DROP TABLE IF EXISTS sale;
DROP TABLE IF EXISTS priority_region;

-- priority_region: priority = region_id; "priority regions" = priority < TOP
CREATE TABLE priority_region (region_id BIGINT PRIMARY KEY, priority BIGINT);
INSERT INTO priority_region SELECT x, x FROM generate_series(0, ${REGIONS}-1) AS t(x);

-- promotion: category key (many-to-many with sale) + region key (to the dim)
CREATE TABLE promotion (promo_id BIGINT PRIMARY KEY, cat BIGINT, region BIGINT);
INSERT INTO promotion
  SELECT k, k % ${CATS}, k % ${REGIONS}
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${OUTER}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

CREATE TABLE sale (sale_id BIGINT PRIMARY KEY, cat BIGINT);
INSERT INTO sale
  SELECT k, k % ${CATS}
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${OUTER}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;
SQL

declare -A QUERIES
# Control: no filter -> the many-to-many is unavoidable -> order can't help.
QUERIES[all_regions]="
SELECT count(*) FROM promotion p
  JOIN sale s            ON p.cat = s.cat
  JOIN priority_region r ON p.region = r.region_id;"
# Headline: only priority regions -> reduce promotion first wins big.
QUERIES[priority_regions]="
SELECT count(*) FROM promotion p
  JOIN sale s            ON p.cat = s.cat
  JOIN priority_region r ON p.region = r.region_id
  WHERE r.priority < ${TOP};"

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
for qname in all_regions priority_regions; do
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
echo; echo ">> CSV: ${CSV}"; echo ">> Plans: ${OUT}/plans/ (compare priority_regions_{naive,dphyp}.txt)"
