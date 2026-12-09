#!/usr/bin/env bash
# Opt-in integration: compiled Lun, real Liaison/HMAC and SCRAM PostgreSQL.
# The only upstreams are disposable local Vault and object-storage peers.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
. "$root/scripts/common.sh"
shell_cli_init runtime
shell_checkout_options liaison "$@"
shell_checkout_setting liaison LUN_LIAISON_DIR ''
if [[ "$shell_help" == 1 ]]; then
  shell_checkout_help 'bash test/runtime.sh' liaison 'Lun broker and PostgreSQL integration tests' \
    'bash test/runtime.sh --liaison ../liaison'
  printf '\nBuild Liaison first (lake build liaison in its checkout), then put initdb, pg_ctl and psql on PATH.\n'
  printf 'Also requires Lean/Lake, jq, curl and OpenSSL. LUN_E2E_TMPDIR or TMPDIR: %s.\n' "$(shell_temp_root)"
  exit 0
fi
shell_resolve_checkout liaison
liaison="$checkout"
broker="$liaison/.lake/build/bin/liaison"
[[ -x "$broker" ]] || shell_die "Missing $broker; run lake build liaison in $liaison."
for command in initdb pg_ctl psql; do
  command -v "$command" >/dev/null || shell_die "Missing $command; add PostgreSQL's binaries to PATH."
done
shell_heading "Lun broker and PostgreSQL integration tests · $liaison"
(cd "$root" && lake build --wfail lun lun-test-peer lun-test-warrant >/dev/null)
bin="$root/.lake/build/bin"
work="$(mktemp -d "${LUN_E2E_TMPDIR:-${TMPDIR:-/tmp}}/lun-runtime.XXXXXX")"
work="$(cd "$work" && pwd -P)"
cleanup() {
  kill ${broker_pid:+"$broker_pid"} ${vault_pid:+"$vault_pid"} ${object_pid:+"$object_pid"} 2>/dev/null || true
  if [[ -n "${pg_started:-}" ]]; then pg_ctl -D "$work/pg" -m immediate -w stop >&2; fi
  echo "Runtime fixture artifacts: $work"
}
trap cleanup EXIT
fail() { echo "$*" >&2; exit 1; }
health() {
  for _ in $(seq 50); do
    if curl -sf --max-time 1 "http://127.0.0.1:$1/_health" >/dev/null; then return; fi
    sleep 0.2
  done
  fail "Service on port $1 did not start; see $work"
}

vault_port="$("$bin/lun-test-peer" port)"
mkdir "$work/vault"
"$bin/lun-test-peer" vault "$vault_port" "$work/vault" >"$work/vault.log" 2>&1 &
vault_pid=$!
health "$vault_port"
object_port="$("$bin/lun-test-peer" port)"
"$bin/lun-test-peer" storage "$object_port" "$work/storage.calls" >"$work/storage.log" 2>&1 &
object_pid=$!
health "$object_port"
pg_port="$("$bin/lun-test-peer" port)"
initdb -D "$work/pg" -A trust --no-locale -U fixture >/dev/null
printf 'host all compute_owner 127.0.0.1/32 scram-sha-256\n' >"$work/scram.conf"
cat "$work/pg/pg_hba.conf" >>"$work/scram.conf"
mv "$work/scram.conf" "$work/pg/pg_hba.conf"
pg_ctl -D "$work/pg" -l "$work/pg.log" -o "-h 127.0.0.1 -p $pg_port -c unix_socket_directories=" -w start >/dev/null
pg_started=1
db="postgresql://fixture@127.0.0.1:$pg_port/postgres"
sql() { psql "$db" -X -v ON_ERROR_STOP=1 -At "$@"; }
org=44656b1d-79c4-42ca-baad-1eb80a38bae4
run=6c88791f-c939-4162-8258-0cfdb4be48da
user=fixture-user
graph=fixture-graph
password="$(openssl rand -hex 24)"
sql -q <<SQL
SET password_encryption = 'scram-sha-256';
CREATE ROLE compute_owner LOGIN PASSWORD '$password';
CREATE SCHEMA AUTHORIZATION compute_owner;
CREATE TABLE compute_owner.notes (value text);
ALTER TABLE compute_owner.notes OWNER TO compute_owner;
CREATE SCHEMA other_user;
CREATE TABLE other_user.notes (value text);
INSERT INTO other_user.notes VALUES ('private');
CREATE TABLE credit_holds (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), org_id uuid, run_id uuid, amount bigint, state text, expires_at timestamptz);
CREATE TABLE credit_ledger (id uuid DEFAULT gen_random_uuid(), org_id uuid, run_id uuid, delta bigint, reason text);
INSERT INTO credit_ledger (org_id,run_id,delta,reason) VALUES ('$org','$run',10000,'fixture');
SQL
sql -q -f "$liaison/sql/0001_audit_log.sql"
[[ "$(sql -c "select rolpassword like 'SCRAM-SHA-256%' from pg_authid where rolname='compute_owner'")" == t ]]
if psql "postgresql://compute_owner:$password@127.0.0.1:$pg_port/postgres" -X \
  -c 'select * from other_user.notes' >"$work/foreign-query.log" 2>&1; then
  fail "SCRAM role unexpectedly had foreign schema access"
