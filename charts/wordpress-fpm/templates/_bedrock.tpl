{{/*
Layout "bedrock": the code comes from a bundle on the backup host, checked by its checksum; only the
uploads are backed up. The paths are the same as on a standard site: /var/www/html is a link to the
web folder of the bundle, and wp-content in it a link to app.
*/}}

{{- define "wordpress-fpm.wpKeys" -}}
AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT
{{- end }}

{{/* Names what is wrong, never a value */}}
{{- define "wordpress-fpm.validate" -}}
{{- if eq .Values.layout "bedrock" }}
{{- range $name := list "release" "sha256" "releasesSource" "home" }}
{{- if not (index $.Values.bedrock $name) }}{{ fail (printf "layout bedrock needs bedrock.%s" $name) }}{{ end }}
{{- end }}
{{- if not (regexMatch "^[0-9a-f]{64}$" (toString .Values.bedrock.sha256)) }}{{ fail "bedrock.sha256 must be the 64 characters of a SHA-256 checksum" }}{{ end }}
{{- if not .Values.externalSecrets.enabled }}
{{- range $name := splitList " " (include "wordpress-fpm.wpKeys" .) }}
{{- if not (index $.Values.secrets.wpKeys $name) }}{{ fail (printf "layout bedrock needs secrets.wpKeys.%s" $name) }}{{ end }}
{{- end }}
{{- end }}
{{- else if eq .Values.layout "standard" }}
{{- if .Values.updateCheck.enabled }}{{ fail "updateCheck.enabled needs layout bedrock: a standard site is updated in its admin screen" }}{{ end }}
{{- if or .Values.bedrock.release .Values.bedrock.sha256 }}{{ fail "layout standard does not use a bundle: remove bedrock.release and bedrock.sha256, or set layout to bedrock" }}{{ end }}
{{- else }}{{ fail (printf "layout must be standard or bedrock, not %q" .Values.layout) }}
{{- end }}
{{- end }}

{{/* SSH to the backup host, and the bundle in ${BUNDLE}, checked. Ends with an error otherwise. */}}
{{- define "wordpress-fpm.fetchBundle" -}}
mkdir -p /root/.ssh && chmod 700 /root/.ssh
chmod 600 ${RSYNC_SSH_KEY_PATH} 2>/dev/null || true
attempt=1
until ssh-keyscan -H ${RSYNC_BACKUP_HOST} >> /root/.ssh/known_hosts 2>/dev/null; do
     if [ ${attempt} -ge 6 ]; then
          echo "ERROR: the backup host ${RSYNC_BACKUP_HOST} does not answer after 6 attempts."
          exit 1
     fi
     attempt=$((attempt + 1))
     sleep 5
done

BUNDLE=/tmp/${SITE_RELEASE}.tar.gz
attempt=1
until reason=$(rsync --timeout=60 -e "ssh -i ${RSYNC_SSH_KEY_PATH} -o ConnectTimeout=10" ${SITE_RELEASES_SOURCE}/${SITE_RELEASE}.tar.gz ${BUNDLE} 2>&1); do
     if echo "${reason}" | grep "No such file or directory" >/dev/null; then
          echo "ERROR: ${SITE_RELEASES_SOURCE}/${SITE_RELEASE}.tar.gz does not exist."
          exit 1
     fi
     if [ ${attempt} -ge 6 ]; then
          echo "ERROR: cannot fetch ${SITE_RELEASE}.tar.gz after 6 attempts: $(echo "${reason}" | tail -1)"
          exit 1
     fi
     attempt=$((attempt + 1))
     sleep 5
done
if ! echo "${SITE_SHA256}  ${BUNDLE}" | sha256sum -c -s; then
     echo "ERROR: the checksum of ${SITE_RELEASE}.tar.gz is not the one in the configuration. Not using it."
     exit 1
fi
{{- end }}

{{- define "wordpress-fpm.bedrockScript" -}}
#!/bin/bash

set -euo pipefail
umask 022
cd /

# The same folder for every bundle: plugins store its path in the database
SITE=/opt/mgx/site
UPLOADS=${SITE}/web/app/uploads
# Code never enters or leaves the backup, and the marker exists only there
SKIP=(--exclude='*.[pP][hH][pP]*' --exclude='*.[pP][hH][tT]*' --exclude='*.[pP][hH][aA][rR]' --exclude="/${REMOTE_FILE_CHECK}")

{{ include "wordpress-fpm.fetchBundle" . }}

