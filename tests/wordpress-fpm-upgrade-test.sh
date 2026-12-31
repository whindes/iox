#!/usr/bin/env bash
# Upgrades a release of an older chart to this one on a real Kubernetes, with the Helm that Rancher
# 2.16.0 uses (its shell image), and goes back. Kubernetes refuses "Recreate" as long as the running
# Deployment has rollingUpdate settings, and Helm cannot remove them. So a standard site from before
# chart 1.1.2 needs the command in PATCH once, before its upgrade; the pod keeps running.
# Needs docker and git; about a minute.
# Usage: tests/wordpress-fpm-upgrade-test.sh        FROM=<git tag of the older chart>
set -uo pipefail
cd "$(dirname "$0")/.."
FROM=${FROM:-wordpress-fpm-1.0.8}; K3S=${K3S:-rancher/k3s:v1.36.7-k3s1}; RANCHER=${RANCHER:-rancher/shell:v0.9.1}
N=iox-upgrade-$$; T=$(mktemp -d); failed=0; trap 'docker rm -fv $N $N-helm >/dev/null 2>&1; rm -rf "$T"' EXIT
result() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; tail -3 "$T/log" | cut -c1-300 | sed 's/^/     /'; failed=1; fi; }
mkdir "$T/old" "$T/new"; git archive "$FROM" charts/wordpress-fpm | tar x -C "$T/old" || exit 1; cp -R charts/wordpress-fpm "$T/new/"
docker run -d --name $N --privileged "$K3S" server --disable traefik,metrics-server,servicelb,local-storage >/dev/null
k() { docker exec $N kubectl "$@"; }
for i in $(seq 90); do k get sa default >/dev/null 2>&1 && break; sleep 1; done
docker cp -q $N:/etc/rancher/k3s/k3s.yaml "$T/kubeconfig" && chmod 644 "$T/kubeconfig"
docker run -d --name $N-helm --network container:$N -v "$T:/t:ro" -e KUBECONFIG=/t/kubeconfig --entrypoint sleep "$RANCHER" 600 >/dev/null
helm3() { docker exec $N-helm helm "$@" >"$T/log" 2>&1; }
strategy() { k get deploy mgx-api-wordpress-fpm -o jsonpath='{.spec.strategy.type}{.spec.strategy.rollingUpdate}'; }

helm3 install mgx-api /t/old/charts/wordpress-fpm --set externalSecrets.enabled=false; result "$FROM can be installed" $?
PATCH='{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'
pods() { k get pods -l app.kubernetes.io/name=wordpress-fpm -o jsonpath='{.items[*].metadata.uid}'; }
for i in $(seq 20); do [ -n "$(pods)" ] && break; sleep 1; done; before=$(pods)
k patch deploy mgx-api-wordpress-fpm --type=merge -p "$PATCH" >"$T/log" 2>&1; sleep 5; [ -n "$before" ] && [ "$(pods)" = "$before" ]; result "the command before the upgrade leaves the pod alone" $?
helm3 upgrade mgx-api /t/new/wordpress-fpm --set externalSecrets.enabled=false; result "Kubernetes accepts the upgrade to this chart" $?
[ "$(strategy)" = Recreate ]; result "afterwards no two pods run at once" $?
helm3 upgrade mgx-api /t/new/wordpress-fpm --set externalSecrets.enabled=false --set replicaCount=0 && [ "$(strategy)" = Recreate ]; result "a later upgrade works as well" $?
helm3 upgrade mgx-api /t/old/charts/wordpress-fpm --set externalSecrets.enabled=false; result "the older chart can be put back" $?
k get deploy mgx-api-wordpress-fpm -o jsonpath='     strategy after going back: {.spec.strategy}{"\n"}'
exit $failed
