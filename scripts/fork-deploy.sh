#!/usr/bin/env bash
set -Eeuo pipefail

log() {
  printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" 2>/dev/null || true
}

die() {
  log "FAILED: $*"
  exit 1
}

load_settings() {
  local settings
  settings=$(docker compose config --format json | python3 -c '
import json, shlex, sys
from urllib.parse import unquote, urlsplit

env = json.load(sys.stdin)["services"]["outline"]["environment"]
url = urlsplit(env["DATABASE_URL"])
values = {
    "PGHOST": "127.0.0.1" if url.hostname == "host.docker.internal" else url.hostname,
    "PGPORT": url.port or 5432,
    "PGUSER": unquote(url.username or ""),
    "PGPASSWORD": unquote(url.password or ""),
    "db": url.path.lstrip("/"),
    "scratch_url": url._replace(path="/" + sys.argv[1]).geturl(),
    "port": env["PORT"],
    "public_url": env["URL"].rstrip("/"),
}
for name, value in values.items():
    print(f"{name}={shlex.quote(str(value))}")
' "$scratch")
  eval "$settings"
  export PGHOST PGPORT PGUSER PGPASSWORD
}

sql() {
  psql -XAtq -v ON_ERROR_STOP=1 -d "$1" -c "$2"
}

count_rows() {
  sql "$1" 'select (select count(*) from documents) + (select count(*) from users) + (select count(*) from teams)'
}

count_migrations() {
  sql "$1" 'select count(*) from "SequelizeMeta"'
}

restore_dump() {
  createdb "$1" && pg_restore --no-owner --exit-on-error -d "$1" "$dump"
}

save_dump() {
  pg_dump -Fc -d "$db" -f "$dump.partial" && pg_restore --list "$dump.partial" >/dev/null && mv "$dump.partial" "$dump"
}

set_image() {
  { grep -v '^OUTLINE_IMAGE=' .env 2>/dev/null || true; echo "OUTLINE_IMAGE=$1"; } >.env.next && mv .env.next .env
}

running_version() {
  docker compose exec -T outline node -p 'require("./package.json").version'
}

wait_healthy() {
  local deadline=$((SECONDS + ${HEALTH_TIMEOUT:-300}))
  until curl -fsS -m 5 "$1/_health" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || return 1
    sleep 2
  done
}

rehearse() {
  local rows
  createdb "$scratch"
  trap 'dropdb --if-exists "$scratch"' EXIT
  pg_restore --no-owner --exit-on-error -d "$scratch" "$dump"
  rows=$(count_rows "$scratch")
  DATABASE_URL=$scratch_url OUTLINE_IMAGE=$image docker compose run -T --rm --no-deps -e DATABASE_URL outline \
    node_modules/.bin/sequelize db:migrate --env=production-ssl-disabled >>"$log_file" 2>&1 ||
    die "migration rehearsal failed, the live app was not touched; see $log_file"
  [ "$(count_rows "$scratch")" = "$rows" ] || die "row counts changed during the rehearsal, the live app was not touched"
  log "rehearsal ok: $(count_migrations "$db") to $(count_migrations "$scratch") migrations"
  dropdb "$scratch"
  trap - EXIT
}

activate() {
  set_image "$image" &&
    docker compose up -d outline >>"$log_file" 2>&1 &&
    wait_healthy "http://127.0.0.1:$port" &&
    HEALTH_TIMEOUT=60 wait_healthy "$public_url" &&
    [ "$(count_rows "$db")" -ge "$rows_before" ]
}

rollback() {
  log "new version is not healthy, rolling back"
  docker compose logs --tail 100 outline >>"$log_file" 2>&1 || true
  docker compose stop outline >>"$log_file" 2>&1 || return 1
  if [ "$(count_migrations "$db")" != "$migrations_before" ]; then
    restore_dump "${db}_restored_$stamp" || return 1
    sql postgres "select pg_terminate_backend(pid) from pg_stat_activity where datname = '$db'" >/dev/null
    sql postgres "alter database \"$db\" rename to \"${db}_failed_$stamp\"" || return 1
    sql postgres "alter database \"${db}_restored_$stamp\" rename to \"$db\"" || return 1
    log "database restored; the failed copy is kept as ${db}_failed_$stamp"
  fi
  set_image "$rollback_image" &&
    docker compose up -d outline >>"$log_file" 2>&1 &&
    HEALTH_TIMEOUT=300 wait_healthy "http://127.0.0.1:$port"
}

clean_up() {
  docker images --format '{{.Repository}}:{{.Tag}}' "${image%:*}" | { grep -vxF "$image" || true; } | xargs -r docker rmi >>"$log_file" 2>&1 || true
  find "$backup_dir" -maxdepth 1 -name 'outline-*.dump' | sort -r | tail -n +9 | xargs -r rm --
  find "$backup_dir" -maxdepth 1 -name 'deploy-*.log' | sort -r | tail -n +9 | xargs -r rm --
}

main() {
  image=${1:?usage: fork-deploy.sh IMAGE}
  backup_dir=${OUTLINE_BACKUP_DIR:-$HOME/backups/outline}
  rollback_image=outline-rollback:previous
  stamp=$(date -u +%Y%m%d_%H%M%S)
  scratch=outline_rehearsal_$stamp
  log_file=$backup_dir/deploy-$stamp.log

  umask 077
  mkdir -p "$backup_dir"
  cd "${OUTLINE_DIR:-$HOME/outline}"
  exec 9>.deploy.lock
  flock -n 9 || die "another deploy is running"
  trap '' PIPE HUP

  local container old_id old_version
  grep -q 'OUTLINE_IMAGE' docker-compose.yml || die "docker-compose.yml does not read OUTLINE_IMAGE"
  load_settings
  container=$(docker compose ps -q outline)
  [ -n "$container" ] || die "outline is not running"
  HEALTH_TIMEOUT=20 wait_healthy "http://127.0.0.1:$port" || die "outline is unhealthy before the update"
  [ "$(df -Pk "$backup_dir" | awk 'NR == 2 { print $4 }')" -ge $((4 * 1024 * 1024)) ] || die "less than 4 GiB free"

  docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >>"$log_file" 2>&1 || die "cannot pull $image"
  old_id=$(docker inspect -f '{{.Image}}' "$container")
  if [ "$old_id" = "$(docker image inspect -f '{{.Id}}' "$image")" ]; then
    log "already running $image"
    return 0
  fi
  docker tag "$old_id" "$rollback_image"
  old_version=$(running_version)
  dump=$backup_dir/outline-$stamp-from-$old_version.dump

  save_dump || die "backup failed, the live app was not touched"
  rehearse

  docker compose stop outline >>"$log_file" 2>&1
  if ! save_dump; then
    docker compose start outline >>"$log_file" 2>&1
    die "final backup failed, the old version was started again"
  fi
  rows_before=$(count_rows "$db")
  migrations_before=$(count_migrations "$db")

  if ! activate; then
    rollback || die "ROLLBACK FAILED, outline is down; backup $dump, log $log_file"
    die "rolled back to $old_version; backup $dump, log $log_file"
  fi
  clean_up
  log "DEPLOYED $old_version -> $(running_version); migrations $migrations_before -> $(count_migrations "$db"); backup $dump ($(du -h "$dump" | cut -f1))"
}

main "$@" </dev/null