# With the current time on every file (m): nginx copies with --update and would otherwise keep its
# newer files after a change to an older bundle
mkdir -p ${SITE}
tar xzmf ${BUNDLE} -C ${SITE} --strip-components=1
rm ${BUNDLE}
mkdir -p ${UPLOADS} ${SITE}/web/app/mu-plugins
if [ -d /opt/mgx-mu-plugins ]; then
     cp /opt/mgx-mu-plugins/*.php ${SITE}/web/app/mu-plugins/
fi

{{ include "wordpress-fpm.readBackup" . }}

if [ "${NEW_SITE}" = no ]; then
     rsync -az "${SKIP[@]}" -e "ssh -i ${RSYNC_SSH_KEY_PATH}" ${RSYNC_BACKUP_SOURCE}/ ${UPLOADS}/
     echo "Restored $(find ${UPLOADS} -type f | wc -l) uploaded files."
else
     # The marker goes first: without it the next start would refuse a half-finished backup
     echo "Uploads of a Bedrock site (chart wordpress-fpm)" > /tmp/${REMOTE_FILE_CHECK}
     rsync -e "ssh -i ${RSYNC_SSH_KEY_PATH}" /tmp/${REMOTE_FILE_CHECK} ${RSYNC_BACKUP_SOURCE}/
     echo "New site: the backup folder was missing or empty."
fi
chown -R www-data:www-data ${UPLOADS}

rm -rf /var/www/html
ln -s ${SITE}/web /var/www/html

{{ include "wordpress-fpm.rsyncConf" . }}

{{ include "wordpress-fpm.rsyncDaemon" . }}

# One line per changed or deleted file, nothing when there is no change. Every failed copy is an error.
backup() {
     rsync --delete --partial --out-format='%i %n%L' -az "${SKIP[@]}" -e "ssh -i ${RSYNC_SSH_KEY_PATH}" ${UPLOADS}/ ${RSYNC_BACKUP_SOURCE} || {
          local status=$?
          # 24: a file was deleted during the copy. rsync names it, copies all others, and the next copy is complete
          [ ${status} -eq 24 ] || echo "ERROR: copying the files to the backup failed (rsync exit ${status})" >&2
     }
}
while true; do backup; sleep 1; done &

echo "Starting ${SITE_RELEASE}."
exec tini -- php-fpm
{{- end }}

{{/* Compares the lock file in the bundle with the newest versions; one Alertmanager alert if there are any */}}
{{- define "wordpress-fpm.updateCheckScript" -}}
#!/bin/bash

set -euo pipefail
cd /tmp
export COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_NO_INTERACTION=1 COMPOSER_HOME=/tmp/composer

{{ include "wordpress-fpm.fetchBundle" . }}
tar xzf ${BUNDLE} ${SITE_RELEASE}/composer.json ${SITE_RELEASE}/composer.lock
cd ${SITE_RELEASE}

if ! composer outdated --direct --locked --no-dev --format=json >/tmp/outdated.json 2>/tmp/outdated.log; then
     echo "ERROR: cannot read the newest versions: $(grep -v '^$' /tmp/outdated.log | tail -3 | tr '\n' ' ')"
     exit 1
fi
# Covers PHP libraries from Packagist. WP Packages publishes no security data for plugins and themes.
# Its exit code says what it found; only a missing answer is an error.
composer audit --locked --no-dev --abandoned=ignore --format=json >/tmp/audit.json 2>/tmp/audit.log || true

cat <<'PHP' >/tmp/report.php
<?php
$fail = static function (string $why): never { echo "ERROR: {$why}\n"; exit(1); };
$outdated = json_decode(file_get_contents('/tmp/outdated.json'), true);
$audit = json_decode(file_get_contents('/tmp/audit.json'), true);
if (!isset($outdated['locked'])) { $fail('Composer gave no list of versions'); }
if (!isset($audit['advisories'])) { $fail('Composer gave no security report'); }

$short = static fn (string $name): string => $name === 'roots/wordpress' ? 'WordPress' : basename($name);
$updates = $holes = [];
foreach ($outdated['locked'] as $p) {
    if (ltrim($p['version'], 'v') !== ltrim($p['latest'], 'v')) {
        $updates[] = "{$short($p['name'])} {$p['version']} -> {$p['latest']}";
    }
}
foreach ($audit['advisories'] as $name => $list) {
    foreach ($list as $a) { $holes[] = $short($name) . ' ' . ($a['cve'] ?? $a['advisoryId']); }
}
if (!$updates && !$holes) { echo "Every package is current.\n"; exit(0); }

// The Slack title shows labels only, so everything to read is a label. The alert ends after an hour,
// before Alertmanager would send it again (4 hours).
$labels = ['alertname' => 'SiteUpdatesAvailable', 'severity' => 'warning', 'namespace' => getenv('NAMESPACE'), 'site' => parse_url(getenv('WP_HOME'), PHP_URL_HOST)];
if ($updates) { $labels['updates'] = implode(', ', $updates); }
if ($holes) { $labels['security'] = implode(', ', $holes); }
$alert = [['labels' => $labels, 'annotations' => ['summary' => 'Build a new bundle, see the runbook'], 'startsAt' => gmdate('Y-m-d\TH:i:s\Z'), 'endsAt' => gmdate('Y-m-d\TH:i:s\Z', time() + 3600)]];
$c = curl_init(getenv('ALERTMANAGER_URL') . '/api/v2/alerts');
curl_setopt_array($c, [CURLOPT_POSTFIELDS => json_encode($alert), CURLOPT_HTTPHEADER => ['Content-Type: application/json'], CURLOPT_RETURNTRANSFER => true, CURLOPT_TIMEOUT => 20]);
curl_exec($c);
if (curl_getinfo($c, CURLINFO_RESPONSE_CODE) !== 200) { $fail('Alertmanager did not take the message: ' . (curl_error($c) ?: 'HTTP ' . curl_getinfo($c, CURLINFO_RESPONSE_CODE))); }
echo implode("\n", array_merge($updates, $holes)), "\nReported to Alertmanager.\n";
PHP
php /tmp/report.php
{{- end }}
