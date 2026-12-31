{{/*
Parts of the start scripts that both layouts share. Plain shell, included with nindent 4.
*/}}

{{/* Reads the backup folder. Sets NEW_SITE to yes or no, or ends the start. */}}
{{- define "wordpress-fpm.readBackup" -}}
# Only a folder that does not exist or is empty means a new site. Anything else must stop the start:
# the sync below pushes with --delete and would replace a backup that we could not read or that
# belongs to something else.
attempt=1
while true
do
     status=0
     listing=$(rsync -e "ssh -i ${RSYNC_SSH_KEY_PATH}" --list-only ${RSYNC_BACKUP_SOURCE}/ 2>&1) || status=$?
     [ ${status} -eq 0 ] && break
     if [ ${status} -eq 23 ] && echo "${listing}" | grep -q "No such file or directory"; then
          listing=""
          break
     fi
     if [ ${attempt} -ge 6 ]; then
          echo "ERROR: cannot read the backup (rsync exit ${status}). Not installing, so the backup stays as it is."
          exit 1
     fi
     echo "Cannot read the backup (rsync exit ${status}), attempt ${attempt} of 6. Trying again."
     attempt=$((attempt + 1))
     sleep 5
done

files=$(echo "${listing}" | grep -E '^[-dlspcb]' | grep -v ' \.$' || true)
if echo "${files}" | grep " ${REMOTE_FILE_CHECK}$" >/dev/null; then
     NEW_SITE=no
elif [ -z "${files}" ]; then
     NEW_SITE=yes
else
     echo "ERROR: the backup folder holds files, but not the marker ${REMOTE_FILE_CHECK}. It may belong to a site of the other layout (standard or Bedrock). Not starting, so the backup stays as it is."
     exit 1
fi
{{- end }}

{{- define "wordpress-fpm.rsyncConf" -}}
cat << EOZ > /opt/mgx/rsync.conf
# docker/wordpress/rsyncd.conf
pid file = /var/run/rsyncd.pid
log file = /dev/stdout
uid = www-data
gid = www-data

[wordpress]
path = /var/www/html
comment = WordPress content directory
read only = yes
hosts allow = *
hosts deny = 0.0.0.0/0
use chroot = no
max connections = 10
timeout = 300
dont compress = *.gz *.tgz *.zip *.z *.rpm *.deb *.iso *.bz2 *.tbz
EOZ
{{- end }}

{{- define "wordpress-fpm.rsyncDaemon" -}}
echo "Starting rsync daemon..."
# nginx copies the files every few seconds. Drop the lines of a normal copy, keep all others.
rsync --daemon --config=/opt/mgx/rsync.conf --no-detach 2>&1 |
     awk '!/\] (connect from |rsync allowed access on module |rsync on |building file list$|sent [0-9]+ bytes  received [0-9]+ bytes  total size [0-9]+$)/ {print; fflush()}' &
{{- end }}
