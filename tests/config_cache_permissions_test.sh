#!/usr/bin/env bash
#
# Production deploy must not leave Laravel's cached configuration readable by
# other accounts on the host. The release pipeline turns bootstrap caching on,
# and the deploy script locks .env to mode 0640 for the web group. The same
# secrets are written again by artisan into bootstrap/cache. These tests run
# that deploy and check the files a local account outside the web group can read.
#
# They fail while those cache files stay world-readable. Run:
#   bash tests/config_cache_permissions_test.sh
#
# Requires php, composer, sudo, and a writable /tmp. The harness installs a
# Laravel 12 application (the version named in the README) because this
# repository ships the deploy script, not an application.

set -euo pipefail

readonly REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly DEPLOY_SCRIPT="${REPO_ROOT}/scripts/deploy-laravel.sh"
readonly WEB_GROUP="${LARAVEL_WEB_GROUP:-www-data}"
readonly ENV_FILE_MODE=640
readonly DEPLOY_UMASK=0022
readonly APP_NAME="permtest"
readonly AGENT_USER="deployagent"
readonly OUTSIDE_AGENT_USER="nodeploy"
readonly LOCAL_READER_USER="localreader"
readonly WEB_READER_USER="webreader"

FAILURES=0
SECRET_FILE=""
SECRET_VALUES_FILE=""
WORK_ROOT=""

fail_check() {
  echo "FAIL: $1" >&2
  FAILURES=$((FAILURES + 1))
}

pass_check() {
  echo "PASS: $1"
}

require_command() {
  local command_name="$1"
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "Missing required command: ${command_name}" >&2
    exit 1
  fi
}

ensure_user() {
  local user_name="$1"
  if ! id "$user_name" >/dev/null 2>&1; then
    sudo useradd --create-home --shell /bin/bash "$user_name"
  fi
}

ensure_accounts() {
  if ! getent group "$WEB_GROUP" >/dev/null; then
    sudo groupadd "$WEB_GROUP"
  fi

  ensure_user "$AGENT_USER"
  ensure_user "$OUTSIDE_AGENT_USER"
  ensure_user "$LOCAL_READER_USER"
  ensure_user "$WEB_READER_USER"

  sudo usermod -aG "$WEB_GROUP" "$AGENT_USER"
  sudo usermod -aG "$WEB_GROUP" "$WEB_READER_USER"
  sudo gpasswd -d "$OUTSIDE_AGENT_USER" "$WEB_GROUP" >/dev/null 2>&1 || true
  sudo gpasswd -d "$LOCAL_READER_USER" "$WEB_GROUP" >/dev/null 2>&1 || true

  if id -nG "$OUTSIDE_AGENT_USER" | tr ' ' '\n' | grep -qx "$WEB_GROUP"; then
    echo "${OUTSIDE_AGENT_USER} is still in ${WEB_GROUP}" >&2
    exit 1
  fi
  if id -nG "$LOCAL_READER_USER" | tr ' ' '\n' | grep -qx "$WEB_GROUP"; then
    echo "${LOCAL_READER_USER} is still in ${WEB_GROUP}" >&2
    exit 1
  fi
}

write_secret_file() {
  local app_key db_password redis_password azure_secret jwt_secret

  app_key="placeholder-app-key-$(openssl rand -hex 16)"
  db_password="placeholder-db-password-$(openssl rand -hex 16)"
  redis_password="placeholder-redis-password-$(openssl rand -hex 16)"
  azure_secret="placeholder-azure-secret-$(openssl rand -hex 16)"
  jwt_secret="placeholder-jwt-secret-$(openssl rand -hex 16)"

  SECRET_FILE="$(mktemp)"
  SECRET_VALUES_FILE="$(mktemp)"
  chmod 0600 "$SECRET_FILE" "$SECRET_VALUES_FILE"
  # Placeholders only. The deploy copies this file into the app as .env.
  cat >"$SECRET_FILE" <<EOF
APP_NAME=Laravel
APP_ENV=production
APP_KEY=${app_key}
APP_DEBUG=false
APP_URL=http://localhost
LOG_CHANNEL=stack
DB_CONNECTION=sqlite
DB_PASSWORD=${db_password}
CACHE_STORE=file
SESSION_DRIVER=file
QUEUE_CONNECTION=sync
REDIS_PASSWORD=${redis_password}
AZURE_CLIENT_SECRET=${azure_secret}
JWT_SECRET=${jwt_secret}
EOF
  printf '%s\n' "$app_key" "$db_password" "$redis_password" "$azure_secret" "$jwt_secret" \
    >"$SECRET_VALUES_FILE"
}

