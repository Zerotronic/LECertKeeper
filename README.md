# cert-renew.sh

Certbot renewal wrapper for Pound's TLS certificate bundles on FreeBSD.
One script with three modes that plug into `certbot renew` as hooks, so the
renewal, the bundle rebuild and the Pound restart happen in the right order.

## What it does

| Mode | Role | What it does |
|------|------|--------------|
| `renew` | cron entry point | prints a dated `=== cert-renew: … ===` banner, then `exec`s `certbot renew` with the three hook flags below. Runs on every tick, including no-op ones, so every log block is dated. Takes no lock. |
| `deploy` | `--deploy-hook` | for each hostname: if the live cert's mtime differs from the last-deployed stamp, concatenates `fullchain.pem` + `privkey.pem` into the Pound bundle (temp file in the same dir, mode 0600, atomic `mv`), writes the stamp; then `apachectl graceful`. No-op when nothing changed. |
| `start` | `--post-hook` | brings Pound back up (`service pound start`) and polls `service pound status` up to 5 times, 5 s apart. Exits 0 straight away if Pound is already running. |

The `--pre-hook 'service pound stop'` is passed separately by `renew`: the
lineages use the standalone authenticator, which needs port 80 free during
validation.

Paths are set at the top of the script; hostnames and bundle names are in the
`deploy_one` calls in `do_deploy`:

- `LE_DIR` — certbot's live directory (`/usr/local/etc/letsencrypt/live`)
- `SSL_DIR` — where the bundles and `.stamp` files live (`/usr/local/etc/apache24/ssl`)
- `LOCK` — `/var/run/pound-cert-deploy.lock`, held by `deploy`/`start` only
- each `deploy_one` call maps one hostname to its bundle file

## Requirements

FreeBSD userspace: `stat -f %m`, `lockf -t`, `mktemp`, `service`, `apachectl`.
Ports:

```sh
pkg install certbot www/pound www/apache24
```

Certbot must own the lineages under `$LE_DIR` and have already issued them
once; Pound and Apache must be set up to read the bundle files.

## Install

```sh
mkdir -p /scripts
install -m 750 -o root -g wheel cert-renew.sh /scripts/cert-renew.sh
```

## Configure

1. Edit the hostnames and bundle paths in `do_deploy` (the `deploy_one` calls)
   and the `LE_DIR` / `SSL_DIR` / `LOCK` variables if your layout differs.
2. Put the lineages' deploy/start hooks under this script — do not also set
   `--deploy-hook` in the renewal `.conf` files, or they will run twice.
3. Add the cron entry (root):

```cron
5 0,12 * * *   /scripts/cert-renew.sh renew >> /var/log/cert-renew.log 2>&1
```

The file only runs as a hook target from `certbot renew`, so do not invoke
`deploy` or `start` from cron yourself.

### Adding another FQDN

1. Add a `deploy_one` line in `do_deploy`, capturing its exit status:

   ```sh
   deploy_one your.third.fqdn "$SSL_DIR/your-third-pound-cert-and-key.pem"
   r3=$?
   ```

2. Add that variable to the failure test, e.g.
   `if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ] || [ "$r3" -ne 0 ]; then`.
3. Make sure the lineage exists under `$LE_DIR/<fqdn>/` and Pound's
   configuration points at the bundle path in that `deploy_one` call.

## newsyslog (log rotation)

FreeBSD's default `/etc/newsyslog.conf` includes
`/usr/local/etc/newsyslog.conf.d/*.conf`:

```sh
mkdir -p /usr/local/etc/newsyslog.conf.d
cat > /usr/local/etc/newsyslog.conf.d/cert-renew.conf <<'EOF'
# cert-renew.log — certbot renew output
/var/log/cert-renew.log  root:wheel  644  7  100  *  JCNB
EOF
```

Fields: `logfile [owner:group] mode count size(KB) when flags`

- `7` — keep 7 archives
- `100` — rotate once the file reaches 100 KB
- `*` — no time-based rotation, size only
- `J` — bzip2 the archive
- `C` — create the log file if missing (only acts under `newsyslog -C`; the
  default cron job does not pass `-C`, and the cron redirection creates the
  file on first write anyway)
- `N` — no process to signal (not written by syslogd)
- `B` — no "logfile turned over" banner on rotation

Verify without rotating, and force one rotation:

```sh
newsyslog -nv | grep cert-renew
newsyslog -Fv /var/log/cert-renew.log
```

## Testing

```sh
# dry run: certbot reports what it would do, no hooks are run on a no-op tick
certbot renew --dry-run

# a tick exactly as cron runs it
env -i HOME=/root SHELL=/bin/sh PATH=/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/sh -c '/scripts/cert-renew.sh renew >> /var/log/cert-renew.log 2>&1'

grep '^=== cert-renew:' /var/log/cert-renew.log   # every tick, dated
tail -100 /var/log/cert-renew.log                 # last block in full
```
