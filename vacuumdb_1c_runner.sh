#!/usr/bin/env bash
# Targeted vacuumdb maintenance for 1C hot tables

set -uo pipefail
trap 'rc=$?; echo "[ERROR] line=$LINENO cmd=$BASH_COMMAND rc=$rc" >&2' ERR
set -E
umask 027

CONFIG_FILE="/etc/vacuumdb-1c/vacuumdb-1c.conf"

usage() {
cat <<'EOH'
Usage:
  vacuumdb_1c_runner.sh [--config FILE] [--dry-run] [--verbose] [--limit N] [--no-ddl]

Options:
  --config FILE   Path to config file
  -d, --dry-run   Show actions only
  -v, --verbose   Verbose logging
  -l, --limit N   Override LIMIT from config
  --no-ddl        Disable conditional ALTER TABLE ... SET (...)
  -h, --help      Show help
EOH
exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    -d|--dry-run) CLI_DRY_RUN=1; shift ;;
    -v|--verbose) CLI_VERBOSE=1; shift ;;
    -l|--limit) CLI_LIMIT="$2"; shift 2 ;;
    --no-ddl) CLI_NO_DDL=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

[[ -f "$CONFIG_FILE" ]] || { echo "Config not found: $CONFIG_FILE" >&2; exit 1; }

# shellcheck disable=SC1090
source "$CONFIG_FILE"

DRY_RUN="${CLI_DRY_RUN:-$DRY_RUN}"
VERBOSE="${CLI_VERBOSE:-$VERBOSE}"
LIMIT="${CLI_LIMIT:-$LIMIT}"
if [[ "${CLI_NO_DDL:-0}" -eq 1 ]]; then
  ENABLE_AUTOVACUUM_TUNING=0
fi

PSQL_BIN="${PG_BIN_DIR}/psql"
VACUUMDB_BIN="${PG_BIN_DIR}/vacuumdb"

log() {
  local msg="$1"
  printf '[%s] %s\n' "$(date +'%F %T')" "$msg" | tee -a "$LOGFILE"
}

fatal() {
  log "ERROR: $1"
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fatal "Required command not found: $1"
}

trim_line() {
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<< "${1:-}"
}

float_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

join_by() {
  local delim="$1"
  shift
  local out=""
  local item
  for item in "$@"; do
    if [[ -n "$out" ]]; then out+="$delim"; fi
    out+="$item"
  done
  printf '%s' "$out"
}

schema_excluded() {
  local schema="$1"
  local x
  for x in "${EXCLUDE_SCHEMAS[@]}"; do
    if [[ "$schema" == "$x" ]]; then return 0; fi
  done
  return 1
}

table_excluded() {
  local table="$1"
  local pattern
  for pattern in "${EXCLUDE_TABLES[@]}"; do
    if [[ "$table" == $pattern ]]; then return 0; fi
  done
  return 1
}

is_hot_1c_table() {
  local relname="$1"
  [[ "$relname" == _document* || "$relname" == _inforg* ]]
}

get_loadavg_1m() {
  awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0"
}

IOSTAT_CACHE_TS=0
IOSTAT_CACHE_VAL=""

get_max_iostat_util() {
  if [[ "$ENABLE_IOSTAT_THROTTLING" -ne 1 ]]; then
    return 1
  fi

  command -v iostat >/dev/null 2>&1 || return 1

  local now
  now="$(date +%s)"

  if (( now - IOSTAT_CACHE_TS < IOSTAT_CACHE_SEC )) && [[ -n "$IOSTAT_CACHE_VAL" ]]; then
    printf '%s\n' "$IOSTAT_CACHE_VAL"
    return 0
  fi

  local val
  val="$(LC_ALL=C iostat -x 1 2 2>/dev/null | awk '
    /^Device/ {
      util_col = 0
      for (i = 1; i <= NF; i++) if ($i == "%util") util_col = i
      next
    }
    util_col > 0 && NF >= util_col && $1 != "avg-cpu:" {
      gsub(/,/, ".", $util_col)
      if (($util_col + 0) > max) max = ($util_col + 0)
    }
    END {
      if (util_col > 0) print max + 0
    }'
  )"

  [[ -n "$val" ]] || return 1

  IOSTAT_CACHE_TS="$now"
  IOSTAT_CACHE_VAL="$val"
  printf '%s\n' "$val"
}