prepare_application() {
  local application_dir="$1"

  composer create-project --no-interaction --prefer-dist "laravel/laravel:^12.0" "$application_dir"

  cat >"${application_dir}/routes/web.php" <<'EOF'
<?php

use Illuminate\Support\Facades\Route;

Route::view('/', 'welcome');
EOF

  # Same env() loading as config/app.php and config/database.php. The release
  # notes these library values as secrets that are filled into .env.
  cat >"${application_dir}/config/azure.php" <<'EOF'
<?php

return [
    'client_secret' => env('AZURE_CLIENT_SECRET'),
];
EOF

  cat >"${application_dir}/config/jwt.php" <<'EOF'
<?php

return [
    'secret' => env('JWT_SECRET'),
];
EOF

  rm -f "${application_dir}/.env"
  composer install --no-interaction --prefer-dist --optimize-autoloader --no-dev \
    --working-dir="$application_dir"
}

pack_archive() {
  local application_dir="$1"
  local archive_path="$2"

  tar -czf "$archive_path" -C "$application_dir" .
  chmod 0644 "$archive_path"
}

prepare_tree() {
  local tree_root="$1"
  local owner="$2"

  mkdir -p \
    "${tree_root}/nonpub" \
    "${tree_root}/html" \
    "${tree_root}/tmp" \
    "${tree_root}/backups" \
    "${tree_root}/input"
  # Parent directories match the documented non-public layout: mode 0755,
  # so a local account can traverse them. The deploy user owns the tree.
  chmod 0755 "$tree_root" "${tree_root}/nonpub" "${tree_root}/html" \
    "${tree_root}/tmp" "${tree_root}/backups" "${tree_root}/input"
  sudo chown -R "${owner}:${WEB_GROUP}" "$tree_root"
}

run_deploy() {
  local agent_user="$1"
  local tree_root="$2"
  local archive_path="$3"
  local cache_routes="$4"
  local log_path="$5"
  local status

  set +e
  sudo -u "$agent_user" env "LARAVEL_WEB_GROUP=${WEB_GROUP}" \
    bash -c 'umask "$1"; shift; exec "$0" "$@"' \
    "$DEPLOY_SCRIPT" \
    "$DEPLOY_UMASK" \
    "$APP_NAME" \
    "${tree_root}/nonpub/${APP_NAME}" \
    "${tree_root}/html/${APP_NAME}" \
    "${tree_root}/tmp" \
    "${tree_root}/backups" \
    "$archive_path" \
    "${tree_root}/input/.env" \
    "${tree_root}/input/index.php" \
    "$cache_routes" \
    "false" \
    "true" \
    >"$log_path" 2>&1
  status=$?
  set -e
  echo "$status"
}

install_inputs() {
  local tree_root="$1"
  local application_dir="$2"

  sudo cp "$SECRET_FILE" "${tree_root}/input/.env"
  sudo cp "${application_dir}/public/index.php" "${tree_root}/input/index.php"
  sudo chown "${AGENT_USER}:${WEB_GROUP}" "${tree_root}/input/.env" "${tree_root}/input/index.php"
  sudo chmod 0644 "${tree_root}/input/.env" "${tree_root}/input/index.php"
}

file_mode() {
  sudo stat -c '%a' "$1"
}

file_group() {
  sudo stat -c '%G' "$1"
}

local_reader_can_read() {
  local path="$1"
  local stolen

  stolen="$(mktemp)"
  if sudo -u "$LOCAL_READER_USER" cat "$path" >"$stolen" 2>/dev/null; then
    if [[ -s "$stolen" ]]; then
      rm -f "$stolen"
      return 0
    fi
  fi
  rm -f "$stolen"
  return 1
}

file_contains_secret() {
  local path="$1"
  sudo grep -q -F -f "$SECRET_VALUES_FILE" "$path"
}

assert_secret_file_unreadable() {
  local path="$1"
  local label="$2"

  if [[ ! -f "$path" ]]; then
    fail_check "${label}: missing ${path}"
    return
  fi

  if local_reader_can_read "$path"; then
    fail_check "${label}: ${LOCAL_READER_USER} read $(file_mode "$path") $(file_group "$path") ${path}"
    return
  fi

  pass_check "${label}: ${LOCAL_READER_USER} cannot read ${path}"
}

