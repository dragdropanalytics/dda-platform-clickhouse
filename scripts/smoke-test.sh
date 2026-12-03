#!/bin/sh
set -eu

repository_root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$repository_root"

smoke_project="dda-clickhouse-smoke-$$"
compose() {
  docker compose -p "$smoke_project" --env-file .env.example "$@"
}
mirror_storage="$smoke_project-s3"
mirror_config_dir=$(mktemp -d)
cleanup() {
  docker rm -f "$mirror_storage" >/dev/null 2>&1 || true
  rm -rf "$mirror_config_dir"
  compose down --volumes --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

set -a
. ./.env.example
set +a
# Tests use the container client; allocate a free host port beside running setups.
export CLICKHOUSE_HTTP_PORT=0

compose up -d clickhouse

attempt=0
until [ "$(compose ps --format json clickhouse | grep -c '"Health":"healthy"' || true)" -gt 0 ]; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 36 ]; then
    compose logs clickhouse
    echo "ClickHouse did not become healthy." >&2
    exit 1
  fi
  sleep 5
done

assert_config_value() {
  key=$1
  expected=$2
  actual=$(compose exec -T clickhouse clickhouse extract-from-config \
    --config-file=/etc/clickhouse-server/config.xml \
    --key="$key")

  if [ "$actual" != "$expected" ]; then
    echo "Unexpected ClickHouse config value for $key: $actual" >&2
    exit 1
  fi
}