get_online_cpus() {
  command -v nproc >/dev/null 2>&1 && nproc || echo 1
}

get_parallel_budget() {
  local cpus budget
  cpus="$(get_online_cpus)"
  budget=$(( cpus - RESERVED_CPU_FOR_1C ))
  if (( budget < 0 )); then
    budget=0
  fi
  if (( budget > MAX_TOTAL_PARALLEL_WORKERS )); then
    budget="$MAX_TOTAL_PARALLEL_WORKERS"
  fi
  echo "$budget"
}

choose_parallel_workers() {
  local size_bytes="$1"
  local base_workers=0
  local budget
  local per_job_budget

  if (( size_bytes > SIZE_THRESHOLD_4 )); then
    base_workers=4
  elif (( size_bytes > SIZE_THRESHOLD_2 )); then
    base_workers=2
  fi

  budget="$(get_parallel_budget)"
  if (( MAX_PARALLEL_JOBS > 0 )); then
    per_job_budget=$(( budget / MAX_PARALLEL_JOBS ))
  else
    per_job_budget=0
  fi

  if (( per_job_budget < 0 )); then
    per_job_budget=0
  fi

  if (( base_workers > per_job_budget )); then
    base_workers="$per_job_budget"
  fi

  echo "$base_workers"
}

build_conn_args() {
  CONN_ARGS=(--dbname="$DATABASE_NAME")
  if [[ -n "${DB_USER:-}" ]]; then CONN_ARGS+=(--username="$DB_USER"); fi
  if [[ -n "${PGHOST:-}" ]]; then CONN_ARGS+=(--host="$PGHOST"); fi
  if [[ -n "${PGPORT:-}" ]]; then CONN_ARGS+=(--port="$PGPORT"); fi
}

init_clients() {
  [[ -x "$PSQL_BIN" ]] || fatal "psql binary is not executable: $PSQL_BIN"
  [[ -x "$VACUUMDB_BIN" ]] || fatal "vacuumdb binary is not executable: $VACUUMDB_BIN"

  build_conn_args

  PSQL=("$PSQL_BIN" -X -v ON_ERROR_STOP=1 "${CONN_ARGS[@]}")
  VACUUMDB_BASE=("$VACUUMDB_BIN" "${CONN_ARGS[@]}")
}

get_candidate_tables() {
  local sql
  sql=$(
    cat <<SQL
SELECT
    schemaname,
    relname,
    pg_total_relation_size((format('%I.%I', schemaname, relname))::regclass)::bigint AS size_bytes,
    n_dead_tup::bigint
FROM pg_stat_user_tables
WHERE n_dead_tup > $DEAD_TUP_THRESHOLD
  AND n_dead_tup > (GREATEST(n_live_tup, 1) * $DEAD_TUP_PERCENT)
  AND GREATEST(
        coalesce(last_vacuum, '-infinity'::timestamptz),
        coalesce(last_autovacuum, '-infinity'::timestamptz)
      ) < now() - make_interval(mins => $MINUTES_SINCE_LAST_VACUUM)
  AND schemaname NOT LIKE 'pg_temp%'
ORDER BY n_dead_tup DESC
LIMIT $LIMIT;
SQL
  )
  "${PSQL[@]}" -tA -F $'\x1f' -c "$sql"
}

build_table_pattern() {
  local schema="$1"
  local table="$2"

  "${PSQL[@]}" -tA \
    -v v_schema="$schema" \
    -v v_table="$table" \
    <<EOF
SELECT format('%I.%I', :'v_schema', :'v_table');
EOF
}

