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

{{/* Copies a folder to the backup host. For scripts with their own rsync options in OPTIONS. */}}
{{- define "wordpress-fpm.backup" -}}
# A login at the backup host costs about 20 times as much processor time as looking for changed files
# here. COPIED holds the start of the last complete copy of the uploads, less a second, because find
# compares whole seconds. After a failed copy it stays as it is, so the next look copies again.
COPIED=/tmp/mgx-uploads-copied
uploads_changed() { [ ! -e ${COPIED} ] || [ -n "$(find ${UPLOADS} -newer ${COPIED} -print -quit)" ]; }

# One line per changed or deleted file, nothing when there is no change. Every failed copy is an error.
backup() { # <folder with a slash at the end> <its place in the backup> <prefix for the log>
     local status=0
     touch -d @$((EPOCHSECONDS - 1)) ${COPIED}.next || true # must never end the loop; without it every look copies
     rsync --delete --partial --out-format="%i ${3:-}%n%L" "${OPTIONS[@]}" -e "ssh -i ${RSYNC_SSH_KEY_PATH}" "${1}" "${2}" || status=$?
     case ${status} in
          0) mv ${COPIED}.next ${COPIED} || true ;;
          24) ;; # a file was deleted during the copy. rsync names it, copies all others, and the next copy is complete
          *) echo "ERROR: copying the files to the backup failed (rsync exit ${status})" >&2 ;;
     esac
}
{{- end }}
