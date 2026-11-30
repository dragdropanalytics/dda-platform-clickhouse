#!/bin/sh
set -eu

require_identifier() {
  variable_name=$1
  eval "value=\${$variable_name:-}"
  if ! printf '%s' "$value" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
    echo "$variable_name must be a non-empty ClickHouse identifier." >&2
    exit 1
  fi
}

for variable_name in \
  DDA_CLICKHOUSE_DATABASE \
  DDA_CLICKHOUSE_EVENTS_TABLE \
  DDA_PLATFORM_WRITER_USER \
  DDA_EXPLORER_READER_USER; do
  require_identifier "$variable_name"
done

: "${DDA_PLATFORM_WRITER_PASSWORD:?Set DDA_PLATFORM_WRITER_PASSWORD}"
: "${DDA_EXPLORER_READER_PASSWORD:?Set DDA_EXPLORER_READER_PASSWORD}"

clickhouse_query() {
  clickhouse-client \
    --user "$CLICKHOUSE_USER" \
    --password "$CLICKHOUSE_PASSWORD" \
    "$@"
}

clickhouse_query --query "CREATE DATABASE IF NOT EXISTS \`$DDA_CLICKHOUSE_DATABASE\`"

clickhouse_query --multiquery --query "
CREATE TABLE IF NOT EXISTS \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\`
(
  dda_schema_version UInt16,
  dda_event_id UUID,
  dda_received_at DateTime64(3, 'UTC'),
  event_schema_version UInt32,
  event_name LowCardinality(String),
  event_type Nullable(String),
  event_id Nullable(String),
  event_time Nullable(DateTime64(3, 'UTC')),
  device_id Nullable(String),
  user_id Nullable(String),
  profile_id Nullable(UUID),
  user_profile_id Nullable(UUID),
  session_id Nullable(String),
  event_json JSON
)
ENGINE = ReplacingMergeTree
PARTITION BY toYYYYMM(dda_received_at)
ORDER BY (
  dda_received_at,
  dda_event_id
)
SETTINGS non_replicated_deduplication_window = 1000;
"

# Identity map next to the events table: one row per device or session
# reference with its login runs. Drag & Drop Analytics rebuilds it from the
# delivered login evidence. Reports read it to follow the last login.
clickhouse_query --multiquery --query "
CREATE TABLE IF NOT EXISTS \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\`
(
  map_version UInt64,
  is_deleted UInt8,
  device_ref UUID,
  run_firsts Array(DateTime64(3, 'UTC')),
  run_lasts Array(DateTime64(3, 'UTC')),
  accounts Array(UUID)
)
ENGINE = ReplacingMergeTree(map_version, is_deleted)
ORDER BY device_ref;
"

# Sessions from inactivity, precomputed per profile. One row per session and
# inactivity timeout in minutes (config_key). Drag & Drop Analytics keeps it
# current after each delivery. Reports read it instead of calculating
# sessions per query.
clickhouse_query --multiquery --query "
CREATE TABLE IF NOT EXISTS \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\`
(
  config_key UInt32,
  map_version UInt64,
  is_deleted UInt8,
  profile_ref UUID,
  session_start DateTime64(3, 'UTC'),
  session_end DateTime64(3, 'UTC'),
  events UInt32
)
ENGINE = ReplacingMergeTree(map_version, is_deleted)
PARTITION BY toYYYYMM(session_start)
ORDER BY (config_key, profile_ref, session_start);
"

clickhouse_query \
  --param_writer_password "$DDA_PLATFORM_WRITER_PASSWORD" \
  --query "CREATE USER IF NOT EXISTS \`$DDA_PLATFORM_WRITER_USER\` IDENTIFIED WITH sha256_password BY {writer_password:String} SETTINGS input_format_try_infer_dates = 0, input_format_try_infer_datetimes = 0"
clickhouse_query \
  --param_reader_password "$DDA_EXPLORER_READER_PASSWORD" \
  --query "CREATE USER IF NOT EXISTS \`$DDA_EXPLORER_READER_USER\` IDENTIFIED WITH sha256_password BY {reader_password:String}"

clickhouse_query --query "GRANT INSERT, SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\` TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT INSERT, SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\` TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT INSERT, SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\` TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT SELECT ON system.tables TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT SHOW TABLES ON \`$DDA_CLICKHOUSE_DATABASE\`.* TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\` TO \`$DDA_EXPLORER_READER_USER\`"
clickhouse_query --query "GRANT SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\` TO \`$DDA_EXPLORER_READER_USER\`"
clickhouse_query --query "GRANT SELECT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\` TO \`$DDA_EXPLORER_READER_USER\`"

echo "Provisioned exclusive dda_native_v4 table $DDA_CLICKHOUSE_DATABASE.$DDA_CLICKHOUSE_EVENTS_TABLE with its identity map and session table."
