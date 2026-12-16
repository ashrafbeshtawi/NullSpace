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

# Garage disables its admin API without a token, so every call would get 403.
if [ -z "${GARAGE_ADMIN_TOKEN:-}" ]; then
  echo "GARAGE_ADMIN_TOKEN must be set" >&2
  exit 1
fi

# api METHOD ENDPOINT [JSON_BODY]: prints the response, fails on HTTP errors.
api() {
  if [ $# -ge 3 ]; then
    curl -fsS -X "$1" -H "Authorization: Bearer ${GARAGE_ADMIN_TOKEN}" \
      -H 'Content-Type: application/json' --data "$3" "${API}/$2"
  else
    curl -fsS -X "$1" -H "Authorization: Bearer ${GARAGE_ADMIN_TOKEN}" "${API}/$2"
  fi
}

attempt=0
until status=$(api GET GetClusterStatus 2>/dev/null); do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 30 ]; then
    echo "garage admin API not reachable after 60 s" >&2
    exit 1
  fi
  sleep 2
done

# A new node has no role, and a node without a role stores nothing.
if [ "$(printf '%s' "$status" | jq '.layoutVersion')" -eq 0 ]; then
  node=$(printf '%s' "$status" | jq -r '.nodes[0].id')
  # Garage spreads data over nodes by capacity. It is not a size limit, and
  # with one node any value works; the bucket quotas limit the size.
  api POST UpdateClusterLayout "$(jq -n --arg id "$node" \
    '{roles: [{id: $id, zone: "dc1", capacity: 100000000000, tags: []}]}')" >/dev/null
  api POST ApplyClusterLayout '{"version": 1}' >/dev/null
  echo "layout: node ${node} has a role"
fi

buckets=$(api GET ListBuckets)
keys=$(api GET ListKeys)

jq -c '.[]' /buckets.json | while read -r entry; do
  name=$(printf '%s' "$entry" | jq -r '.bucket')
  key_env=$(printf '%s' "$entry" | jq -r '.keyEnv')
  case "$key_env" in
    '' | *[!A-Z0-9_]*) echo "${name}: keyEnv '${key_env}' is not an env var prefix" >&2; exit 1 ;;
  esac
  eval "key_id=\${${key_env}_ACCESS_KEY_ID:-}"
  eval "key_secret=\${${key_env}_SECRET_ACCESS_KEY:-}"
  if [ -z "$key_id" ] || [ -z "$key_secret" ]; then
    echo "${name}: ${key_env}_ACCESS_KEY_ID and ${key_env}_SECRET_ACCESS_KEY must be set" >&2
    exit 1
  fi

  bucket_id=$(printf '%s' "$buckets" | jq -r --arg n "$name" '.[] | select(.globalAliases | index($n)) | .id')
  if [ -z "$bucket_id" ]; then
    created=$(api POST CreateBucket "$(jq -n --arg n "$name" '{globalAlias: $n}')")
    bucket_id=$(printf '%s' "$created" | jq -r '.id')
    echo "${name}: bucket created"
  fi

  if printf '%s' "$keys" | jq -e --arg id "$key_id" 'any(.[]; .id == $id)' >/dev/null; then
    # Garage cannot change the secret of a key. Another secret in .env means
    # the key was rotated, and the old key must go first.
    key_info=$(api GET "GetKeyInfo?id=${key_id}&showSecretKey=true")
    if [ "$(printf '%s' "$key_info" | jq -r '.secretAccessKey')" != "$key_secret" ]; then
      echo "${name}: key ${key_id} exists with another secret; delete it with" \
        "'docker exec garage /garage key delete --yes ${key_id}' and run garage-init again" >&2
      exit 1
    fi
  else
    api POST ImportKey "$(jq -n --arg id "$key_id" --arg secret "$key_secret" --arg n "$key_env" \
      '{accessKeyId: $id, secretAccessKey: $secret, name: $n}')" >/dev/null
    keys=$(api GET ListKeys)
    echo "${name}: key ${key_id} imported"
  fi

  api POST AllowBucketKey "$(jq -n --arg b "$bucket_id" --arg k "$key_id" \
    '{bucketId: $b, accessKeyId: $k, permissions: {read: true, write: true}}')" >/dev/null

  # Lifecycle rules replace the bucket's current rules. Unfinished multipart
  # uploads always go after a day; files go after expireDays, if set.
  api POST "UpdateBucket?id=${bucket_id}" "$(printf '%s' "$entry" | jq '{
    quotas: {maxSize: (if .maxSizeGiB then .maxSizeGiB * 1073741824 else null end), maxObjects: null},
    lifecycleRules: (
      [{ID: "abort-incomplete-uploads", Status: "Enabled", Filter: {Prefix: ""},
        AbortIncompleteMultipartUpload: {DaysAfterInitiation: 1}}]
      + (if .expireDays then [{ID: "expire", Status: "Enabled", Filter: {Prefix: ""},
        Expiration: {Days: .expireDays}}] else [] end))
  }')" >/dev/null

  echo "${name}: read/write for ${key_id}, $(printf '%s' "$entry" | jq -r '
    (if .maxSizeGiB then "quota \(.maxSizeGiB) GiB" else "no quota" end) + ", "
    + (if .expireDays then "files expire after \(.expireDays) days" else "files do not expire" end)')"
done
