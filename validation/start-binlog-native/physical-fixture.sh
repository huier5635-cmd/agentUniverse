#!/usr/bin/env bash
set -euo pipefail

fixture="$RUNNER_TEMP/pitr-physical"
mkdir -p "$fixture/archive/older" "$fixture/archive/newer/mysql_fixture_serial" \
  "$fixture/backup" "$RUNNER_TEMP/mysql-tools"

docker pull "$MYSQL_IMAGE" &
mysql_pull=$!
docker pull "$XTRA_IMAGE" &
xtra_pull=$!
wait "$mysql_pull"
wait "$xtra_pull"
docker build --build-arg BASE_IMAGE="$MYSQL_IMAGE" -t pitr-mysql-with-binlog - <<'DOCKERFILE'
ARG BASE_IMAGE
FROM ${BASE_IMAGE}
RUN set -eux; \
    microdnf install -y cpio rpm; \
    cd /tmp; \
    curl --fail --silent --show-error --location \
      https://repo.mysql.com/yum/mysql-8.4-community/el/9/x86_64/mysql-community-client-8.4.13-1.el9.x86_64.rpm \
      --output mysql-client.rpm; \
    printf '%s  mysql-client.rpm\n' a12661d6af9d860ecc81e434b8d93c0b0141b5ad64ffd8631b6ae0e0c272f25f | sha256sum -c -; \
    rpm2cpio mysql-client.rpm | cpio --extract --make-directories --quiet ./usr/bin/mysqlbinlog; \
    install -m 0755 usr/bin/mysqlbinlog /usr/bin/mysqlbinlog; \
    mysqlbinlog --version; \
    rm -f mysql-client.rpm usr/bin/mysqlbinlog; \
    microdnf clean all
DOCKERFILE

for volume in pitr-source-data pitr-source-socket pitr-backup pitr-target-data; do
  docker volume create "$volume"
done
docker run -d --name pitr-source --network none \
  -e "MYSQL_ROOT_PASSWORD=$PITR_TEST_PASSWORD" -e MYSQL_ROOT_HOST=% -e TZ=UTC \
  -v pitr-source-data:/var/lib/mysql -v pitr-source-socket:/var/run/mysqld \
  -v "$fixture:$fixture:ro" pitr-mysql-with-binlog \
  --server-id=31 --log-bin=mysql-bin --binlog-format=STATEMENT --default-time-zone=+00:00

sql() {
  local container=$1
  shift
  docker exec -e "MYSQL_PWD=$PITR_TEST_PASSWORD" "$container" mysql \
    -uroot --socket=/var/run/mysqld/mysqld.sock --batch --skip-column-names -e "$1"
}
await_sql() {
  for _ in {1..75}; do
    if sql "$1" 'SELECT VERSION()' 2>/dev/null; then return; fi
    sleep 2
  done
  docker logs "$1" >&2
  return 1
}

# Wait for the final server rather than the temporary initialization socket.
for _ in {1..75}; do
  if docker logs pitr-source 2>&1 | grep -F 'MySQL init process done. Ready for start up.' >/dev/null; then break; fi
  sleep 2
done
await_sql pitr-source
sql pitr-source 'CREATE DATABASE pitr_fixture; CREATE TABLE pitr_fixture.events (id INT PRIMARY KEY, payload MEDIUMTEXT) ENGINE=InnoDB; FLUSH BINARY LOGS;'
payload=$(head -c 65536 /dev/zero | tr '\0' x)
sql pitr-source "INSERT INTO pitr_fixture.events VALUES (0, '$payload')"
before=$(sql pitr-source 'SHOW BINARY LOG STATUS')
first=$(cut -f1 <<< "$before")
position=$(cut -f2 <<< "$before")
[[ $first =~ ^mysql-bin\.[0-9]+$ && $position =~ ^[0-9]+$ ]]
printf 'Source coordinate before backup: %s %s\n' "$first" "$position"
archive_start=$(($(date +%s) - 5))

docker run -d --name pitr-xtra --network none --user 0 --entrypoint /bin/sh -e TZ=UTC \
  -v pitr-source-data:/var/lib/mysql:ro -v pitr-source-socket:/var/run/mysqld:ro \
  -v pitr-backup:/backup -v pitr-target-data:/restore-data "$XTRA_IMAGE" -c 'sleep 1000'
docker exec pitr-xtra xtrabackup --no-defaults --version
docker exec -e "PITR_TEST_PASSWORD=$PITR_TEST_PASSWORD" pitr-xtra /bin/sh -ec '
  umask 077
  config=$(mktemp)
  trap "rm -f -- \"$config\"" EXIT
  printf "[client]\nuser=root\npassword=%s\n" "$PITR_TEST_PASSWORD" > "$config"
  xtrabackup --defaults-file="$config" --backup --socket=/var/run/mysqld/mysqld.sock \
    --user=root --datadir=/var/lib/mysql --target-dir=/backup/snapshot
' \
  > "$fixture/backup-command.log" 2>&1 || { cat "$fixture/backup-command.log"; exit 1; }