assert_cached_php_matches_env_lock() {
  local app_root="$1"
  local label="$2"
  local cached_file
  local found=0

  while IFS= read -r cached_file; do
    [[ -n "$cached_file" ]] || continue
    found=1
    if [[ "$(file_mode "$cached_file")" != "$ENV_FILE_MODE" ]] \
      || [[ "$(file_group "$cached_file")" != "$WEB_GROUP" ]]; then
      fail_check "${label}: ${cached_file} is mode $(file_mode "$cached_file") group $(file_group "$cached_file"), expected ${ENV_FILE_MODE} ${WEB_GROUP}"
    else
      pass_check "${label}: $(basename "$cached_file") is mode ${ENV_FILE_MODE} group ${WEB_GROUP}"
    fi
    assert_secret_file_unreadable "$cached_file" "$label"
  done < <(sudo find "${app_root}/bootstrap/cache" -maxdepth 1 -type f -name '*.php' -print 2>/dev/null || true)

  if [[ "$found" -eq 0 ]]; then
    fail_check "${label}: no PHP files were written under ${app_root}/bootstrap/cache"
  fi
}

assert_web_reader_can_read() {
  local path="$1"
  local label="$2"

  if sudo -u "$WEB_READER_USER" test -r "$path"; then
    pass_check "${label}: ${WEB_GROUP} can read ${path}"
    return
  fi

  fail_check "${label}: ${WEB_GROUP} cannot read ${path}"
}

assert_config_cache_holds_secrets() {
  local config_cache="$1"
  local label="$2"
  local secret_name
  local secret_value

  if [[ ! -f "$config_cache" ]]; then
    fail_check "${label}: config cache was not written"
    return
  fi

  while IFS='=' read -r secret_name secret_value; do
    case "$secret_name" in
      APP_KEY|DB_PASSWORD|REDIS_PASSWORD|AZURE_CLIENT_SECRET|JWT_SECRET)
        if ! sudo grep -q -F -- "$secret_value" "$config_cache"; then
          fail_check "${label}: config cache does not contain ${secret_name}"
        else
          pass_check "${label}: config cache contains ${secret_name}"
        fi
        ;;
    esac
  done <"$SECRET_FILE"
}

assert_no_world_readable_secret() {
  local search_root="$1"
  local label="$2"
  local path
  local leaked=0

  if [[ ! -d "$search_root" ]]; then
    pass_check "${label}: no deploy tree at ${search_root}"
    return
  fi

  # The staged input .env is the deploy script's source file, created by this
  # harness. The pipeline deletes that rendered copy after the script returns.
  while IFS= read -r -d '' path; do
    if file_contains_secret "$path" && local_reader_can_read "$path"; then
      fail_check "${label}: ${LOCAL_READER_USER} read secret material from mode $(file_mode "$path") ${path}"
      leaked=1
    fi
  done < <(sudo find "$search_root" -path '*/input' -prune -o -path '*/input/*' -prune -o -type f -print0)

  if [[ "$leaked" -eq 0 ]]; then
    pass_check "${label}: ${LOCAL_READER_USER} cannot read secret material under ${search_root}"
  fi
}

assert_live_deploy_locked() {
  local tree_root="$1"
  local label="$2"
  local app_root="${tree_root}/nonpub/${APP_NAME}"
  local env_path="${app_root}/.env"
  local config_cache="${app_root}/bootstrap/cache/config.php"

  assert_secret_file_unreadable "$env_path" "${label} .env"
  if [[ -f "$env_path" ]] \
    && [[ "$(file_mode "$env_path")" == "$ENV_FILE_MODE" ]] \
    && [[ "$(file_group "$env_path")" == "$WEB_GROUP" ]]; then
    pass_check "${label}: .env is mode ${ENV_FILE_MODE} group ${WEB_GROUP}"
  else
    fail_check "${label}: .env permissions were not locked to the web group"
  fi

  assert_config_cache_holds_secrets "$config_cache" "$label"
  assert_cached_php_matches_env_lock "$app_root" "$label"
  assert_web_reader_can_read "$config_cache" "$label"
  assert_web_reader_can_read "$env_path" "$label"
  assert_no_world_readable_secret "$tree_root" "$label"
}

