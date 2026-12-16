#!/bin/sh
# Applies scripts/garage-buckets.json (mounted at /buckets.json) to Garage
# through its admin API. Every step reads the current state first, so this
# runs on every `docker compose up`, like postgres-init.
#
# For each entry: create the bucket, import the app's key from
# <keyEnv>_ACCESS_KEY_ID and <keyEnv>_SECRET_ACCESS_KEY, give the key read
# and write access to the bucket, then set the size quota and the lifecycle
# rules. Removing an entry does not delete its bucket or its key.
set -eu

API="http://garage:3903/v2"

# api METHOD ENDPOINT [JSON_BODY]: prints the response, fails on HTTP errors.
api() {
  if [ $# -ge 3 ]; then
    curl -fsS -X "$1" -H "Authorization: Bearer ${GARAGE_ADMIN_TOKEN}" \
      -H 'Content-Type: application/json' --data "$3" "${API}/$2"
  else
    curl -fsS -X "$1" -H "Authorization: Bearer ${GARAGE_ADMIN_TOKEN}" "${API}/$2"
  fi
}

# Garage disables its admin API without a token, so every call would get 403.
require_admin_token() {
  if [ -z "${GARAGE_ADMIN_TOKEN:-}" ]; then
    echo "GARAGE_ADMIN_TOKEN must be set" >&2
    exit 1
  fi
}

# Waits up to 60 s for the admin API to answer.
wait_for_garage() {
  attempt=0
  until api GET GetClusterStatus >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ]; then
      echo "garage admin API not reachable after 60 s" >&2
      exit 1
    fi
    sleep 2
  done
}

# A new node has no role, and a node without a role stores nothing. Gives the
# only node a role on the first run and does nothing on later runs.
assign_node_role() {
  status=$(api GET GetClusterStatus)
  if [ "$(printf '%s' "$status" | jq '.layoutVersion')" -ne 0 ]; then
    return
  fi
  node=$(printf '%s' "$status" | jq -r '.nodes[0].id')
  # Garage spreads data over nodes by capacity. It is not a size limit, and
  # with one node any value works; the bucket quotas limit the size.
  api POST UpdateClusterLayout "$(jq -n --arg id "$node" \
    '{roles: [{id: $id, zone: "dc1", capacity: 100000000000, tags: []}]}')" >/dev/null
  api POST ApplyClusterLayout '{"version": 1}' >/dev/null
  echo "layout: node ${node} has a role"
}

# read_app_key BUCKET KEY_ENV: sets key_id and key_secret from
# <KEY_ENV>_ACCESS_KEY_ID and <KEY_ENV>_SECRET_ACCESS_KEY.
read_app_key() {
  name=$1 key_env=$2
  case "$key_env" in
    '' | *[!A-Z0-9_]*) echo "${name}: keyEnv '${key_env}' is not an env var prefix" >&2; exit 1 ;;
  esac
  eval "key_id=\${${key_env}_ACCESS_KEY_ID:-}"
  eval "key_secret=\${${key_env}_SECRET_ACCESS_KEY:-}"
  if [ -z "$key_id" ] || [ -z "$key_secret" ]; then
    echo "${name}: ${key_env}_ACCESS_KEY_ID and ${key_env}_SECRET_ACCESS_KEY must be set" >&2
    exit 1
  fi
}

# ensure_bucket NAME: sets bucket_id, and creates the bucket first if it is missing.
ensure_bucket() {
  name=$1
  buckets=$(api GET ListBuckets)
  bucket_id=$(printf '%s' "$buckets" | jq -r --arg n "$name" '.[] | select(.globalAliases | index($n)) | .id')
  if [ -n "$bucket_id" ]; then
    return
  fi
  created=$(api POST CreateBucket "$(jq -n --arg n "$name" '{globalAlias: $n}')")
  bucket_id=$(printf '%s' "$created" | jq -r '.id')
  echo "${name}: bucket created"
}

# ensure_key BUCKET KEY_ENV KEY_ID KEY_SECRET: imports the key if Garage does
# not know it. Garage cannot change the secret of a key, so another secret in
# .env means the key was rotated, and the old key must go first.
ensure_key() {
  name=$1 key_env=$2 key_id=$3 key_secret=$4
  keys=$(api GET ListKeys)
  if ! printf '%s' "$keys" | jq -e --arg id "$key_id" 'any(.[]; .id == $id)' >/dev/null; then
    api POST ImportKey "$(jq -n --arg id "$key_id" --arg secret "$key_secret" --arg n "$key_env" \
      '{accessKeyId: $id, secretAccessKey: $secret, name: $n}')" >/dev/null
    echo "${name}: key ${key_id} imported"
    return
  fi
  key_info=$(api GET "GetKeyInfo?id=${key_id}&showSecretKey=true")
  if [ "$(printf '%s' "$key_info" | jq -r '.secretAccessKey')" != "$key_secret" ]; then
    echo "${name}: key ${key_id} exists with another secret; delete it with" \
      "'docker exec garage /garage key delete --yes ${key_id}' and run garage-init again" >&2
    exit 1
  fi
}

# allow_key BUCKET_ID KEY_ID: gives the key read and write access to the bucket.
allow_key() {
  api POST AllowBucketKey "$(jq -n --arg b "$1" --arg k "$2" \
    '{bucketId: $b, accessKeyId: $k, permissions: {read: true, write: true}}')" >/dev/null
}

# set_bucket_limits BUCKET_ID ENTRY: sets the quota and replaces the lifecycle
# rules. Unfinished multipart uploads always go after a day; files go after
# expireDays, if set.
set_bucket_limits() {
  api POST "UpdateBucket?id=$1" "$(printf '%s' "$2" | jq '{
    quotas: {maxSize: (if .maxSizeGiB then .maxSizeGiB * 1073741824 else null end), maxObjects: null},
    lifecycleRules: (
      [{ID: "abort-incomplete-uploads", Status: "Enabled", Filter: {Prefix: ""},
        AbortIncompleteMultipartUpload: {DaysAfterInitiation: 1}}]
      + (if .expireDays then [{ID: "expire", Status: "Enabled", Filter: {Prefix: ""},
        Expiration: {Days: .expireDays}}] else [] end))
  }')" >/dev/null
}

# describe_limits ENTRY: prints the quota and the expiry of an entry.
describe_limits() {
  printf '%s' "$1" | jq -r '
    (if .maxSizeGiB then "quota \(.maxSizeGiB) GiB" else "no quota" end) + ", "
    + (if .expireDays then "files expire after \(.expireDays) days" else "files do not expire" end)'
}

# apply_bucket_entry ENTRY: applies one entry of buckets.json.
apply_bucket_entry() {
  entry=$1
  bucket=$(printf '%s' "$entry" | jq -r '.bucket')
  app_key_env=$(printf '%s' "$entry" | jq -r '.keyEnv')

  read_app_key "$bucket" "$app_key_env"
  ensure_bucket "$bucket"
  ensure_key "$bucket" "$app_key_env" "$key_id" "$key_secret"
  allow_key "$bucket_id" "$key_id"
  set_bucket_limits "$bucket_id" "$entry"
  echo "${bucket}: read/write for ${key_id}, $(describe_limits "$entry")"
}

require_admin_token
wait_for_garage
assign_node_role
jq -c '.[]' /buckets.json | while read -r entry; do
  apply_bucket_entry "$entry"
done
