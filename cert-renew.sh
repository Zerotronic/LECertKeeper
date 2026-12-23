#!/bin/sh
# Copyright (c) 2020, Zerotronic
# All rights reserved.
# 
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
# 
# * Redistributions of source code must retain the above copyright notice, this
#   list of conditions and the following disclaimer.
# 
# * Redistributions in binary form must reproduce the above copyright notice,
#   this list of conditions and the following disclaimer in the documentation
#   and/or other materials provided with the distribution.
# 
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
# AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
# IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
# DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
# FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
# DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
# SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
# CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
# OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
# OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
# 
# Certbot hooks for the Pound certificate bundles.
#
#   cert-renew.sh renew    --cron entry point : timestamp the run, run certbot
#                             renew with the two hooks below
#   cert-renew.sh deploy   --deploy-hook : rebuild bundles, reload Apache
#   cert-renew.sh start    --post-hook   : bring Pound back up and wait for it
#
# The --pre-hook "service pound stop" is separate: both lineages use the
# standalone authenticator and need port 80 free during validation.
set -u

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
export PATH
umask 077

LE_DIR=/usr/local/etc/letsencrypt/live
SSL_DIR=/usr/local/etc/apache24/ssl
LOCK=/var/run/pound-cert-deploy.lock

action=${1:-}
case $action in
    renew|deploy|start) ;;
    *) echo "usage: $0 renew|deploy|start" >&2; exit 2 ;;
esac

# Single instance for the hook modes. Both are invoked sequentially by certbot.
# The renew mode must NOT hold this lock: it runs certbot, whose deploy/start
# hooks take the same lock and would fail while the parent still holds it.
if [ "$action" != renew ] && [ -z "${LOCKED:-}" ]; then
    LOCKED=1 exec lockf -t 0 "$LOCK" /bin/sh "$0" "$@"
fi

CHANGED=0

# Rebuild one bundle if its cert differs from the last deployed stamp.
deploy_one() {
    domain=$1
    out=$2
    src="$LE_DIR/$domain"
    stamp="$SSL_DIR/.$domain.stamp"

    mtime=$(stat -f %m "$src/fullchain.pem" 2>/dev/null) || {
        echo "cert-renew: missing $src/fullchain.pem" >&2
        return 1
    }

    if [ "$(cat "$stamp" 2>/dev/null)" = "$mtime" ]; then
        return 0
    fi

    tmp=$(mktemp "$SSL_DIR/.pound-cert.XXXXXX") || return 1
    if ! cat "$src/fullchain.pem" "$src/privkey.pem" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    chmod 600 "$tmp"

    # Same directory -> rename(2) is atomic: never a partial bundle.
    if ! mv -f "$tmp" "$out"; then
        rm -f "$tmp"
        return 1
    fi

    printf '%s\n' "$mtime" > "$stamp"
    CHANGED=1
    return 0
}

do_renew() {
    # One line at the top of each log block, so no-op ticks are dated too
    # (on a no-op tick certbot runs no hooks, i.e. this script's deploy/start
    # modes are never invoked -- the timestamp has to come from here).
    echo "=== cert-renew: $(date '+%Y-%m-%d %H:%M:%S %Z') ==="
    exec /usr/local/bin/certbot renew \
        --pre-hook 'service pound stop' \
        --deploy-hook '/scripts/cert-renew.sh deploy' \
        --post-hook '/scripts/cert-renew.sh start'
}

do_deploy() {
    deploy_one your.fqdn1.here "$SSL_DIR/your-fqdn1-pound-cert-and-key-here.pem"
    r1=$?
    deploy_one your.fqdn2.here "$SSL_DIR/your-fqdn2-pound-cert-and-key-here.pem"
    r2=$?
    # For each extra FQDN: add a deploy_one call with its own rN=$?, and add
    # that variable to the failure test below.

    if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ]; then
        echo "cert-renew: bundle update failed" >&2
        exit 1
    fi
    [ "$CHANGED" -eq 0 ] && exit 0

    apachectl graceful || echo "cert-renew: apachectl graceful failed" >&2
    exit 0
}

do_start() {
    # Already running (e.g. manual invocation, or pre-hook never fired).
    if service pound status >/dev/null 2>&1; then
        exit 0
    fi

    count=1
    while :; do
        service pound start
        if service pound status >/dev/null 2>&1; then
            exit 0
        fi
        if [ "$count" -ge 5 ]; then
            echo "cert-renew: pound failed to start after $count attempts" >&2
            exit 1
        fi
        echo "cert-renew: pound not up, retrying in 5s" >&2
        count=$((count + 1))
        sleep 5
    done
}

case $action in
    renew)  do_renew  ;;
    deploy) do_deploy ;;
    start)  do_start  ;;
esac
