#!/usr/bin/env bash
# Runs the Bedrock start script of chart wordpress-fpm in the real image against a real SSH/rsync
# server: the bundle is checked, uploads are restored, and no backup is replaced that could not be
# read or is not recognised. Also checks the rendered objects. Needs docker and helm; about a minute.
# Usage: tests/wordpress-fpm-bedrock-test.sh
set -uo pipefail
cd "$(dirname "$0")/.."
IMAGE=${BEDROCK_IMAGE:-whindes/mgx-wordpress:1.0.0}; OFFICIAL=${WORDPRESS_IMAGE:-wordpress:php8.6-fpm-alpine}
ID="iox-bedrock-$$"; T=$(mktemp -d); B=/opt/wp_rsync/site; R=/opt/wp_rsync/releases; KEYS="AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT"
CASES="new empty restore checksum denied nomarker nobundle std-marker std-unknown"
cleanup() { for c in $CASES; do docker rm -fv "$ID-$c-wp" "$ID-$c-pi"; docker network rm "$ID-$c"; done >/dev/null 2>&1; docker rmi -f "$ID" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT
result() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; [ -z "${3:-}" ] || docker logs "$ID-$3-wp" 2>&1 | tail -4 | cut -c1-200 | sed 's/^/     /'; fi; }

# ---- rendered objects
KEYSET=""; for k in $KEYS; do KEYSET="$KEYSET --set secrets.wpKeys.$k=v-$k"; done
SUM=$(printf '%064d' 7)
render() { helm template t charts/wordpress-fpm --set externalSecrets.enabled=false --set secrets.wordpressDbHost=h --set secrets.wordpressDbName=n --set secrets.wordpressDbUser=u --set secrets.wordpressDbPassword=p "$@" 2>&1; }
bedrock() { render --set layout=bedrock --set bedrock.home=https://wpx.example.test --set bedrock.release=site-1.0.0 --set-string bedrock.sha256=$SUM --set bedrock.releasesSource=backup@pi:$R $KEYSET "$@"; }
script() { awk '/^  mgx-entrypoint.sh: \|/{p=1;next} p&&/^(  [^ ]|[^ ]|---)/{p=0} p{sub(/^    /,"");print}'; }
pod() { awk '/^kind: Deployment/{p=1} /^---/{p=0} p'; }
t_render() {
  bedrock >"$T/b"; render >"$T/s"
  pod <"$T/b" | grep -q 'type: Recreate' && pod <"$T/s" | grep -q 'type: Recreate'; result "both layouts replace the pod without two running at once" $?
  local n; n=$(for k in DB_HOST DB_NAME DB_USER DB_PASSWORD WP_HOME SITE_RELEASE SITE_SHA256 $KEYS; do pod <"$T/b" | grep -q "name: $k\$" || echo "$k"; done); [ -z "$n" ]; result "the pod gets Bedrock's settings" $?; [ -z "$n" ] || echo "     missing: $n" | tr '\n' ' '
  [ "$(pod <"$T/b" | grep -c 'v-AUTH_KEY')" = 0 ] && grep -q "$(printf v-AUTH_KEY | base64)" "$T/b"; result "login keys are only in the Secret" $?
  bedrock --set bedrock.release=site-1.0.1 | pod >"$T/b2"; ! diff -q <(pod <"$T/b") "$T/b2" >/dev/null; result "a new bundle restarts the pod" $?
  bedrock --set secrets.wpKeys.AUTH_KEY=other | pod >"$T/b3"; ! diff -q <(pod <"$T/b") "$T/b3" >/dev/null; result "a new login key restarts the pod" $?
  local bad=""; for args in "--set bedrock.release=" "--set-string bedrock.sha256=" "--set-string bedrock.sha256=abc" "--set bedrock.home=" "--set bedrock.releasesSource=" "--set secrets.wpKeys.NONCE_SALT=" "--set layout=other"; do out=$(bedrock $args); { [ $? -ne 0 ] && ! echo "$out" | grep -q 'v-AUTH'; } || bad="$bad [$args]"; done
  render --set bedrock.release=site-1.0.0 >/dev/null && bad="$bad [standard with a bundle]"; [ -z "$bad" ]; result "incomplete or mixed settings are refused without printing a key" $?; [ -z "$bad" ] || echo "     accepted: $bad"; }

# ---- start script
bedrock | script >"$T/bedrock.sh"; render | script >"$T/standard.sh"; chmod 755 "$T"/*.sh
ssh-keygen -q -t ed25519 -N '' -f "$T/key"
mkdir -p "$T/site-1.0.0"/{config,vendor,web/app/{uploads,plugins/p,mu-plugins},web/wp}; ( cd "$T/site-1.0.0"; echo '<?php // private' | tee config/application.php vendor/autoload.php >/dev/null; echo '<?php echo "bundle ", getenv("DB_NAME");' >web/index.php; echo css >web/app/plugins/p/p.css; ln -s app web/wp-content; touch -t 202001010000 web/app/plugins/p/p.css )
tar czf "$T/site-1.0.0.tar.gz" --exclude '._*' -C "$T" site-1.0.0; SHA=$(shasum -a 256 "$T/site-1.0.0.tar.gz" | cut -d' ' -f1)
docker build -q -t "$ID" - >/dev/null <<'D' || exit 1
FROM alpine:3.25.1
RUN apk add --no-cache openssh-server rsync && ssh-keygen -A && adduser -D backup && sed -i 's/^backup:!/backup:*/' /etc/shadow && mkdir -p /opt/wp_rsync/releases /home/backup/.ssh && chown -R backup /opt/wp_rsync /home/backup
CMD ["/usr/sbin/sshd", "-D", "-e", "-o", "PerSourcePenalties=no"]
D
prepare() { # <case> <shell command that fills the backup folder> ; the folder's content is remembered
  local n="$ID-$1"; docker network create "$n" >/dev/null; docker run -d --name "$n-pi" --network "$n" --network-alias pi "$ID" >/dev/null
  docker cp -q "$T/site-1.0.0.tar.gz" "$n-pi:$R/site-1.0.0.tar.gz"; docker exec "$n-pi" sh -c "$2; chown -R backup /opt/wp_rsync"; content "$1" >"$T/$1.before"; }
content() { docker exec "$ID-$1-pi" sh -c "cd $B 2>/dev/null && find . -type f -exec sha256sum {} + | sort -k2"; }
start() { # <case> <standard|bedrock> [docker options]
  local n="$ID-$1" l=$2 img="$IMAGE" check=.mgx-backup; [ "$l" = bedrock ] || { img=$OFFICIAL; check=wp-config.php; }; shift 2
  docker create --name "$n-wp" --network "$n" --network-alias wp -e RSYNC_SSH_KEY_PATH=/etc/ssl/private/wp.pem -e RSYNC_BACKUP_HOST=pi -e RSYNC_BACKUP_SOURCE="backup@pi:$B" -e PVC_SHARED_DIR=/opt/mgx/wordpress \
    -e REMOTE_FILE_CHECK=$check -e SITE_RELEASE=site-1.0.0 -e SITE_SHA256="$SHA" -e SITE_RELEASES_SOURCE="backup@pi:$R" -e DB_NAME=dbname "$@" "$img" /bin/bash -ec /opt/mgx-entrypoint.sh >/dev/null
  docker cp -q "$T/$l.sh" "$n-wp:/opt/mgx-entrypoint.sh"; docker cp -q "$T/key" "$n-wp:/etc/ssl/private/wp.pem"
  mkdir -p "$T/$n/mgx-mu-plugins"; echo '<?php // tidb' >"$T/$n/mgx-mu-plugins/tidb.php"; docker cp -q "$T/$n/mgx-mu-plugins" "$n-wp:/opt/"; docker start "$n-wp" >/dev/null; }
allow() { docker exec -i "$ID-$1-pi" sh -c 'cat >/home/backup/.ssh/authorized_keys; chown backup /home/backup/.ssh/authorized_keys; chmod 600 /home/backup/.ssh/authorized_keys' <"$T/key.pub"; }
pi() { docker exec "$ID-$1-pi" sh -c "$2" 2>/dev/null; }
wp() { docker exec "$ID-$1-wp" sh -c "$2" 2>/dev/null; }
within() { local end=$((SECONDS + $1)); shift; until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 1; done; }
running() { wp "$1" 'pidof php-fpm >/dev/null && pidof rsync >/dev/null'; }
stopped() { # <case> <text in the log> : ended with an error, said why, and left the backup alone
  within 60 sh -c "[ \"\$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' $ID-$1-wp)\" = 'exited 1' ]" && docker logs "$ID-$1-wp" 2>&1 | grep -q "ERROR.*$2" && [ "$(content "$1")" = "$(cat "$T/$1.before")" ]; }

t_new() { prepare new true; allow new; start new bedrock; within 30 running new; result "a site without a backup starts" $? new
  within 10 pi new "test -f $B/.mgx-backup"; result "its new backup gets the marker" $? new
  [ "$(wp new 'readlink /var/www/html; readlink /var/www/html/wp-content; ls /var/www/html/app/mu-plugins; cat /var/www/html/wp-content/plugins/p/p.css' | tr '\n' ' ')" = "/opt/mgx/site/web app tidb.php css " ]; result "paths are the same as on a standard site" $? new
  wp new 'su -s /bin/sh www-data -c "echo x >/var/www/html/app/uploads/ok" && ! su -s /bin/sh www-data -c "echo x >>/var/www/html/index.php || echo x >/var/www/html/app/plugins/p/x || echo x >/opt/mgx/site/config/x"'; result "PHP can write to uploads only" $? new
  wp new '[ -n "$(find /opt/mgx/site/web/app/plugins/p/p.css -mmin -5)" ]'; result "unpacked files get the current time" $? new
  docker exec "$ID-new-pi" sh -c 'rsync -a wp::wordpress/ /tmp/copy/' && [ "$(pi new 'cd /tmp/copy; ls -A | tr "\n" " "; cat wp-content/plugins/p/p.css')" = "app index.php wp wp-content css" ]; result "nginx gets the web folder and nothing else" $? new; }
t_empty() { prepare empty "mkdir $B"; allow empty; start empty bedrock; within 30 running empty && within 10 pi empty "test -f $B/.mgx-backup"; result "an empty backup folder counts as a new site" $? empty; }
t_restore() { prepare restore "mkdir -p $B/2026/12; echo photo >$B/2026/12/photo.jpg; touch $B/.mgx-backup; echo '<?php evil' | tee $B/evil.php $B/2026/x.PHP $B/x.phtml >/dev/null; mkdir -p $B/config; echo '<?php' >$B/config/application.php"; allow restore
  start restore bedrock; within 30 running restore; [ "$(wp restore 'cat /var/www/html/app/uploads/2026/12/photo.jpg; stat -c %U /var/www/html/wp-content/uploads/2026/12/photo.jpg' | tr '\n' ' ')" = "photo www-data " ]; result "a backup is restored" $? restore
  running restore && [ -z "$(wp restore 'find -L /var/www/html/app/uploads -type f | grep -iE "ph(p|tml)$|mgx-backup"')" ]; result "a restore brings back no code" $? restore
  running restore && [ "$(docker logs "$ID-restore-wp" 2>&1 | wc -l)" -le 12 ]; result "a start logs a summary, not every file" $? restore
  log() { docker logs "$ID-restore-wp" 2>&1 | tail -n +"$((FROM + 1))"; }; mark() { FROM=$(docker logs "$ID-restore-wp" 2>&1 | wc -l); }
  sleep 2; mark; for i in 1 2 3; do docker exec "$ID-restore-pi" rsync -a wp::wordpress/ /tmp/copy/ >/dev/null 2>&1; sleep 2; done; running restore && [ -z "$(log)" ]; result "an idle site logs nothing" $? restore
  logins() { docker logs "$ID-restore-pi" 2>&1 | grep -c 'Accepted publickey'; }; local n; n=$(logins); sleep 20; n=$(($(logins) - n)); [ "$n" -le 1 ]; result "an idle site logs in to the backup host once a minute at most ($n in 20 s)" $? restore
  mark; wp restore 'cd /var/www/html/app/uploads; echo new >new.jpg; echo "<?php" >shell.php; rm 2026/12/photo.jpg'; within 15 pi restore "test -f $B/new.jpg && test ! -f $B/2026/12/photo.jpg"; result "changes and deletions reach the backup" $? restore
  sleep 2; log | grep -q 'new\.jpg' && log | grep -q 'delet.*photo\.jpg'; result "they are logged" $? restore
  running restore && pi restore "test ! -e $B/shell.php && test -f $B/.mgx-backup"; result "PHP files stay out of the backup, and the marker stays" $? restore
  # Files that come and go while rsync runs, as the lock files of Gutenverse do
  # until a copy has met one: not every copy does. After a minute the test gives up and fails
  mark; wp restore 'cd /var/www/html/app/uploads; mkdir l; e=$(($(date +%s) + 60)); while [ ! -e /tmp/enough ] && [ $(date +%s) -lt $e ]; do for i in $(seq 200); do echo x >l/$i.lock; done; rm l/*; done; echo end >l/end.jpg' &
  local churn=$!; met() { log | grep -q vanished; }; within 60 met; wp restore 'touch /tmp/enough'; wait $churn
  within 15 pi restore "test -f $B/l/end.jpg"; result "the backup goes on after files vanished during a copy" $? restore
  log >"$T/vanish.log"; grep -q 'vanished' "$T/vanish.log" && ! grep -q ERROR "$T/vanish.log"; result "a file that vanished during a copy is named, but is no error" $? restore
  mark; pi restore 'mv /home/backup/.ssh/authorized_keys /tmp/keys'; wp restore 'echo late >/var/www/html/app/uploads/late.jpg'; sleep 8; log | grep -qE 'ERROR.*backup.*rsync exit [0-9]+'; result "a failed copy logs an error" $? restore
  pi restore 'mv /tmp/keys /home/backup/.ssh/authorized_keys'; within 12 pi restore "test -f $B/late.jpg"; result "an upload that could not be copied is copied when the host is back" $? restore; }
SOME="mkdir -p $B/wp-content/uploads; echo '<?php' >$B/wp-config.php; echo photo >$B/wp-content/uploads/photo.jpg"
t_checksum() { prepare checksum "mkdir $B; touch $B/.mgx-backup; echo a >$B/a.jpg"; allow checksum; start checksum bedrock -e SITE_SHA256=$SUM; stopped checksum checksum; result "a wrong checksum stops the start" $? checksum; }
t_denied() { prepare denied "mkdir $B; touch $B/.mgx-backup; echo a >$B/a.jpg"; start denied bedrock; stopped denied "after 6 attempts"; result "an unreachable backup host stops the start" $? denied; }
t_nobundle() { prepare nobundle "rm $R/*"; allow nobundle; start nobundle bedrock; stopped nobundle "site-1.0.0.tar.gz"; result "a missing bundle stops the start and is named" $? nobundle; }
t_nomarker() { prepare nomarker "$SOME"; allow nomarker; start nomarker bedrock; stopped nomarker "marker"; result "Bedrock refuses the backup of a standard site" $? nomarker; }
t_std-marker() { prepare std-marker "mkdir -p $B/2026; echo a >$B/2026/a.jpg; touch $B/.mgx-backup"; allow std-marker; start std-marker standard; stopped std-marker "Bedrock"; result "a standard site refuses the backup of a Bedrock site" $? std-marker; }
t_std-unknown() { prepare std-unknown "mkdir -p $B/2026; echo a >$B/2026/a.jpg"; allow std-unknown; start std-unknown standard; stopped std-unknown "wp-config.php"; result "a standard site refuses a folder it does not know" $? std-unknown; }

for c in render $CASES; do "t_$c" >"$T/$c.out" 2>&1 & done; wait
cat "$T"/*.out; echo "$(cat "$T"/*.out | grep -c '^ok') of 31 passed"; ! grep -q '^FAIL' "$T"/*.out && [ "$(cat "$T"/*.out | grep -c '^ok')" = 31 ]
