#!/usr/bin/env bash
set -Eeuo pipefail

usage="usage: fork-deploy.test.sh rollback|upgrade OLD_IMAGE NEW_IMAGE"
scenario=${1:?$usage}
image_old=${2:?$usage}
image_new=${3:?$usage}
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "$HOME/outline-deploy-test.XXXXXX")

export OUTLINE_DIR=$work/outline OUTLINE_BACKUP_DIR=$work/backups HEALTH_TIMEOUT=60
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=user PGPASSWORD=pass
mkdir -p "$OUTLINE_DIR" "$work/bin"
for tool in psql pg_dump pg_restore createdb dropdb; do
  cat >"$work/bin/$tool" <<SH
#!/bin/sh
exec docker run --rm -i --network host -u "$(id -u):$(id -g)" -v "$work:$work" -w "$work" \\
  -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD postgres:14 $tool "\$@"
SH
  chmod +x "$work/bin/$tool"
done
export PATH=$work/bin:$PATH

expect() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "not ok: $1 (expected $3, got $2)"
    docker compose --project-directory "$OUTLINE_DIR" logs --tail 60
    tail -n 60 "$OUTLINE_BACKUP_DIR"/deploy-*.log || true
    exit 1
  fi
}

query() {
  psql -XAtq -d "$1" -c "$2"
}

healthy() {
  curl -fs -m 5 http://127.0.0.1:3015/_health || true
}

version() {
  docker compose --project-directory "$OUTLINE_DIR" exec -T outline node -p 'require("./package.json").version'
}

databases() {
  query postgres "select count(*) from pg_database where datname like '$1'"
}

docker network create internal-services
docker run -d --name redis --network internal-services redis:8
docker run -d --name postgres -p 5432:5432 -e POSTGRES_USER=user -e POSTGRES_PASSWORD=pass -e POSTGRES_DB=outline postgres:14 \
  -c ssl=on -c ssl_cert_file=/etc/ssl/certs/ssl-cert-snakeoil.pem -c ssl_key_file=/etc/ssl/private/ssl-cert-snakeoil.key
timeout 60 bash -c 'until docker exec postgres pg_isready -h 127.0.0.1 -U user -d outline; do sleep 1; done'

cat >"$OUTLINE_DIR/docker-compose.yml" <<'YAML'
services:
  outline:
    image: ${OUTLINE_IMAGE}
    env_file: ./docker.env
    ports:
      - "3015:3015"
    restart: always
    extra_hosts:
      - "host.docker.internal:host-gateway"
    networks:
      - internal-services
networks:
  internal-services:
    external: true
YAML
cat >"$OUTLINE_DIR/docker.env" <<ENV
NODE_ENV=production
PORT=3015
URL=http://127.0.0.1:3015
FORCE_HTTPS=false
WEB_CONCURRENCY=1
SECRET_KEY=$(printf '0%.0s' {1..64})
UTILS_SECRET=deploy-test
DATABASE_URL=postgres://user:pass@host.docker.internal:5432/outline
REDIS_URL=redis://redis:6379
FILE_STORAGE=local
ENABLE_UPDATES=false
ENV

echo "OUTLINE_IMAGE=$image_old" >"$OUTLINE_DIR/.env"
docker compose --project-directory "$OUTLINE_DIR" up -d
timeout 90 bash -c 'until curl -fs http://127.0.0.1:3015/_health; do sleep 2; done' || true
expect "deployed version starts" "$(healthy)" OK
query outline "insert into teams (id, name, \"createdAt\", \"updatedAt\") values (gen_random_uuid(), 'Deploy test', now(), now())"
version_old=$(version)
migrations_old=$(query outline 'select count(*) from "SequelizeMeta"')

test_rollback() {
  docker build -q -t outline-broken:test - <<DOCKERFILE
FROM $image_new
CMD ["sh", "-c", "node_modules/.bin/sequelize db:migrate --env=production-ssl-disabled; exit 1"]
DOCKERFILE
  status=0
  bash -s -- outline-broken:test <"$here/fork-deploy.sh" || status=$?
  expect "broken image fails the deploy" "$status" 1
  expect "old version is healthy again" "$(healthy)" OK
  expect "old version is running" "$(version)" "$version_old"
  expect "old schema is restored" "$(query outline 'select count(*) from "SequelizeMeta"')" "$migrations_old"
  expect "data survives the rollback" "$(query outline "select count(*) from teams where name = 'Deploy test'")" 1
  expect "no rehearsal database is left" "$(databases 'outline_rehearsal%')" 0
}

test_upgrade() {
  export HEALTH_TIMEOUT=240
  bash -s -- "$image_new" <"$here/fork-deploy.sh"
  expect "new version is healthy" "$(healthy)" OK
  expect "new version is running" "$(version)" "$(docker run --rm "$image_new" node -p 'require("./package.json").version')"
  expect "data survives the update" "$(query outline "select count(*) from teams where name = 'Deploy test'")" 1
  expect "app shell is served" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3015/)" 200
  expect "backup is kept" "$(find "$OUTLINE_BACKUP_DIR" -name 'outline-*.dump' | wc -l | tr -d ' ')" 1
  expect "no rehearsal database is left" "$(databases 'outline_rehearsal%')" 0
  repeat=$(bash -s -- "$image_new" <"$here/fork-deploy.sh")
  expect "second deploy is a no-op" "${repeat#* }" "already running $image_new"
}

"test_$scenario"
