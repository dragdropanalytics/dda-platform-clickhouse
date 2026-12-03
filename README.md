# Drag & Drop Analytics Platform ClickHouse

Versioned deployment kit for a customer-owned ClickHouse destination used by the Drag & Drop Analytics Platform.

The kit creates one Environment-exclusive `dda_native_v4` event table and two
table-specific database users:

- the configured `DDA_PLATFORM_WRITER_USER` for Platform delivery and connection tests
- the configured `DDA_EXPLORER_READER_USER` for read-only Explorer access

Drag & Drop Analytics stores the destination credentials in encrypted form and delivers accepted events to this database. The ClickHouse server, storage, backups, retention, DNS, TLS, firewall rules and upgrades remain under the customer's control.

## Requirements

- Linux server with Docker Engine and Docker Compose
- public hostname such as `clickhouse.example.com`
- valid DNS record for that hostname
- an existing HTTPS reverse proxy, or free ports 80 and 443 for the optional Caddy profile
- persistent storage and a tested backup strategy

The Platform accepts public HTTPS endpoints in production. Do not expose the ClickHouse HTTP port `8123` directly. This kit binds it to `127.0.0.1:18123` by default and expects HTTPS to terminate at a reverse proxy.

## Quick start

Clone the repository and create the local environment file:

```bash
git clone https://github.com/dragdropanalytics/dda-platform-clickhouse.git
cd dda-platform-clickhouse
cp .env.example .env
```

Set `CLICKHOUSE_PUBLIC_HOST`, choose an Environment-specific table and user names,
and replace all three example passwords with independent random values. The `.env`
file is ignored by Git. A table must be assigned to exactly one Platform Environment.

Start ClickHouse:

```bash
docker compose up -d clickhouse
docker compose ps
docker compose logs --tail=100 clickhouse
```

The bootstrap creates the configured database, Environment table, and its two
restricted users when the data volume is initialized for the first time. The example
uses `analytics.events_production`.

### Add another Environment

One ClickHouse instance can host multiple Environments, but every Environment needs
its own table and table-specific users. Copy `.env.example` to a separate ignored file,
retain the same ClickHouse connection settings, and set unique values for:

- `DDA_CLICKHOUSE_EVENTS_TABLE`
- `DDA_PLATFORM_WRITER_USER` and `DDA_PLATFORM_WRITER_PASSWORD`
- `DDA_EXPLORER_READER_USER` and `DDA_EXPLORER_READER_PASSWORD`

Provision it in the already running instance:

```bash
./scripts/provision-environment.sh .env.staging
```

### Resource-conscious system logging

The deployment mounts `config.d/resource-conscious-logging.xml` to keep
ClickHouse diagnostics useful without allowing system logs to dominate a small
destination host. It changes the server file log from `trace` to `information`,
rotates it at 50 MB with three retained files, samples the metric log every ten
seconds and applies short TTLs to high-volume `system.*_log` tables. Query and
part logs remain available for seven days, errors for fourteen days and the
highest-volume diagnostic logs for one to three days.

These limits affect only ClickHouse diagnostic logs. They do not add a TTL to
the configured Environment table or delete Platform event data. Operators that require a
longer diagnostic history should export logs to their monitoring system or
adapt the mounted configuration deliberately while retaining a bounded policy.

## Publish the HTTPS endpoint

Choose exactly one reverse-proxy option.

### Standalone Caddy

Use the included profile only when no other service owns ports 80 and 443. Caddy obtains and renews the TLS certificate automatically:

```bash
docker compose --profile standalone-caddy up -d
docker compose logs --tail=100 clickhouse caddy
```

The active configuration is [`proxy/Caddyfile.example`](proxy/Caddyfile.example).

### Existing Nginx

Adapt [`proxy/nginx.conf.example`](proxy/nginx.conf.example) to the hostname, certificate paths and local port. Validate the complete Nginx configuration before reloading it:

```bash
sudo nginx -t
sudo systemctl reload nginx
```

### Existing Apache HTTP Server

Adapt [`proxy/apache-vhost.conf.example`](proxy/apache-vhost.conf.example). It requires `mod_ssl`, `mod_proxy` and `mod_proxy_http`:

```bash
sudo apachectl configtest
sudo systemctl reload apache2
```

All supplied proxy examples accept only `POST`, preserve Basic Authentication, and forward requests to ClickHouse. Another proxy is supported if it preserves the `Authorization` header, query string and request body.

