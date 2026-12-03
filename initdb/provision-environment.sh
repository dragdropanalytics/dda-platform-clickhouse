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

# Warehouse mirror (optional). ClickHouse writes the events as Parquet into
# the customer's bucket. The key stays in ClickHouse: the writer may only
# insert into the two prepared S3 tables and sees the secret as [HIDDEN].
mirror_location=${DDA_MIRROR_LOCATION:-}
if [ -z "$mirror_location" ]; then
  exit 0
fi

: "${DDA_MIRROR_ACCESS_KEY_ID:?Set DDA_MIRROR_ACCESS_KEY_ID for the warehouse mirror}"
: "${DDA_MIRROR_SECRET_ACCESS_KEY:?Set DDA_MIRROR_SECRET_ACCESS_KEY for the warehouse mirror}"

mirror_fail() {
  echo "$1" >&2
  exit 1
}

# Bucket folders: letters, numbers and . _ = - per segment, no dot segments.
mirror_prefix() {
  prefix=$(printf '%s' "$1" | sed 's#^/*##; s#/*$##')
  if [ -z "$prefix" ]; then
    return 0
  fi
  if ! printf '%s' "$prefix" | grep -Eq '^[A-Za-z0-9._=-]+(/[A-Za-z0-9._=-]+)*$' \
    || printf '/%s/' "$prefix" | grep -Eq '/\.{1,2}/'; then
    mirror_fail "DDA_MIRROR_LOCATION has an invalid folder: $prefix"
  fi
  printf '%s/' "$prefix"
}

case "$mirror_location" in
  s3://* | gs://*)
    mirror_rest=${mirror_location#*://}
    mirror_bucket=${mirror_rest%%/*}
    case "$mirror_rest" in
      */*) mirror_folder=$(mirror_prefix "${mirror_rest#*/}") ;;
      *) mirror_folder= ;;
    esac
    if ! printf '%s' "$mirror_bucket" | grep -Eq '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$' \
      || printf '%s' "$mirror_bucket" | grep -Fq '..'; then
      mirror_fail "DDA_MIRROR_LOCATION has an invalid bucket name: $mirror_bucket"
    fi
    if [ "${mirror_location%%://*}" = s3 ]; then
      mirror_region=${DDA_MIRROR_AWS_REGION:-}
      if ! printf '%s' "$mirror_region" | grep -Eq '^[a-z]{2}(-gov)?-[a-z]+-[0-9]$'; then
        mirror_fail "Set DDA_MIRROR_AWS_REGION to the region of the S3 bucket, for example eu-central-1."
      fi
      mirror_url="https://$mirror_bucket.s3.$mirror_region.amazonaws.com/$mirror_folder"
    else
      mirror_url="https://storage.googleapis.com/$mirror_bucket/$mirror_folder"
    fi
    ;;
  http://* | https://*)
    # Other S3-compatible storage: the full URL of the folder.
    if ! printf '%s' "$mirror_location" | grep -Eq "^https?://[^[:space:]'\\\\{}]+$"; then
      mirror_fail "DDA_MIRROR_LOCATION is not a valid URL."
    fi
    mirror_url="${mirror_location%/}/"
    ;;
  *)
    mirror_fail "DDA_MIRROR_LOCATION must start with s3://, gs:// or https://."
    ;;
esac

for mirror_value in "$DDA_MIRROR_ACCESS_KEY_ID" "$DDA_MIRROR_SECRET_ACCESS_KEY"; do
  if [ "$(printf '%s' "$mirror_value" | wc -l)" -ne 0 ]; then
    mirror_fail "The warehouse mirror key must be a single line."
  fi
done

sql_string() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/\\\\/\\\\\\\\/g; s/'/\\\\'/g")"
}

mirror_table="${DDA_CLICKHOUSE_EVENTS_TABLE}_mirror"
mirror_test_table="${DDA_CLICKHOUSE_EVENTS_TABLE}_mirror_test"
mirror_key_id=$(sql_string "$DDA_MIRROR_ACCESS_KEY_ID")
mirror_secret=$(sql_string "$DDA_MIRROR_SECRET_ACCESS_KEY")

# The tables hold no data, so replacing them applies a new location or key.
# Grants stay with the table names. The statements go through stdin to keep
# the key out of the process list.
printf '%s\n' "
CREATE OR REPLACE TABLE \`$DDA_CLICKHOUSE_DATABASE\`.\`$mirror_table\`
(
  dda_event_id String,
  dda_received_at DateTime64(3, 'UTC'),
  dda_schema_version Int32,
  event_schema_version Int64,
  event_name String,
  event_type Nullable(String),
  event_id Nullable(String),
  event_time Nullable(DateTime64(3, 'UTC')),
  session_id Nullable(String),
  device_id Nullable(String),
  user_id Nullable(String),
  profile_id Nullable(String),
  user_profile_id Nullable(String),
  event_json String
)
ENGINE = S3($(sql_string "${mirror_url}events/dt={_partition_id}.parquet"), $mirror_key_id, $mirror_secret, 'Parquet')
PARTITION BY formatDateTime(dda_received_at, '%Y-%m-%d/hour=%H/events');
CREATE OR REPLACE TABLE \`$DDA_CLICKHOUSE_DATABASE\`.\`$mirror_test_table\` (checked_at DateTime64(3, 'UTC'))
ENGINE = S3($(sql_string "${mirror_url}_dda/connection_test.parquet"), $mirror_key_id, $mirror_secret, 'Parquet');
" | clickhouse_query --multiquery

clickhouse_query --query "GRANT INSERT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`$mirror_table\` TO \`$DDA_PLATFORM_WRITER_USER\`"
clickhouse_query --query "GRANT INSERT ON \`$DDA_CLICKHOUSE_DATABASE\`.\`$mirror_test_table\` TO \`$DDA_PLATFORM_WRITER_USER\`"

echo "Provisioned the warehouse mirror tables $mirror_table and $mirror_test_table for $mirror_url"
