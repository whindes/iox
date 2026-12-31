#!/usr/bin/env bash
# Runs the weekly update check of chart wordpress-fpm in the real image, with a real backup host and a
# real Alertmanager whose Slack address is a small web server: what would arrive in Slack is checked.
# Needs docker and helm; about 30 seconds. Usage: tests/wordpress-fpm-update-check-test.sh
set -uo pipefail
cd "$(dirname "$0")/.."
IMAGE=${BEDROCK_IMAGE:-whindes/mgx-wordpress:1.0.0a}; AM=quay.io/prometheus/alertmanager:v0.35.1
ID="iox-updates-$$"; T=$(mktemp -d); R=/opt/wp_rsync/releases; FAILED=0
cleanup() { docker rm -fv "$ID-pi" "$ID-am" "$ID-slack" $(for c in old current down broken; do echo "$ID-$c"; done) >/dev/null 2>&1; docker network rm "$ID" >/dev/null 2>&1; docker rmi -f "$ID" >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT
result() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1${3:+ ($(echo "$3" | tail -4 | cut -c1-400 | tr '\n' '|'))}"; FAILED=1; fi; }

KEYSET=""; for k in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do KEYSET="$KEYSET --set secrets.wpKeys.$k=v"; done
render() { helm template t charts/wordpress-fpm --namespace site-a --set externalSecrets.enabled=false --set layout=bedrock --set bedrock.home=https://wpx.example.test --set bedrock.release=x-1.0.0 --set-string bedrock.sha256=$(printf '%064d' 7) --set bedrock.releasesSource=b@pi:$R $KEYSET "$@" 2>&1; }
job() { awk '/^kind: CronJob/{p=1} /^---/{p=0} p'; }
render >"$T/off"; render --set updateCheck.enabled=true >"$T/on"
[ -z "$(job <"$T/off")" ]; result "there is no job unless it is switched on" $?
j=$(job <"$T/on"); echo "$j" | grep -q 'schedule: "0 8 \* \* 1"' && echo "$j" | grep -q 'concurrencyPolicy: Forbid' && echo "$j" | grep -q 'ttlSecondsAfterFinished:'; result "it runs weekly and a failed run is cleared away" $? "$j"
[ -z "$(echo "$j" | grep -E 'DB_|_KEY$|_SALT$')" ] && [ -n "$j" ]; result "it gets no database password and no login key" $?
out=$(helm template t charts/wordpress-fpm --set updateCheck.enabled=true 2>&1); [ $? -ne 0 ] && echo "$out" | grep -q updateCheck; result "it is refused for a standard site" $? "$out"
awk '/^  mgx-update-check.sh: \|/{p=1;next} p&&/^(  [^ ]|[^ ]|---)/{p=0} p{sub(/^    /,"");print}' "$T/on" >"$T/check.sh"; chmod 755 "$T/check.sh"
[ -s "$T/check.sh" ]; result "the script is in the ConfigMap" $?; [ -s "$T/check.sh" ] || exit 1

ssh-keygen -q -t ed25519 -N '' -f "$T/key"
docker build -q -t "$ID" - >/dev/null <<D || exit 1
FROM alpine:3.25.1
RUN apk add --no-cache openssh-server rsync && ssh-keygen -A && adduser -D b && sed -i 's/^b:!/b:*/' /etc/shadow && mkdir -p $R /home/b/.ssh && echo '$(cat "$T/key.pub")' >/home/b/.ssh/authorized_keys && chown -R b /home/b && chmod 600 /home/b/.ssh/authorized_keys
CMD ["/usr/sbin/sshd", "-D", "-e", "-o", "PerSourcePenalties=no"]
D
cat >"$T/am.yml" <<'E'
route: {receiver: slack, group_by: [namespace, alertname], group_wait: 1s, group_interval: 1s, repeat_interval: 4h}
receivers: [{name: slack, slack_configs: [{api_url: "http://slack:8080/hook", channel: "#alerts", send_resolved: true}]}]
E
echo '<?php file_put_contents("/tmp/got", file_get_contents("php://input")."\n", FILE_APPEND); echo "ok";' >"$T/hook.php"
docker network create "$ID" >/dev/null
docker run -d --name "$ID-pi" --network "$ID" --network-alias pi "$ID" >/dev/null
docker run -d --name "$ID-slack" --network "$ID" --network-alias slack -v "$T/hook.php:/hook.php:ro" "$IMAGE" php -S 0.0.0.0:8080 /hook.php >/dev/null
docker run -d --name "$ID-am" --network "$ID" --network-alias am -v "$T/am.yml:/am.yml:ro" "$AM" --config.file=/am.yml --cluster.listen-address= >/dev/null

# Two bundles with a package list of their own, so the result does not depend on the internet
bundle() { # <name> <installed version> <package list reachable: yes|no>
  mkdir -p "$T/$1-1.0.0"; ( cd "$T/$1-1.0.0" && python3 -I - "$2" "$3" <<'P'
import json, sys
v, ok = sys.argv[1:]
def pkg(n, ver): return {"name": n, "version": ver, "type": "metapackage"}
repo = [{"type": "package", "package": [pkg("wp-plugin/forms", "1.2.0"), pkg("wp-plugin/forms", "2.0.1"), pkg("wp-theme/plain", "3.0.0")],
  "security-advisories": {"wp-plugin/forms": [{"advisoryId": "TEST-1", "packageName": "wp-plugin/forms", "affectedVersions": "<2.0", "title": "a hole", "cve": "CVE-2026-0001", "link": None, "reportedAt": "2026-01-01 00:00:00", "sources": [{"name": "test", "remoteId": "TEST-1"}]}]}}, {"packagist.org": False}]
if ok == "no": repo.insert(0, {"type": "composer", "url": "https://list.example.invalid"})
json.dump({"name": "mgx/x", "repositories": repo, "require": {"wp-plugin/forms": "*", "wp-theme/plain": "*"}}, open("composer.json", "w"))
json.dump({"content-hash": "0"*32, "packages": [pkg("wp-plugin/forms", v), pkg("wp-theme/plain", "3.0.0")], "packages-dev": [], "aliases": [], "minimum-stability": "stable", "stability-flags": {}, "prefer-stable": False, "prefer-lowest": False, "platform": {}, "platform-dev": {}}, open("composer.lock", "w"))
P
  ); tar czf "$T/$1.tgz" --exclude '._*' -C "$T" "$1-1.0.0"; docker cp -q "$T/$1.tgz" "$ID-pi:$R/$1-1.0.0.tar.gz"; docker exec "$ID-pi" chmod 644 "$R/$1-1.0.0.tar.gz"; }
bundle old 1.2.0 yes; bundle current 2.0.1 yes; bundle broken 1.2.0 no
run() { # <case> <bundle> <alertmanager>
  docker create --name "$ID-$1" --network "$ID" -e RSYNC_SSH_KEY_PATH=/key -e RSYNC_BACKUP_HOST=pi -e SITE_RELEASE="$2-1.0.0" -e SITE_SHA256="$(shasum -a 256 "$T/$2.tgz" | cut -d' ' -f1)" -e SITE_RELEASES_SOURCE="b@pi:$R" \
    -e WP_HOME=https://wpx.example.test -e NAMESPACE=site-a -e ALERTMANAGER_URL="$3" "$IMAGE" /check.sh >/dev/null
  docker cp -q "$T/check.sh" "$ID-$1:/check.sh"; docker cp -q "$T/key" "$ID-$1:/key"; docker start -a "$ID-$1" >"$T/$1.log" 2>&1; echo $? >"$T/$1.rc"; }
slack() { docker exec "$ID-slack" cat /tmp/got 2>/dev/null; }

run current current http://am:9093; sleep 3
[ "$(cat "$T/current.rc")" = 0 ] && [ -z "$(slack)" ] && grep -q "current" "$T/current.log"; result "nothing is sent when every package is current" $? "$(cat "$T/current.log")"
run down old http://nobody.invalid:9093 & run broken broken http://am:9093 & run old old http://am:9093 & wait; sleep 3
[ "$(cat "$T/old.rc")" = 0 ]; result "the check ends well when there are updates" $? "$(cat "$T/old.log")"
n=$(slack | grep -c .); [ "$n" = 1 ]; result "one message reaches Slack" $? "$n messages"
bad=""; for w in SiteUpdatesAvailable wpx.example.test forms 1.2.0 2.0.1; do slack | grep -q -- "$w" || bad="$bad $w"; done; [ -z "$bad" ] && ! slack | grep -q plain; result "it names the site, the package and both versions, and no current package" $? "missing:$bad in $(slack)"
slack | grep -q "CVE-2026-0001"; result "a known security hole is named" $? "$(cat "$T/old.log")"
left=$(docker exec "$ID-am" wget -qO- http://localhost:9093/api/v2/alerts | python3 -I -c 'import json,sys,datetime as d; a=json.load(sys.stdin); print(len(a), round((d.datetime.fromisoformat(a[0]["endsAt"].replace("Z","+00:00"))-d.datetime.now(d.timezone.utc)).total_seconds()/60) if a else 0)')
[ "$left" = "1 60" ] || [ "$left" = "1 59" ]; result "the message ends by itself after an hour, before Alertmanager would repeat it" $? "alerts and minutes left: $left"
[ "$(cat "$T/down.rc")" != 0 ] && [ "$(cat "$T/broken.rc")" != 0 ] && grep -q ERROR "$T/down.log" && grep -q ERROR "$T/broken.log"; result "the job fails when it cannot send or cannot read the package lists" $? "$(cat "$T/down.log" "$T/broken.log")"
exit $FAILED