## Verify the public endpoint

The following probe asks for the writer password interactively and validates the real TLS certificate:

```bash
curl --fail --request POST \
  --user dda_platform_writer_production \
  --data-binary 'SELECT 1' \
  https://clickhouse.example.com
```

Do not use `--insecure` for this check.

## Connect Drag & Drop Analytics

Open the Platform project, select the environment, and configure its ClickHouse destination with these values:

| Drag & Drop Analytics field | Value |
| --- | --- |
| HTTPS endpoint | `https://clickhouse.example.com` |
| Database | `analytics` |
| Events table | value of `DDA_CLICKHOUSE_EVENTS_TABLE` |
| Writer username | value of `DDA_PLATFORM_WRITER_USER` |
| Writer password | `DDA_PLATFORM_WRITER_PASSWORD` from `.env` |
| Explorer username | value of `DDA_EXPLORER_READER_USER` |
| Explorer password | `DDA_EXPLORER_READER_PASSWORD` from `.env` |

Run **Test connection** after saving. Drag & Drop Analytics verifies reachability,
credentials, the ClickHouse version (25.8 or newer), all `dda_native_v4` columns, the
MergeTree deduplication contract and the separate Explorer reader. The
application also rejects a target
that is already assigned to another Environment.

Never enter the bootstrap admin account in Drag & Drop Analytics.

## Warehouse mirror

The warehouse mirror copies the events of an Environment as Parquet files into
your own bucket, so Amazon Athena or BigQuery can read them. ClickHouse writes
the files itself. Drag & Drop Analytics only starts the hourly export with the
writer and never sees the bucket key.

Create a key that may write objects under one folder of the bucket:

- Amazon S3 for Athena: an access key of an IAM user that may write objects
  under the folder.
- Google Cloud Storage for BigQuery: an HMAC key of a service account that may
  create and overwrite objects under the folder (`storage.objects.create` and
  `storage.objects.delete`). Each hour file is rewritten when late events
  arrive.

Add the values to the `.env` file of the Environment. Drag & Drop Analytics
shows the location and region under **Destinations → Warehouse mirror**:

```dotenv
DDA_MIRROR_LOCATION=s3://acme-analytics/dda-mirror
DDA_MIRROR_AWS_REGION=eu-central-1
DDA_MIRROR_ACCESS_KEY_ID=...
DDA_MIRROR_SECRET_ACCESS_KEY=...
```

For BigQuery use `gs://bucket/folder` and leave `DDA_MIRROR_AWS_REGION` empty.
Other S3-compatible storage takes the full `https://` URL of the folder. Then
run the provisioning command for that Environment:

```bash
./scripts/provision-environment.sh .env
```

It creates `<events table>_mirror` and `<events table>_mirror_test` with the
`S3` table engine and grants the writer `INSERT` on both. The writer cannot
read the key: ClickHouse shows it as `[HIDDEN]`. The writer cannot use the
`s3()` function or any other URL either. Files go to
`events/dt=YYYY-MM-DD/hour=HH/events.parquet` below the folder.

To change the bucket or rotate the key, update `.env` and run the command
again. It replaces both tables, which hold no data, and keeps the grants.
Then run **Test connection** on the mirror page.

## Database roles

| User | Intended use | Grants |
| --- | --- | --- |
| value of `CLICKHOUSE_ADMIN_USER` | bootstrap and maintenance | administrative; never store in Drag & Drop Analytics |
| value of `DDA_PLATFORM_WRITER_USER` | Platform delivery, identity map and session updates, warehouse mirror export and connection test | `INSERT` and contract-validation reads on one Environment table, its identity map and session table, plus `INSERT` on its two mirror tables when configured |
| value of `DDA_EXPLORER_READER_USER` | Explorer queries | `SELECT` on one Environment table, its identity map and session table only |

Writer and reader passwords must differ. Rotate credentials deliberately in ClickHouse
and Drag & Drop Analytics; changing `.env` alone does not modify users in an existing
data volume.

## Data contract

The table implements `dda_native_v4`. Its physical table and table-specific grants
are the Environment boundary, so event rows do not repeat internal Organization,
project, Environment, schema-record, or batch IDs. Rows contain the contract version,
stable technical event ID, receipt time, producer-selected event-schema version,
mapped core event fields, and the schema-allowlisted event in `event_json`.
Unknown fields are discarded by Drag & Drop Analytics before delivery.