get_effective_autovacuum_settings() {
  local schema="$1"
  local table="$2"

  "${PSQL[@]}" \
    -v v_schema="$schema" \
    -v v_table="$table" \
    -tA -F '|' \
    <<EOF
WITH rel AS (
    SELECT c.reloptions
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = :'v_schema'
      AND c.relname = :'v_table'
      AND c.relkind IN ('r', 'p')
),
opts AS (
    SELECT
        max(
            CASE
                WHEN opt LIKE 'autovacuum_vacuum_scale_factor=%'
                THEN split_part(opt, '=', 2)::numeric
            END
        ) AS table_vacuum_scale,
        max(
            CASE
                WHEN opt LIKE 'autovacuum_vacuum_insert_threshold=%'
                THEN split_part(opt, '=', 2)::integer
            END
        ) AS table_insert_threshold,
        max(
            CASE
                WHEN opt LIKE 'autovacuum_vacuum_insert_scale_factor=%'
                THEN split_part(opt, '=', 2)::numeric
            END
        ) AS table_insert_scale,
        max(
            CASE
                WHEN opt LIKE 'autovacuum_analyze_scale_factor=%'
                THEN split_part(opt, '=', 2)::numeric
            END
        ) AS table_analyze_scale
    FROM rel
    LEFT JOIN LATERAL unnest(coalesce(reloptions, '{}'::text[])) AS opt ON true
)
SELECT
    coalesce(table_vacuum_scale, current_setting('autovacuum_vacuum_scale_factor')::numeric),
    coalesce(table_insert_threshold, current_setting('autovacuum_vacuum_insert_threshold')::integer),
    coalesce(table_insert_scale, current_setting('autovacuum_vacuum_insert_scale_factor')::numeric),
    coalesce(table_analyze_scale, current_setting('autovacuum_analyze_scale_factor')::numeric)
FROM opts;
EOF
}

