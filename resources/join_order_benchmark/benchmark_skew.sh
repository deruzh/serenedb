#!/usr/bin/env bash
#
# Join-ORDER-SENSITIVE benchmark for SereneDB's DPHyp hypergraph optimizer.
#
# The companion benchmark.sh uses pure PK->FK star joins: every join is N:1, so
# the result and every intermediate are pinned at the fact size regardless of
# order -> all strategies take the same time. This benchmark is designed so the
# join ORDER changes the intermediate cardinality by orders of magnitude:
#
#   * f1 and f2 are two large tables joined on a LOW-cardinality key `j`
#     (many-to-many): f1 JOIN f2 ON f1.j = f2.j produces ~ N*N/J rows.
#   * dim is a tiny table with a SELECTIVE filter; joining the filtered dim to
#     f1 first reduces f1 to a few percent before the expensive f1-f2 join.
#
#   naive (syntactic) : forced to do f1 JOIN f2 first  -> huge intermediate
#   native / dphyp    : join the selective dim first   -> small intermediate
#
# Strategies (same as benchmark.sh):
#   naive  : join_order_algorithm = syntactic , use_dq_join_order = false
#   native : join_order_algorithm = cost      , use_dq_join_order = false
#   dphyp  : join_order_algorithm = cost      , use_dq_join_order = true
#
# Requirements: a running serened and `psql`.
#
# Usage:
#   resources/join_order_benchmark/benchmark_skew.sh \
#       --port 7777 --scale 1 --sel 2 --repeats 3 --out /tmp/join_order_skew
set -euo pipefail

HOST=localhost; PORT=7777; USER=postgres; DB=postgres
SCALE=1          # f1,f2 rows = 100000 * SCALE
SEL=2            # keep dim rows with sel < SEL (out of 100) -> selectivity ~SEL%
REPEATS=3
OUT=/tmp/join_order_skew

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2;; --port) PORT="$2"; shift 2;;
    --user) USER="$2"; shift 2;; --db) DB="$2"; shift 2;;
    --scale) SCALE="$2"; shift 2;; --sel) SEL="$2"; shift 2;;
    --repeats) REPEATS="$2"; shift 2;; --out) OUT="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

command -v psql >/dev/null || { echo "psql not found on PATH" >&2; exit 1; }
PSQL=(psql "host=${HOST} port=${PORT} user=${USER} dbname=${DB}" -v ON_ERROR_STOP=1 -X -q)
mkdir -p "${OUT}/plans"
CSV="${OUT}/results.csv"

DIM=100
N=$((100000 * SCALE))   # rows in f1 and f2
J=$((5000 * SCALE))     # distinct join-key values -> ~20 rows per key per table
CHUNK=5000
OUTER=$((N / CHUNK))

echo ">> Loading skewed data (scale=${SCALE}: f1=f2=${N}, distinct j=${J}, dim=${DIM}, filter sel<${SEL}) ..."
echo "   naive f1*f2 ~ $((N / J * N)) rows; smart ~ $(( SEL * N / 100 * (N / J) )) rows"
"${PSQL[@]}" <<SQL
DROP TABLE IF EXISTS f1;
DROP TABLE IF EXISTS f2;
DROP TABLE IF EXISTS dim;

CREATE TABLE dim (id BIGINT PRIMARY KEY, sel BIGINT);
INSERT INTO dim SELECT x, x FROM generate_series(0, ${DIM}-1) AS t(x);

-- f1: dk in [0,100) is the FK to dim; j in [0,J) is the many-to-many key.
CREATE TABLE f1 (id BIGINT PRIMARY KEY, dk BIGINT, j BIGINT);
INSERT INTO f1
  SELECT k, k % ${DIM}, k % ${J}
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${OUTER}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;

CREATE TABLE f2 (id BIGINT PRIMARY KEY, j BIGINT);
INSERT INTO f2
  SELECT k, k % ${J}
  FROM (SELECT a * ${CHUNK} + b AS k
        FROM generate_series(0, ${OUTER}-1) AS o(a)
        CROSS JOIN generate_series(1, ${CHUNK}) AS i(b)) s;
SQL

# Two queries: one without the filter (order can't help -> baseline like the
# star benchmark), one with the selective filter (order matters a lot).
declare -A QUERIES
QUERIES[no_filter]="
SELECT count(*) FROM f1
  JOIN f2  ON f1.j = f2.j
  JOIN dim ON f1.dk = dim.id;"
QUERIES[selective_filter]="
SELECT count(*) FROM f1
  JOIN f2  ON f1.j = f2.j
  JOIN dim ON f1.dk = dim.id
  WHERE dim.sel < ${SEL};"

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

for qname in no_filter selective_filter; do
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
echo ">> Plans: ${OUT}/plans/  (diff selective_filter_naive.txt vs selective_filter_dphyp.txt)"