grep -F 'completed OK!' "$fixture/backup-command.log"
docker cp pitr-xtra:/backup/snapshot/xtrabackup_info "$fixture/backup/xtrabackup_info"
grep -E '^(binlog_pos|end_time)[[:space:]]*=' "$fixture/backup/xtrabackup_info"
docker cp pitr-xtra:/backup/snapshot/xtrabackup_binlog_info "$fixture/backup/xtrabackup_binlog_info"
coordinate=$(python3 - "$fixture/backup/xtrabackup_info" <<'PY'
from pathlib import Path
import re
import sys

text = Path(sys.argv[1]).read_text()
position = re.search(r"filename '([^']+)', position '(\d+)'", text)
if position is None:
    sys.exit("XtraBackup metadata could not be parsed by the upstream coordinate format")
print(Path(position.group(1)).name, position.group(2))
PY
)
read -r first position <<< "$coordinate"
[[ $first =~ ^mysql-bin\.[0-9]+$ && $position =~ ^[0-9]+$ ]]
read -r backup_first backup_position _ < "$fixture/backup/xtrabackup_binlog_info"
test "$first:$position" = "$backup_first:$backup_position"
newer_start=$(date +%s)
sql pitr-source "USE pitr_fixture; INSERT INTO events VALUES (1, 'first log'); CREATE TEMPORARY TABLE replay_tmp (id INT); INSERT INTO replay_tmp VALUES (2); FLUSH BINARY LOGS; INSERT INTO events SELECT id, 'second log' FROM replay_tmp; DROP TEMPORARY TABLE replay_tmp"
second=$(sql pitr-source 'SHOW BINARY LOG STATUS' | cut -f1)
[[ $second =~ ^mysql-bin\.[0-9]+$ && $second != "$first" ]]
cutoff=$(($(date +%s) + 2))
sleep 4
sql pitr-source "INSERT INTO pitr_fixture.events VALUES (3, 'after cutoff'); FLUSH BINARY LOGS"
docker cp "pitr-source:/var/lib/mysql/$first" "$fixture/archive/older/$first"
docker cp "pitr-source:/var/lib/mysql/$second" "$fixture/archive/newer/mysql_fixture_serial/$second"
chmod a+r "$fixture/archive/older/$first" "$fixture/archive/newer/mysql_fixture_serial/$second"
touch "$fixture/archive/newer/mysql_fixture_serial/mysql-bin.index"
printf 'older;%s~%s\nnewer;%s~%s\n' "$archive_start" "$cutoff" \
  "$newer_start" "$((cutoff + 4))" > "$fixture/archive/snapshot.meta"
first_size=$(stat -c%s "$fixture/archive/older/$first")
printf 'Snapshot position %s within %s (%s bytes)\n' "$position" "$first" "$first_size"
test "$position" -ge 4
test "$position" -lt "$first_size"
test "$(sql pitr-source 'SELECT GROUP_CONCAT(id ORDER BY id) FROM pitr_fixture.events')" = 0,1,2,3

docker exec pitr-xtra xtrabackup --prepare --target-dir=/backup/snapshot \
  > "$fixture/prepare.log" 2>&1 || { cat "$fixture/prepare.log"; exit 1; }
grep -F 'completed OK!' "$fixture/prepare.log"
docker exec pitr-xtra xtrabackup --copy-back --target-dir=/backup/snapshot --datadir=/restore-data \
  > "$fixture/copy-back.log" 2>&1 || { cat "$fixture/copy-back.log"; exit 1; }
grep -F 'completed OK!' "$fixture/copy-back.log"
uid=$(docker exec pitr-source id -u mysql)
gid=$(docker exec pitr-source id -g mysql)
docker exec pitr-xtra chown -R "$uid:$gid" /restore-data
docker run -d --name pitr-target --publish 127.0.0.1::3306 -e TZ=UTC \
  -v pitr-target-data:/var/lib/mysql "$MYSQL_IMAGE" \
  --server-id=32 --skip-log-bin --default-time-zone=+00:00
await_sql pitr-target
test "$(sql pitr-target 'SELECT GROUP_CONCAT(id ORDER BY id) FROM pitr_fixture.events')" = 0
echo 'Restored physical snapshot initially contains id 0'

cat > "$RUNNER_TEMP/mysql-tools/mysqlbinlog" <<'SH'
#!/usr/bin/env bash
exec docker exec -i pitr-source mysqlbinlog "$@"
SH
chmod +x "$RUNNER_TEMP/mysql-tools/mysqlbinlog"
printf '%s\n' "$RUNNER_TEMP/mysql-tools" >> "$GITHUB_PATH"
address=$(docker port pitr-target 3306/tcp)
[[ "$address" =~ ^127\.0\.0\.1:([0-9]+)$ ]]
printf 'PITR_CLIENT_PORT=%s\nPITR_FIXTURE=%s\nPITR_FIRST=%s\nPITR_SECOND=%s\nPITR_CUTOFF=%s\n' \
  "${BASH_REMATCH[1]}" "$fixture" "$first" "$second" "$cutoff" >> "$GITHUB_ENV"
