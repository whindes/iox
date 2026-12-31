#!/usr/bin/env bash
# Runs the wordpress-fpm start script against a real SSH/rsync server and checks that a backup is
# never replaced because it could not be read, that the backup loop logs changes and errors but no
# routine and does not log in to the backup host for nothing, and that a normal stop makes a last backup. Needs docker and helm; takes about a minute.
# Usage: tests/wordpress-fpm-backup-check.sh
set -uo pipefail
cd "$(dirname "$0")/.."
IMAGE=${WORDPRESS_IMAGE:-wordpress:php8.6-fpm-alpine}
ID="iox-wpfpm-$$"; T=$(mktemp -d); B=/opt/wp_rsync/site
cleanup() { for c in restore flaky denied fresh quiet stop; do docker rm -fv "$ID-$c-wp" "$ID-$c-pi"; docker network rm "$ID-$c"; done >/dev/null 2>&1; docker rmi -f "$ID" >/dev/null 2>&1; }
trap cleanup EXIT

helm template t charts/wordpress-fpm --show-only templates/configmap.yaml |
  awk '/^  mgx-entrypoint.sh: \|/{p=1;next} p&&/^(  [^ ]|[^ ]|---)/{p=0} p{sub(/^    /,"");print}' >"$T/entrypoint.sh"
chmod 755 "$T/entrypoint.sh"; grep -q ssh-keyscan "$T/entrypoint.sh" || { echo "cannot read the start script"; exit 1; }
ssh-keygen -q -t ed25519 -N '' -f "$T/key"
docker build -q -t "$ID" - >/dev/null <<'D' || exit 1
FROM alpine:3.25.1
RUN apk add --no-cache openssh-server rsync && ssh-keygen -A && adduser -D backup && sed -i 's/^backup:!/backup:*/' /etc/shadow && mkdir -p /opt/wp_rsync /home/backup/.ssh && chown -R backup /opt/wp_rsync /home/backup
CMD ["/usr/sbin/sshd", "-D", "-e", "-o", "PerSourcePenalties=no"]
D

start() { # <case> <backup exists: yes|no> <key accepted: yes|no>
  local n="$ID-$1"
  docker network create "$n" >/dev/null; docker run -d --name "$n-pi" --network "$n" --network-alias pi "$ID" >/dev/null
  [ "$2" = no ] || docker exec "$n-pi" sh -c "mkdir -p $B/wp-content/uploads && echo '<?php' >$B/wp-config.php && echo photo >$B/wp-content/uploads/photo.jpg && chown -R backup $B"
  [ "$3" = no ] || allow "$1"
  docker create --name "$n-wp" --network "$n" --network-alias "$1-wp" -e RSYNC_SSH_KEY_PATH=/etc/ssl/private/wp.pem -e RSYNC_BACKUP_HOST=pi -e RSYNC_BACKUP_SOURCE="backup@pi:$B" \
    -e PVC_SHARED_DIR=/opt/mgx/wordpress -e REMOTE_FILE_CHECK=wp-config.php "$IMAGE" /bin/bash -ec /opt/mgx-entrypoint.sh >/dev/null
  docker cp -q "$T/entrypoint.sh" "$n-wp:/opt/mgx-entrypoint.sh"; docker cp -q "$T/key" "$n-wp:/etc/ssl/private/wp.pem"; docker start "$n-wp" >/dev/null
}
allow() { docker exec -i "$ID-$1-pi" sh -c 'cat >/home/backup/.ssh/authorized_keys; chown backup /home/backup/.ssh/authorized_keys; chmod 600 /home/backup/.ssh/authorized_keys' <"$T/key.pub"; }
pi() { docker exec "$ID-$1-pi" sh -c "$2" 2>/dev/null; }
wp() { docker exec "$ID-$1-wp" sh -c "$2" 2>/dev/null; }
within() { local end=$((SECONDS + $1)); shift; until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 1; done; }
result() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; docker logs "$ID-$3-wp" 2>&1 | grep -vE '^(wp-|\(|OK:|v3|http)' | tail -5 | sed 's/^/     /'; fi; }

t_restore() { start restore yes yes; within 45 wp restore 'test -f /var/www/html/wp-content/uploads/photo.jpg'; result "a readable backup is restored" $? restore; }
t_flaky() { # the backup host refuses the login at first, then recovers
  start flaky yes no; sleep 15; allow flaky
  within 30 pi flaky "test -f $B/index.php || test -f $B/wp-includes/version.php"; sleep 3
  pi flaky "test -f $B/wp-content/uploads/photo.jpg"; result "uploads survive when the backup is unreadable at first" $? flaky
  within 20 wp flaky 'test -f /var/www/html/wp-content/uploads/photo.jpg'; result "that backup is restored once it is readable" $? flaky; }