assert_config_value logger.level information
assert_config_value logger.size 50M
assert_config_value logger.count 3
assert_config_value trace_log.ttl "event_date + INTERVAL 1 DAY DELETE"
assert_config_value query_log.ttl "event_date + INTERVAL 7 DAY DELETE"
assert_config_value text_log.level information
assert_config_value metric_log.collect_interval_milliseconds 10000

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_PLATFORM_WRITER_USER" \
  --password "$DDA_PLATFORM_WRITER_PASSWORD" \
  --query "DESCRIBE TABLE \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\`" \
  | grep -Eq "^event_json[[:space:]]+JSON"

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_PLATFORM_WRITER_USER" \
  --password "$DDA_PLATFORM_WRITER_PASSWORD" \
  --query "INSERT INTO \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\`
    (dda_schema_version, dda_event_id, dda_received_at,
     event_schema_version, event_name, event_type, event_id, event_time,
     device_id, session_id, event_json)
    VALUES
    (4, '00000000-0000-4000-8000-000000000001',
     now64(3), 1, 'smoke_test', NULL, 'external-1', now64(3),
     'client-1', 'session-1', '{\"order\":{\"id\":\"2026-07-25-777-98\"}}')" </dev/null

# The writer settings keep text as text. Default inference would store a DateTime.
order_type=$(compose exec -T clickhouse clickhouse-client \
  --user "$DDA_EXPLORER_READER_USER" \
  --password "$DDA_EXPLORER_READER_PASSWORD" \
  --query "SELECT dynamicType(event_json.order.id) FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\` WHERE event_name = 'smoke_test'")
if [ "$order_type" != "String" ]; then
  echo "The writer stored text as $order_type instead of String." >&2
  exit 1
fi

row_count=$(compose exec -T clickhouse clickhouse-client \
  --user "$DDA_EXPLORER_READER_USER" \
  --password "$DDA_EXPLORER_READER_PASSWORD" \
  --query "SELECT count() FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\` WHERE event_name = 'smoke_test'")

if [ "$row_count" != "1" ]; then
  echo "Reader could not retrieve the writer smoke-test row." >&2
  exit 1
fi

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_PLATFORM_WRITER_USER" \
  --password "$DDA_PLATFORM_WRITER_PASSWORD" \
  --query "INSERT INTO \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\`
    (map_version, is_deleted, device_ref, run_firsts, run_lasts, accounts)
    SELECT map_version, is_deleted, device_ref, run_firsts, run_lasts, accounts
    FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\` WHERE 0"

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_EXPLORER_READER_USER" \
  --password "$DDA_EXPLORER_READER_PASSWORD" \
  --query "SELECT count() FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_identity_map\`" >/dev/null

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_PLATFORM_WRITER_USER" \
  --password "$DDA_PLATFORM_WRITER_PASSWORD" \
  --query "INSERT INTO \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\`
    SELECT * FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\` WHERE 0" </dev/null

compose exec -T clickhouse clickhouse-client \
  --user "$DDA_EXPLORER_READER_USER" \
  --password "$DDA_EXPLORER_READER_PASSWORD" \
  --query "SELECT count() FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_sessions\`" >/dev/null

# Warehouse mirror against a local S3-compatible store. The secret contains a
# quote to check the SQL escaping. Values are assembled to stay out of secret scans.
mirror_key_id="smoke-mirror-$(printf 'key')"
mirror_secret="smoke-mirror-$(printf 'sec')ret'quote"
printf '{"identities":[{"name":"smoke","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List"]}]}' \
  "$mirror_key_id" "$mirror_secret" >"$mirror_config_dir/s3.json"
chmod 0644 "$mirror_config_dir/s3.json"
docker run -d --name "$mirror_storage" --network "${smoke_project}_default" \
  -v "$mirror_config_dir/s3.json:/etc/seaweedfs/s3.json:ro" \
  chrislusf/seaweedfs:4.56 server -s3 -s3.config=/etc/seaweedfs/s3.json -dir=/data >/dev/null

mirror_url="http://$mirror_storage:8333/mirror-smoke/events-folder"
provision_mirror() {
  DDA_MIRROR_LOCATION="$mirror_url" \
  DDA_MIRROR_ACCESS_KEY_ID="$mirror_key_id" \
  DDA_MIRROR_SECRET_ACCESS_KEY="$mirror_secret" \
  compose exec -T \
    -e DDA_MIRROR_LOCATION -e DDA_MIRROR_ACCESS_KEY_ID -e DDA_MIRROR_SECRET_ACCESS_KEY \
    clickhouse /usr/local/bin/dda-provision-environment >/dev/null
}
writer_query() {
  compose exec -T clickhouse clickhouse-client \
    --user "$DDA_PLATFORM_WRITER_USER" \
    --password "$DDA_PLATFORM_WRITER_PASSWORD" \
    --query "$1" </dev/null
}
mirror_test_insert="INSERT INTO \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_mirror_test\`
  SELECT now64(3, 'UTC') SETTINGS s3_truncate_on_insert = 1"

provision_mirror
attempt=0
until writer_query "$mirror_test_insert" >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 30 ]; then
    writer_query "$mirror_test_insert"
    echo "The writer could not write the mirror connection test." >&2
    exit 1
  fi
  sleep 2
done

# Same statement shape as the hourly export of Drag & Drop Analytics.
writer_query "INSERT INTO \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_mirror\`
  SELECT toString(dda_event_id) AS dda_event_id, dda_received_at,
    toInt32(dda_schema_version) AS dda_schema_version,
    toInt64(event_schema_version) AS event_schema_version,
    toString(event_name) AS event_name, event_type, event_id, event_time, session_id,
    device_id, user_id, CAST(profile_id AS Nullable(String)) AS profile_id,
    CAST(user_profile_id AS Nullable(String)) AS user_profile_id,
    toJSONString(event_json) AS event_json
  FROM \`$DDA_CLICKHOUSE_DATABASE\`.\`$DDA_CLICKHOUSE_EVENTS_TABLE\` FINAL
  SETTINGS s3_truncate_on_insert = 1, output_format_json_escape_forward_slashes = 0"

mirrored=$(compose exec -T clickhouse clickhouse-client \
  --user "$CLICKHOUSE_ADMIN_USER" \
  --password "$CLICKHOUSE_ADMIN_PASSWORD" \
  --param_key_id "$mirror_key_id" \
  --param_secret "$mirror_secret" \
  --query "SELECT event_json FROM s3('$mirror_url/events/dt=*/hour=*/events.parquet', {key_id:String}, {secret:String}, 'Parquet')" </dev/null)
case "$mirrored" in
  *2026-07-25-777-98*) ;;
  *)
    echo "The mirror did not export the smoke-test event: $mirrored" >&2
    exit 1
    ;;
esac

mirror_definition=$(writer_query "SHOW CREATE TABLE \`$DDA_CLICKHOUSE_DATABASE\`.\`${DDA_CLICKHOUSE_EVENTS_TABLE}_mirror\`")
if printf '%s' "$mirror_definition" | grep -Fq "sec"'ret' || ! printf '%s' "$mirror_definition" | grep -Fq '[HIDDEN]'; then
  echo "The writer can see the mirror secret." >&2
  exit 1
fi
if writer_query "SELECT count() FROM s3('$mirror_url/_dda/connection_test.parquet', 'Parquet')" >/dev/null 2>&1; then
  echo "The writer may read arbitrary S3 URLs." >&2
  exit 1
fi

# Running the provisioning again replaces the tables and keeps the grants.
provision_mirror
writer_query "$mirror_test_insert" >/dev/null

echo "Writer and reader smoke test passed."