fi
grep -q 'permission denied' "$work/foreign-query.log"

export LIAISON_ROOT_KEY="$(openssl rand -hex 32)"
unset SECRETS_USERNAME SECRETS_PASSWORD
export SECRETS_HOST=127.0.0.1 SECRETS_PORT="$vault_port" SECRETS_INSECURE=1 SECRETS_TOKEN=fixture-vault
broker_port="$("$bin/lun-test-peer" port)"
LIAISON_PORT="$broker_port" DATABASE_URL="$db" "$broker" >"$work/broker.log" 2>&1 &
broker_pid=$!
health "$broker_port"
export LUN_LIAISON_URL="http://127.0.0.1:$broker_port" LUN_WORKDIR="$work/lun" \
  LUN_LIAISON_SDK_PATH="$root/.lake/packages/liaison"

put_vault() {
  local file="$work/vault/$1.json"
  mkdir -p "$(dirname "$file")"
  cat >"$file"
}
grant() {
  local provider="$1" connection="$2" operation="$3" prefix="$4" account cap token id
  account="$user/$connection"
  id="${provider}-${operation//./-}"
  cap="$(jq -nc --arg provider "$provider" --arg connection "$connection" \
    --arg operation "$operation" --argjson root "$prefix" '{
      provider:$provider,connection:$connection,scopes:[{operation:$operation,root:$root,descendants:true}],
      maxRequestBytes:1048576,maxResponseBytes:16777216}')"
  token="$("$bin/lun-test-warrant" "$id" "$org" "$run" "$provider" "$connection" "$operation" "$(( $(date +%s) + 1800 ))")"
  jq 'del(.provider,.connection)' <<<"$cap" | put_vault "connector-policy/$org/$provider/$connection"
  jq 'del(.provider,.connection)' <<<"$cap" | put_vault "thirdparty/$provider/$account/permissions"
  jq -nc --arg account "$account" --argjson cap "$cap" '{account:$account,cell:$cap,warrant:$cap}' |
    put_vault "connector-authority/$org/$run/$id"
  jq -nc --arg account "$account" --argjson cap "$cap" --argjson token "$token" --arg op "$operation" '
    $cap | {provider,connection,account:$account,organization:$cap,connectionPermissions:$cap,cell:$cap,
      warrantPermissions:$cap,warrants:[{operation:$op,warrant:$token,cost:0}]}'
}
compute="$(grant postgres compute rows.select '["compute_owner"]')"
secret="$(grant vault "$graph" secrets.read '[]')"
storage="$(grant s3 connection objects.read '["reports"]')"
jq -nc --arg host "127.0.0.1:$pg_port" --arg pass "$password" \
  '{kind:"postgres",base_url:$host,database:"postgres",schema:"compute_owner",token:$pass}' |
  put_vault "compute/$org/$user"