t_denied() { start denied yes no
  within 60 sh -c "[ \"\$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' $ID-denied-wp)\" = 'exited 1' ]"; result "the start fails when the backup stays unreadable" $? denied; }
t_fresh() { start fresh no yes; within 50 pi fresh "test -f $B/wp-config-sample.php"; result "a site without a backup is installed and pushed" $? fresh; }
t_quiet() { start quiet yes yes; within 45 wp quiet 'test -f /var/www/html/wp-content/uploads/photo.jpg && pidof rsync >/dev/null'
  within 30 pi quiet "test -f $B/index.php || test -f $B/wp-includes/version.php"; sleep 5
  log() { docker logs "$ID-quiet-wp" 2>&1 | tail -n +"$((FROM + 1))"; }; mark() { FROM=$(docker logs "$ID-quiet-wp" 2>&1 | wc -l); }
  # nginx copies the files from this daemon every few seconds; that is routine as well
  mark; for i in 1 2 3 4 5; do docker exec "$ID-quiet-pi" rsync -a quiet-wp::wordpress/ /tmp/copy/ >/dev/null 2>&1; sleep 2; done
  pi quiet 'test -f /tmp/copy/wp-config.php' && [ -z "$(log)" ]; result "an idle backup loop logs nothing" $? quiet
  logins() { docker logs "$ID-quiet-pi" 2>&1 | grep -c 'Accepted publickey'; }; local n; n=$(logins); sleep 20; n=$(($(logins) - n)); [ "$n" -le 1 ]; result "an idle site logs in to the backup host once a minute at most ($n in 20 s)" $? quiet
  mark; wp quiet 'echo new >/var/www/html/wp-content/uploads/new.jpg'; within 15 pi quiet "test -f $B/wp-content/uploads/new.jpg"; sleep 1
  log | grep -q 'wp-content/uploads/new.jpg'; result "a changed file is logged" $? quiet
  mark; wp quiet 'rm /var/www/html/wp-content/uploads/new.jpg'; within 15 pi quiet "test ! -f $B/wp-content/uploads/new.jpg"; sleep 1
  log | grep -q 'delet.*wp-content/uploads/new.jpg'; result "a deleted file is logged" $? quiet
  mark; docker exec "$ID-quiet-pi" rsync quiet-wp::nothing/ >/dev/null 2>&1; sleep 1
  log | grep -q "unknown module 'nothing'"; result "the rsync daemon still logs errors" $? quiet
  mark; pi quiet 'mv /home/backup/.ssh/authorized_keys /tmp/keys'; wp quiet 'echo late >/var/www/html/wp-content/uploads/late.jpg'
  failure() { [ "$(log | grep -cE 'ERROR.*backup.*rsync exit [0-9]+')" -gt 0 ]; }; within 15 failure; result "a failed copy logs an error" $? quiet
  pi quiet 'mv /tmp/keys /home/backup/.ssh/authorized_keys'; within 12 pi quiet "test -f $B/wp-content/uploads/late.jpg"; result "an upload that could not be copied is copied when the host is back" $? quiet; }
t_stop() { start stop yes yes; within 45 pi stop "test -f $B/wp-includes/version.php && test -f $B/index.php"; within 20 wp stop 'pidof php-fpm >/dev/null'; sleep 3
  # a plugin file: outside the uploads, so only a complete copy saves it
  wp stop 'mkdir -p /var/www/html/wp-content/plugins/late && echo x >/var/www/html/wp-content/plugins/late/late.php; rm /var/www/html/wp-content/uploads/photo.jpg'
  docker stop -t 30 "$ID-stop-wp" >/dev/null; pi stop "test -f $B/wp-content/plugins/late/late.php && test ! -f $B/wp-content/uploads/photo.jpg"; result "a normal stop saves the last changes" $? stop
  [ "$(docker inspect -f '{{.State.ExitCode}}' "$ID-stop-wp")" = 0 ]; result "it ends by itself, before it would be killed" $? stop; }

for c in restore flaky denied fresh quiet stop; do "t_$c" >"$T/$c.out" 2>&1 & done; wait
cat "$T"/*.out; ! grep -q '^FAIL' "$T"/*.out && [ "$(cat "$T"/*.out | grep -c '^ok')" = 14 ]
