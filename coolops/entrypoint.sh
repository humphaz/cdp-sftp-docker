#!/bin/bash
set -euo pipefail
umask 077
config=/run/secrets/accounts
test -f "$config"
# This image has no baked host keys. Every instance owns its persistent key volume.
mkdir -p /data/hostkeys /data/sftp /etc/ssh/authorized_keys /run/sshd
chown root:root /data /data/hostkeys /data/sftp /etc/ssh/authorized_keys
chmod 755 /data /data/sftp /etc/ssh/authorized_keys
chmod 700 /data/hostkeys
if [ ! -s /data/hostkeys/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N '' -f /data/hostkeys/ssh_host_ed25519_key
fi
chmod 600 /data/hostkeys/ssh_host_ed25519_key
groupadd --system -f coolops-sftp
sftp_group=$(getent group coolops-sftp)
IFS=: read -r _ _ sftp_gid _ <<<"$sftp_group"
declare -A enabled_accounts=()
jq -e '.version == 1 and (.users | type == "array")' "$config" >/dev/null
while IFS= read -r row; do
    user=$(jq -r '.user' <<<"$row")
    uid=$(jq -r '.uid' <<<"$row")
    gid=$(jq -r '.gid' <<<"$row")
    [[ "$user" =~ ^[a-z][a-z0-9_-]{0,31}$ && "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]]
    (( uid >= 1000 && uid <= 60000 && gid >= 1000 && gid <= 60000 ))
    if [[ -n "${enabled_accounts[$user]:-}" ]]; then
        echo 'Duplicate enabled SFTP account in the commissioned configuration.' >&2
        exit 1
    fi
    enabled_accounts[$user]=1
    # A container restart retains the Unix accounts created on its first start.
    if account=$(getent passwd "$user"); then
        IFS=: read -r _ _ account_uid account_gid _ account_home account_shell <<<"$account"
        if [[ "$account_uid" != "$uid" || "$account_gid" != "$gid" || "$account_home" != /site ||
              "$account_shell" != /usr/sbin/nologin || "$(id -G "$user")" != "$gid $sftp_gid" ]]; then
            echo 'An existing Unix account does not match its commissioned SFTP identity.' >&2
            exit 1
        fi
    else
        getent group "$gid" >/dev/null || groupadd -g "$gid" "site-$gid"
        useradd -M -u "$uid" -g "$gid" -G coolops-sftp -d /site -s /usr/sbin/nologin "$user"
    fi
    hash=$(jq -r '.passwordHash // "!"' <<<"$row")
    [[ "$hash" == '!' || "$hash" =~ ^\$6\$[A-Za-z0-9./]+\$[A-Za-z0-9./]+$ ]]
    # An unlocked account is required for SSH public-key authentication too.
    # '*' is an impossible password hash while allowing public-key authentication.
    [ "$hash" != '!' ] || hash='*'
    usermod -p "$hash" "$user"
    mkdir -p "/data/sftp/$user"
    chown root:root "/data/sftp/$user"
    chmod 755 "/data/sftp/$user"
    test -d "/data/sftp/$user/site"
    jq -r '.keys[]' <<<"$row" >"/etc/ssh/authorized_keys/$user"
    chmod 644 "/etc/ssh/authorized_keys/$user"
done < <(jq -c '.users[] | select(.enabled == true)' "$config")
sftp_group=$(getent group coolops-sftp)
IFS=: read -r _ _ _ members <<<"$sftp_group"
IFS=, read -ra provisioned_accounts <<<"$members"
for user in "${provisioned_accounts[@]}"; do
    if [[ -z "${enabled_accounts[$user]:-}" ]]; then
        echo 'A previous SFTP account is no longer enabled. Recreate the container from the commissioned configuration.' >&2
        exit 1
    fi
done
/usr/sbin/sshd -t
exec /usr/sbin/sshd -D -e