printf '{"kind":"secret","value":"graph-value"}\n' | put_vault "graph/$org/$graph/token"
jq -nc --arg url "http://127.0.0.1:$object_port/bucket" \
  '{kind:"s3",base_url:$url,region:"us-east-1",access_key_id:"fixture-key",secret_access_key:"fixture-secret"}' |
  put_vault "thirdparty/s3/$user/connection"
sql -q -c "insert into compute_owner.notes values ('local fixture')"

project="$work/project"
mkdir "$project"
cp "$root/lean-toolchain" "$project/"
sed "s/TEST_POSTGRES_PORT/$pg_port/g" "$here/runtime_fixture.lean" >"$project/RuntimeFixture.lean"
{
  printf 'name = "runtime_fixture"\n[[require]]\nname = "linen"\npath = %s\n' \
    "$(jq -n --arg directory "$root/.lake/packages/linen" '$directory')"
  printf '[[lean_lib]]\nname = "RuntimeFixture"\n'
} >"$project/lakefile.toml"
(cd "$project" && lake update)
rpc() {
  jq -nc --arg path "$1" --argjson body "$2" '{method:"POST",path:$path,body:$body}' |
    "$bin/lun" cli
}
spec="$(jq -nc --arg dir "$project" '{
  source:{directory:$dir},
  functions:[
    ["rows","PostgreSQL.PostgreSQL RuntimeFixture.compute","Nat"],
    ["foreign","PostgreSQL.PostgreSQL RuntimeFixture.compute","Nat"],
    ["readSecret","SecretStore.SecretStore RuntimeFixture.secrets","String"],
    ["getObject","ObjectStore.ObjectStore RuntimeFixture.objects","String"],
    ["relay","Connector.Connector RuntimeFixture.connector","Lean.Json"]
  ] | map({name:.[0],module:"RuntimeFixture",function:("RuntimeFixture." + .[0]),
    signature:("Eff [Control.Monad.Effect." + .[1] + "] " + .[2])})
}')"
build_reply="$(rpc /v0/builds "$spec")"
build="$(jq -er '.body | select(.state == "ready").id' <<<"$build_reply")"
call() {
  local name="$1" effect="$2" grant_value="$3" predicate="$4" reply
  reply="$(rpc "/v0/builds/$build/functions/$name" "$(jq -nc --arg name "$name" --arg effect "$effect" \
    --arg org "$org" --arg user "$user" --arg graph "$graph" --argjson grant "$grant_value" '{
      policy:{effects:[$effect],domains:[]},binding:{org_id:$org,user_id:$user,graph_id:$graph},
      connectors:{($name):[$grant]}}')")"
  jq -e ".status == 200 and (.body | $predicate)" >/dev/null <<<"$reply" ||
    fail "$name: $reply"
}
call rows PostgreSQL "$compute" '.output == 1'
call foreign PostgreSQL "$compute" '.error | contains("query leaves")'
compute_policy="$work/vault/connector-policy/$org/postgres/compute.json"
cp "$compute_policy" "$work/compute-policy.original"
jq '.scopes = []' "$work/compute-policy.original" >"$compute_policy"
call rows PostgreSQL "$compute" '.error | contains("live stored authority")'
mv "$work/compute-policy.original" "$compute_policy"
call readSecret SecretStore "$secret" '.output == "graph-value"'
call getObject ObjectStore "$(jq '.bucket = "bucket"' <<<"$storage")" '.output == "{\"native\":true}"'
call relay Connector "$storage" '.output.status == 200 and .output.body.native == true'
before="$(wc -l <"$work/storage.calls")"
call relay Connector "$(jq '.warrants[0].warrant.tag = ("0" * 64)' <<<"$storage")" \
  '.error | contains("credential broker denied")'
[[ "$(wc -l <"$work/storage.calls")" == "$before" ]]
[[ "$(sql -c "select count(*) from credit_holds where state='held'")" == 0 ]]
echo "ok - real SCRAM queries, live policy denial, graph-vault reads and broker HMAC"