run_in_group_deploys() {
  local application_dir="$1"
  local tree_root="${WORK_ROOT}/in-group"
  local archive_100="${WORK_ROOT}/archives/${APP_NAME}_100.tar.gz"
  local archive_101="${WORK_ROOT}/archives/${APP_NAME}_101.tar.gz"
  local status

  mkdir -p "${WORK_ROOT}/archives"
  pack_archive "$application_dir" "$archive_100"
  cp "$archive_100" "$archive_101"
  prepare_tree "$tree_root" "$AGENT_USER"
  install_inputs "$tree_root" "$application_dir"
  sudo chown "${AGENT_USER}:${WEB_GROUP}" "$archive_100" "$archive_101"
  sudo chmod 0644 "$archive_100" "$archive_101"

  status="$(run_deploy "$AGENT_USER" "$tree_root" "$archive_100" true "${WORK_ROOT}/deploy-100.log")"
  if [[ "$status" -ne 0 ]]; then
    fail_check "in-group release deploy exited ${status}; see ${WORK_ROOT}/deploy-100.log"
    return
  fi
  pass_check "in-group release deploy with cache routes exited 0"
  assert_live_deploy_locked "$tree_root" "release deploy"

  status="$(run_deploy "$AGENT_USER" "$tree_root" "$archive_101" false "${WORK_ROOT}/deploy-101.log")"
  if [[ "$status" -ne 0 ]]; then
    fail_check "second deploy exited ${status}; see ${WORK_ROOT}/deploy-101.log"
    return
  fi
  pass_check "second deploy exited 0"

  assert_live_deploy_locked "$tree_root" "second deploy"
  assert_cached_php_matches_env_lock \
    "${tree_root}/backups/${APP_NAME}_101/app" \
    "backup after second deploy"
  assert_no_world_readable_secret \
    "${tree_root}/backups/${APP_NAME}_101" \
    "backup after second deploy"

  status="$(run_deploy "$AGENT_USER" "$tree_root" "$archive_101" true "${WORK_ROOT}/deploy-101-retry.log")"
  if [[ "$status" -ne 0 ]]; then
    fail_check "same-build retry exited ${status}; see ${WORK_ROOT}/deploy-101-retry.log"
    return
  fi
  pass_check "same-build retry exited 0"

  assert_live_deploy_locked "$tree_root" "same-build retry"
  assert_cached_php_matches_env_lock \
    "${tree_root}/backups/${APP_NAME}_101/previous_attempt_app" \
    "previous attempt backup"
  assert_no_world_readable_secret \
    "${tree_root}/backups/${APP_NAME}_101/previous_attempt_app" \
    "previous attempt backup"
}

run_outside_group_deploy() {
  local application_dir="$1"
  local tree_root="${WORK_ROOT}/outside-group"
  local archive_path="${WORK_ROOT}/archives/${APP_NAME}_200.tar.gz"
  local status

  pack_archive "$application_dir" "$archive_path"
  prepare_tree "$tree_root" "$OUTSIDE_AGENT_USER"
  sudo cp "$SECRET_FILE" "${tree_root}/input/.env"
  sudo cp "${application_dir}/public/index.php" "${tree_root}/input/index.php"
  sudo chown -R "${OUTSIDE_AGENT_USER}:${OUTSIDE_AGENT_USER}" \
    "$tree_root" "$archive_path"
  sudo chmod 0755 "$tree_root" "${tree_root}/nonpub" "${tree_root}/html" \
    "${tree_root}/tmp" "${tree_root}/backups" "${tree_root}/input"
  sudo chmod 0644 "${tree_root}/input/.env" "${tree_root}/input/index.php" "$archive_path"

  status="$(run_deploy "$OUTSIDE_AGENT_USER" "$tree_root" "$archive_path" true "${WORK_ROOT}/deploy-outside.log")"
  if [[ "$status" -eq 0 ]]; then
    fail_check "deploy succeeded for an agent outside ${WEB_GROUP}"
  else
    pass_check "deploy exited ${status} for an agent outside ${WEB_GROUP}"
  fi

  assert_no_world_readable_secret "$tree_root" "agent outside web group"
}

main() {
  local application_dir

  require_command php
  require_command composer
  require_command sudo
  require_command openssl
  require_command tar

  if [[ ! -f "$DEPLOY_SCRIPT" ]]; then
    echo "Deploy script not found at ${DEPLOY_SCRIPT}" >&2
    exit 1
  fi
  chmod +x "$DEPLOY_SCRIPT"

  ensure_accounts
  write_secret_file
  WORK_ROOT="$(mktemp -d /tmp/config-cache-permissions.XXXXXX)"
  chmod 0755 "$WORK_ROOT"
  application_dir="${WORK_ROOT}/application"
  prepare_application "$application_dir"

  run_in_group_deploys "$application_dir"
  run_outside_group_deploy "$application_dir"

  rm -f "$SECRET_FILE" "$SECRET_VALUES_FILE"

  if [[ "$FAILURES" -gt 0 ]]; then
    echo "${FAILURES} check(s) failed." >&2
    exit 1
  fi

  echo "All config cache permission checks passed."
}

main "$@"