build_alter_options() {
  local effective_vacuum_scale="$1"
  local effective_insert_threshold="$2"
  local effective_insert_scale="$3"
  local effective_analyze_scale="$4"
  local opts=()

  if float_gt "$effective_vacuum_scale" "$TARGET_AUTOVACUUM_SCALE_FACTOR"; then
    opts+=("autovacuum_vacuum_scale_factor = $TARGET_AUTOVACUUM_SCALE_FACTOR")
  fi

  if (( effective_insert_threshold > TARGET_AUTOVACUUM_INSERT_THRESHOLD )); then
    opts+=("autovacuum_vacuum_insert_threshold = $TARGET_AUTOVACUUM_INSERT_THRESHOLD")
  fi

  if float_gt "$effective_insert_scale" "$TARGET_AUTOVACUUM_INSERT_SCALE_FACTOR"; then
    opts+=("autovacuum_vacuum_insert_scale_factor = $TARGET_AUTOVACUUM_INSERT_SCALE_FACTOR")
  fi

  if float_gt "$effective_analyze_scale" "$TARGET_AUTOVACUUM_ANALYZE_SCALE_FACTOR"; then
    opts+=("autovacuum_analyze_scale_factor = $TARGET_AUTOVACUUM_ANALYZE_SCALE_FACTOR")
  fi

  if (( ${#opts[@]} == 0 )); then
    return 1
  fi

  join_by ", " "${opts[@]}"
}

run_conditional_alter() {
  local schema="$1"
  local table="$2"
  local full_name
  local settings
  local effective_vacuum_scale
  local effective_insert_threshold
  local effective_insert_scale
  local effective_analyze_scale
  local alter_opts
  local alter_sql

  full_name="$(trim_line "$(build_table_pattern "$schema" "$table")")"

  settings="$(get_effective_autovacuum_settings "$schema" "$table")" || {
    log "WARN: cannot read autovacuum settings for $full_name"
    return 1
  }

  IFS='|' read -r \
    effective_vacuum_scale \
    effective_insert_threshold \
    effective_insert_scale \
    effective_analyze_scale <<< "$settings"

  effective_vacuum_scale="$(trim_line "$effective_vacuum_scale")"
  effective_insert_threshold="$(trim_line "$effective_insert_threshold")"
  effective_insert_scale="$(trim_line "$effective_insert_scale")"
  effective_analyze_scale="$(trim_line "$effective_analyze_scale")"

  [[ -n "$effective_vacuum_scale" \
     && -n "$effective_insert_threshold" \
     && -n "$effective_insert_scale" \
     && -n "$effective_analyze_scale" ]] || {
    log "WARN: empty autovacuum settings for $full_name"
    return 1
  }

  if (( VERBOSE == 1 )); then
    log "Current effective autovacuum for $full_name: vacuum_scale=$effective_vacuum_scale insert_threshold=$effective_insert_threshold insert_scale=$effective_insert_scale analyze_scale=$effective_analyze_scale"
  fi

  alter_opts="$(build_alter_options \
    "$effective_vacuum_scale" \
    "$effective_insert_threshold" \
    "$effective_insert_scale" \
    "$effective_analyze_scale")" || {
    if (( VERBOSE == 1 )); then log "Skip ALTER for $full_name: already equal or more aggressive"; fi
    return 0
  }

  alter_sql="ALTER TABLE $full_name SET ($alter_opts);"

  if (( DRY_RUN == 1 )); then
    log "DRY-RUN: $alter_sql"
    return 0
  fi

  log "ALTER: $alter_sql"
  if ! "${PSQL[@]}" -q -c "$alter_sql" >>"$LOGFILE" 2>&1; then
    log "WARN: ALTER failed for $full_name"
    return 1
  fi

  return 0
}

should_analyze_table() {
  local schema="$1"
  local table="$2"
  local result

  if (( ANALYZE_EVERY_RUN == 1 )); then
    echo 1
    return
  fi

  result="$(
    "${PSQL[@]}" -tA \
      -v v_schema="$schema" \
      -v v_table="$table" \
      <<EOF
SELECT CASE
  WHEN n_mod_since_analyze >= $ANALYZE_MOD_THRESHOLD THEN 1
  WHEN GREATEST(
         coalesce(last_analyze, '-infinity'::timestamptz),
         coalesce(last_autoanalyze, '-infinity'::timestamptz)
       ) < now() - make_interval(mins => $ANALYZE_STALE_MINUTES)
    THEN 1
  ELSE 0
END
FROM pg_stat_user_tables
WHERE schemaname = :'v_schema'
  AND relname = :'v_table';
EOF
  )"

  echo "$(trim_line "$result")"
}

build_vacuumdb_cmd() {
  local schema="$1"
  local table="$2"
  local size_bytes="$3"
  local table_pattern
  local parallel_workers
  local need_analyze

  table_pattern="$(trim_line "$(build_table_pattern "$schema" "$table")")"
  parallel_workers="$(choose_parallel_workers "$size_bytes")"
  need_analyze="$(should_analyze_table "$schema" "$table")"

  CMD=()
  if (( TABLE_TIMEOUT_SEC > 0 )); then
    CMD+=(timeout --signal=TERM --kill-after=30s "${TABLE_TIMEOUT_SEC}s")
  fi
  if command -v ionice >/dev/null 2>&1; then CMD+=(ionice -c "$IONICE_CLASS"); fi
  CMD+=(nice -n "$NICE_LEVEL")
  CMD+=("${VACUUMDB_BASE[@]}")

  (( VERBOSE == 1 )) && CMD+=(--verbose --echo) || CMD+=(--quiet)

  if [[ "$need_analyze" == "1" ]]; then
    CMD+=(--analyze)
  fi

  CMD+=(--skip-locked)
  CMD+=(--no-truncate)
  CMD+=(--table="$table_pattern")

  if (( parallel_workers > 0 )); then
    CMD+=(--parallel="$parallel_workers")
  fi
}

pause_between_launches() {
  local load1
  local io_util

  load1="$(get_loadavg_1m)"

  if float_gt "$load1" "$HIGH_LOAD_THRESHOLD"; then
    sleep "$HIGH_LOAD_PAUSE_SEC"
    return
  fi

  io_util="$(get_max_iostat_util || true)"
  if [[ -n "$io_util" ]] && float_gt "$io_util" "$HIGH_IO_UTIL_THRESHOLD"; then
    sleep "$HIGH_LOAD_PAUSE_SEC"
  else
    sleep "$MIN_PAUSE_SEC"
  fi
}

format_size_gb() {
  awk -v bytes="$1" 'BEGIN { printf "%.2f", bytes / 1024 / 1024 / 1024 }'
}

# ---- prechecks ----

require_cmd awk
require_cmd sed
require_cmd tee
require_cmd date
require_cmd flock
require_cmd nice
require_cmd timeout

init_clients

mkdir -p "$(dirname "$LOGFILE")" || fatal "Cannot create log directory"
touch "$LOGFILE" || fatal "Cannot write log file: $LOGFILE"

mkdir -p "$(dirname "$LOCKFILE")" || fatal "Cannot create lock directory"
exec 9>"$LOCKFILE" || fatal "Cannot open lock file: $LOCKFILE"
if ! flock -n 9; then
  fatal "Another instance is already running"
fi

if [[ "$ENABLE_IOSTAT_THROTTLING" -eq 1 ]] && ! command -v iostat >/dev/null 2>&1; then
  log "WARN: iostat not found, IO throttling disabled"
fi

start_time=$(date +%s)
declare -a PIDS=()
processed_tables=0
launched_jobs=0
fail=0

log "START: db=$DATABASE_NAME dry_run=$DRY_RUN ddl=$ENABLE_AUTOVACUUM_TUNING limit=$LIMIT"

candidate_output="$(get_candidate_tables)" || fatal "Cannot fetch candidate tables"

if [[ -z "$candidate_output" ]]; then
  end_time=$(date +%s)
  elapsed=$((end_time - start_time))
  log "FINISH: no candidate tables, elapsed=${elapsed}s"
  exit 0
fi

# Token semaphore for stable parallelism control
tmp_fifo="$(mktemp -u)"
mkfifo "$tmp_fifo"
exec 8<>"$tmp_fifo"
rm -f "$tmp_fifo"

for ((i=0; i<MAX_PARALLEL_JOBS; i++)); do
  printf '.' >&8
done

# ---- main loop ----

while IFS=$'\x1f' read -r schemaname relname size_bytes dead_tup; do
  [[ -n "$schemaname" && -n "$relname" && -n "$size_bytes" && -n "$dead_tup" ]] || continue

  if schema_excluded "$schemaname"; then
    if (( VERBOSE == 1 )); then log "Skip excluded schema: $schemaname.$relname"; fi
    continue
  fi

  if table_excluded "$relname"; then
    if (( VERBOSE == 1 )); then log "Skip excluded table: $schemaname.$relname"; fi
    continue
  fi

  processed_tables=$((processed_tables + 1))

  if (( ENABLE_AUTOVACUUM_TUNING == 1 )) && is_hot_1c_table "$relname"; then
    run_conditional_alter "$schemaname" "$relname"
  fi

  build_vacuumdb_cmd "$schemaname" "$relname" "$size_bytes"
  full_name="$(trim_line "$(build_table_pattern "$schemaname" "$relname")")"
  size_gb="$(format_size_gb "$size_bytes")"

  if (( DRY_RUN == 1 )); then
    log "DRY-RUN: $(printf '%q ' "${CMD[@]}")"
    continue
  fi

  read -r -n 1 _token <&8

  (
    table_start_ts="$(date +%s)"
    if "${CMD[@]}" >>"$LOGFILE" 2>&1; then
      elapsed_tbl=$(( $(date +%s) - table_start_ts ))
      log "VACUUMED: $full_name size_gb=$size_gb dead_tup=$dead_tup elapsed=${elapsed_tbl}s"
      printf '.' >&8
      exit 0
    else
      elapsed_tbl=$(( $(date +%s) - table_start_ts ))
      log "ERROR: vacuumdb failed for $full_name size_gb=$size_gb dead_tup=$dead_tup elapsed=${elapsed_tbl}s"
      printf '.' >&8
      exit 1
    fi
  ) &
  PIDS+=("$!")
  launched_jobs=$((launched_jobs + 1))

  pause_between_launches
done <<< "$candidate_output"

# ---- wait/status ----

for pid in "${PIDS[@]}"; do
  if ! wait "$pid"; then
    fail=1
  fi
done

end_time=$(date +%s)
elapsed=$((end_time - start_time))

if (( fail == 0 )); then
  log "SUCCESS: processed=$processed_tables launched=$launched_jobs elapsed=${elapsed}s"
  exit 0
else
  log "FINISH WITH ERRORS: processed=$processed_tables launched=$launched_jobs elapsed=${elapsed}s"
  exit 2
fi