`event_json` uses the ClickHouse `JSON` type. Each field is stored as its own
column, so reports by page, channel or custom dimension read only that field and
need no extra columns. The writer keeps text as text: its user settings turn off
date inference (`input_format_try_infer_dates = 0`,
`input_format_try_infer_datetimes = 0`), otherwise values such as order numbers
could be stored as dates. v4 needs ClickHouse 25.8 or newer. Tables created by
earlier kit releases (`dda_native_v3`, `event_json String`) keep working.

### Replace a previous Native table

A new table format requires a new Environment table. Provision it
with a new table name and dedicated users, point the DDA destination to it, test
writer and reader, and publish a schema mapping Device ID and optional User ID.
Rows from v1 or v2 tables cannot be copied: they do not contain the internal
profile references. Keep old tables separately
until their owner deliberately retires them. The historical v1-to-v2 migration
helper must be used only from its matching older kit release.

Device ID is a browser/app context (including short-lived contexts); User ID is
an optional external account ID. `profile_id` and `user_profile_id` are opaque
DDA-generated references. The reader resolves anonymous history through delivered
login evidence; an internal profile can exist without an external User ID.
Sessions can be supplied or calculated from event times in the Reader settings.

### Identity map

Each Environment table has a companion table `<events table>_identity_map`. It holds
one row per device or session reference with the accounts that logged in on it over
time. Drag & Drop Analytics rebuilds it from the delivered login evidence a few
minutes after new logins and completely once a day. Reports use it so that anonymous
events of a device belong to the account that last logged in on it before them. The
writer needs `INSERT, SELECT` and the reader `SELECT` on this table.

### Session table

v4 Environment tables also have `<events table>_sessions`. It holds one row per
session from inactivity and per inactivity timeout that reports use. Drag & Drop
Analytics fills it after each delivery and rebuilds a timeout the first time a
report reads it. Until then, reports calculate sessions per query. The writer
needs `INSERT, SELECT` and the reader `SELECT` on this table. No `ALTER` or
`DELETE` is needed: removed sessions are overwritten with `is_deleted = 1`.

To add the map to an existing v3 or v4 Environment, run the provisioning command for that
Environment again. It only creates what is missing and adds the grants:

```bash
./scripts/provision-environment.sh .env
```

Then test the writer and reader connections again in Drag & Drop Analytics. Until
both tests pass with the map, reports keep the previous identity resolution.

The bootstrap is idempotent for a new volume, but it is not a schema migration system. Future contract changes will be published as repository releases with explicit upgrade notes. Pin production deployments to a reviewed tag or commit instead of following the default branch automatically.

## Operations and responsibility

Before production use, define and test:

- storage sizing and monitoring
- retention or ClickHouse TTL rules
- encrypted backups and restore drills
- ClickHouse and container-image upgrades
- firewall policy and credential rotation
- deletion procedures for privacy and retention requests

The supplied system-log limits are operational defaults for the ClickHouse
service itself. Product-event retention for each Environment table remains an
explicit operator decision and is not configured by this kit.

Drag & Drop Analytics can validate the destination contract and report delivery
failures. It cannot manage the customer's server, DNS, backups, retention or network
policy.

## Upgrade ClickHouse

The kit pins a ClickHouse LTS release (`YY.3` or `YY.8`) in `compose.yaml`.
Upgrades between consecutive LTS releases, for example 26.3 to 26.8, happen in
place: the server converts its metadata on first start, and the data volume is
kept.

1. Take and verify a backup of the `clickhouse_data` volume.
2. Update the repository to the reviewed tag or commit with the new image.
3. Pull and restart ClickHouse:

   ```bash
   docker compose pull clickhouse
   docker compose up -d clickhouse
   docker compose logs --tail=100 clickhouse
   ```

4. Use **Test connection** in Drag & Drop Analytics to confirm that the writer
   and Explorer users still work.

A downgrade after the new version has started is not supported. Restore the
backup instead.

## Validation

Validate scripts and the resolved Compose configuration without starting services:

```bash
./scripts/validate.sh
```

Run an isolated local integration test that starts a temporary ClickHouse project, bootstraps the schema, inserts through the writer and reads through the Explorer user. It also exports through the mirror tables into a temporary S3-compatible store and checks that the writer cannot see the key:

```bash
./scripts/smoke-test.sh
```

The smoke-test project and its temporary volumes are removed automatically.

## License

Licensed under the Apache License, Version 2.0. See [`LICENSE`](LICENSE).
