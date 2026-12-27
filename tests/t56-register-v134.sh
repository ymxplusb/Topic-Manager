#!/usr/bin/env bash
# =============================================================================
# t56 — v1.3.4: the register's open correctness items.
#
#   REG-0023  two workers saving at once must both be kept
#   REG-0039  a certificate replacement either completes (files and profile)
#             or leaves the previous ones byte-identical
#   REG-0024  the audit export is read in pages, never as one list
#   REG-0052  a host rule forwarding to the same collector must not deliver
#             each audit record twice
#   REG-0034  install.sh --offline refuses an incomplete bundle and never
#             probes the network
#
# Copyright (c) 2025-2026 James Rodman. All Rights Reserved.
# =============================================================================
set -uo pipefail
. "${TM_TESTS_DIR:-$(cd "$(dirname "$0")" && pwd)}/lib/harness.sh"
. "${TM_TESTS_DIR}/lib/apply_fixture.sh"

tm_header "v1.3.4: concurrent saves, certificate replacement, export, syslog, --offline"

PY="$(tm_python)"
[ -n "$PY" ] || tm_die "no python interpreter found"
INSTALL_SH="$(tm_install_sh)"

_line() { grep "^$1=" <<<"$2"; }

# _app <python> — the real application over a scratch store, signed in.
_app() {
    mkdir -p "${TM_TMP}/clusters.d" "${TM_TMP}/certs"
    printf 'server: {secret_key: 0123456789abcdef0123456789abcdef}\naudit: {db_path: %s/tm.db}\nauth: {ldap_server: "ldaps://dc.example.org"}\n' \
        "$TM_TMP" > "${TM_TMP}/config.yaml"
    # `python -c` looks in the current directory BEFORE PYTHONPATH: from the
    # repository root it would test the tree, not the package it was given.
    cd "$TM_TMP" || return 1
    PYTHONPATH="$(tm_py_root)" PYTHONDONTWRITEBYTECODE=1 TM_CONFIG="${TM_TMP}/config.yaml" \
    TM_CLUSTERS_DIR="${TM_TMP}/clusters.d" TM_CLUSTER_CERT_DIR="${TM_TMP}/certs" \
        "$PY" -c "
import datetime, hashlib, json, os, sqlite3, sys, time
from tm import audit, clusters, models
from tm.config import load_config
from tm.app import create_app
app = create_app()
cfg = load_config()
def signed_in(user='admin'):
    cl = app.test_client()
    with cl.session_transaction() as s:
        s['user'] = {'username': user}; s['sid'] = 'sid-' + user
    now = datetime.datetime.now(datetime.timezone.utc)
    d = models.get_db(cfg)
    d.execute('INSERT OR REPLACE INTO sessions VALUES (?,?,?,?,?,?)', ('sid-' + user, user, now.isoformat(), now.isoformat(), (now + datetime.timedelta(hours=1)).isoformat(), 'x'))
    d.commit(); d.close()
    return cl
H = {'Content-Type': 'application/json', 'X-TM-Request': '1'}
def prof(i, **k):
    return json.dumps(dict({'id': i, 'name': i.upper(), 'bootstrap_servers': 'h:9092', 'security_protocol': 'PLAINTEXT'}, **k))
def pem(cn):
    from cryptography import x509
    from cryptography.x509.oid import NameOID
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    key = ec.generate_private_key(ec.SECP256R1())
    n = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])
    t = datetime.datetime.now(datetime.timezone.utc)
    c = (x509.CertificateBuilder().subject_name(n).issuer_name(n).public_key(key.public_key())
         .serial_number(x509.random_serial_number()).not_valid_before(t)
         .not_valid_after(t + datetime.timedelta(days=1)).sign(key, hashes.SHA256()))
    return c.public_bytes(serialization.Encoding.PEM).decode()
def store():
    out = {}
    for d in (clusters.clusters_dir(), clusters.cert_dir()):
        for f in sorted(os.listdir(d)):
            out[f] = hashlib.sha256(open(os.path.join(d, f), 'rb').read()).hexdigest()
    return out
$1" 2>"${TM_TMP}/err" || { cat "${TM_TMP}/err" >&2; return 1; }
}

c_concurrent_saves() {
    local out
    # Eight PROCESSES, as gunicorn's workers are, each widening the window
    # between its read and its save. Every one must still be there.
    out="$(_app "
N = 8
real = clusters.validate
def slow(*a, **k):
    r = real(*a, **k); time.sleep(0.15); return r
clusters.validate = slow
pids = []
for i in range(N):
    pid = os.fork()
    if pid == 0:
        try:
            r = signed_in('u%d' % i).post('/api/clusters', data=prof('c%d' % i), headers=H)
            os._exit(0 if r.status_code == 201 else 1)
        except BaseException:
            os._exit(2)
    pids.append(pid)
print('codes=%s' % sorted(os.waitstatus_to_exitcode(os.waitpid(p, 0)[1]) for p in pids))
clusters.invalidate_cache()
got = clusters.load_clusters()
print('ids=%s' % ','.join(sorted(c['id'] for c in got)))
print('active=%d' % sum(1 for c in got if c['active']))
")" || _tm_afail "the probe failed"
    tm_assert_eq "codes=[0, 0, 0, 0, 0, 0, 0, 0]" "$(_line codes "$out")" "a concurrent save was refused"
    tm_assert_eq "ids=c0,c1,c2,c3,c4,c5,c6,c7" "$(_line ids "$out")" "a concurrent save was lost"
    tm_assert_eq "active=1" "$(_line active "$out")" "not exactly one active profile"
}
tm_case "eight-workers-saving-at-once-lose-nothing" linux,tmapp c_concurrent_saves

c_busy() {
    local out
    out="$(_app "
import fcntl
clusters.LOCK_WAIT_S = 0.3
c = signed_in()
fd = os.open(clusters.clusters_dir(), os.O_RDONLY); fcntl.flock(fd, fcntl.LOCK_EX)
r = c.post('/api/clusters', data=prof('a'), headers=H)
print('busy=%d %s %s' % (r.status_code, r.get_json().get('code'), store()))
os.close(fd)
r = c.post('/api/clusters', data=prof('a'), headers=H)
print('after=%d' % r.status_code)
")" || _tm_afail "the probe failed"
    tm_assert_eq "busy=503 cluster_store_busy {}" "$(_line busy "$out")" "a store that stays locked was not refused cleanly"
    tm_assert_eq "after=201" "$(_line after "$out")" "the lock was not released"
}
tm_case "a-store-locked-too-long-is-a-503-that-changes-nothing" linux,tmapp c_busy

c_certificate_replacement() {
    local out
    out="$(_app "
c = signed_in()
r = c.post('/api/clusters', data=prof('a', security_protocol='SSL', ssl_cafile_pem=pem('one')), headers=H)
print('create=%d %d' % (r.status_code, len(store())))
app.config['PROPAGATE_EXCEPTIONS'] = False
new = prof('a', security_protocol='SSL', ssl_cafile_pem=pem('two'), ssl_certfile_pem=pem('three'))
# The step between the files and the profile fails: before the rename ...
before = store(); real = os.replace
def boom(*a, **k): raise OSError(28, 'No space left on device')
os.replace = boom
r = c.put('/api/clusters/a', data=new, headers=H); os.replace = real
print('nospace=%d %s' % (r.status_code, store() == before))
# ... and a second certificate that does not parse, after the first was written.
r = c.put('/api/clusters/a', data=prof('a', security_protocol='SSL', ssl_cafile_pem=pem('two'), ssl_certfile_pem='junk'), headers=H)
print('junk=%d %s' % (r.status_code, store() == before))
# A failure AFTER the rename: the live profile must still name files that exist.
if hasattr(os, 'O_DIRECTORY'):
    n = {'left': 0}; rf = os.fsync
    def fsync(fd):
        # clusters.d itself, not the certificate directory: past the rename.
        if os.fstat(fd).st_ino == os.stat(clusters.clusters_dir()).st_ino: raise OSError(5, 'I/O error')
        return rf(fd)
    os.fsync = fsync
    r = c.put('/api/clusters/a', data=new, headers=H); os.fsync = rf
    clusters.invalidate_cache(); p = clusters.load_clusters()[0]
    print('late=%d %s %s' % (r.status_code, 'ssl_certfile' in p, all(os.path.isfile(p[f]) for f in ('ssl_cafile', 'ssl_certfile') if f in p)))
    d = models.get_db(cfg)
    print('late_audit=%s' % (d.execute('SELECT action FROM audit_log ORDER BY id DESC LIMIT 1').fetchone()[0],))
    d.close()
    def cert_fsync(fd):
        if os.fstat(fd).st_ino == os.stat(clusters.cert_dir()).st_ino: raise OSError(5, 'I/O error')
        return rf(fd)
    before = store()
    os.fsync = cert_fsync
    r = c.put('/api/clusters/a', data=new, headers=H); os.fsync = rf
    print('certsync=%d %s' % (r.status_code, store() == before))
r = c.put('/api/clusters/a', data=new, headers=H)
clusters.invalidate_cache(); p = clusters.load_clusters()[0]
print('ok=%d %s' % (r.status_code, all(os.path.isfile(p[f]) for f in ('ssl_cafile', 'ssl_certfile'))))
c.post('/api/clusters', data=prof('b', security_protocol='SSL', ssl_cafile_pem=pem('four')), headers=H)
bfile = clusters.load_clusters()[1]['ssl_cafile']
# To PLAINTEXT: its material goes, an upload sent along with it included.
r = c.put('/api/clusters/b', data=prof('b', ssl_cafile_pem=pem('five')), headers=H)
print('plain=%d %s %d' % (r.status_code, os.path.exists(bfile), sum(f.startswith('b-') for f in store())))
profiles = clusters.load_clusters()
shared = profiles[0]['ssl_cafile']
profiles[1].update(security_protocol='SSL', ssl_cafile=os.path.dirname(shared) + '/./' + os.path.basename(shared))
clusters.save_clusters(profiles)
r = c.put('/api/clusters/a', data=new, headers=H)
print('shared=%d %s' % (r.status_code, os.path.isfile(shared)))
r = c.delete('/api/clusters/b', headers=H)
print('unshared=%d %s' % (r.status_code, os.path.isfile(shared)))
")" || _tm_afail "the probe failed"
    tm_assert_eq "create=201 2" "$(_line create "$out")" "$out"
    tm_assert_eq "nospace=500 True" "$(_line nospace "$out")" "a save that failed did not leave the previous files and profile byte-identical"
    tm_assert_eq "junk=400 True" "$(_line junk "$out")" "a refused second certificate left the first one behind"
    tm_assert_eq "late=500 True True" "$(_line late "$out")" "a failure after the rename left the live profile naming missing files"
    tm_assert_eq "late_audit=CLUSTER_UPDATE" "$(_line late_audit "$out")" "$out"
    tm_assert_eq "certsync=500 True" "$(_line certsync "$out")" "$out"
    tm_assert_eq "shared=200 True" "$(_line shared "$out")" "$out"
    tm_assert_eq "unshared=200 False" "$(_line unshared "$out")" "$out"
    tm_assert_eq "ok=200 True" "$(_line ok "$out")" "$out"
    tm_assert_eq "plain=200 False 0" "$(_line plain "$out")" "TLS material outlived the switch to PLAINTEXT"
}
tm_case "a-certificate-replacement-completes-or-changes-nothing" posix,tmapp c_certificate_replacement

c_export_pages() {
    local out
    out="$(_app "
print('default=%s' % (100 <= audit.EXPORT_PAGE_ROWS <= 5000))
audit.EXPORT_PAGE_ROWS = 10
c = signed_in()
d = models.get_db(cfg)
d.execute('DELETE FROM audit_log')
d.executemany('INSERT INTO audit_log (ts,user,action,target,detail,cluster_id,source,outcome) VALUES (?,?,?,?,?,?,?,?)',
              [('2026-01-01T00:00:00Z', 'u', 'CREATE', 't%d' % i, '', '', 's', 'success') for i in range(30)])
d.commit(); d.close()
sizes = []; real = audit._csv_text
def seen(rows):
    rows = list(rows); sizes.append(len(rows)); return real(rows)
audit._csv_text = seen
r = c.get('/api/audit/export', buffered=False)
# First page is already read. Retention removes rows from the remaining pages.
d = models.get_db(cfg)
d.execute('DELETE FROM audit_log WHERE id IN (SELECT id FROM audit_log ORDER BY id LIMIT 20)')
d.commit(); d.close()
got = [l.split(',')[3].strip('\"') for l in r.get_data(as_text=True).splitlines()[1:]]
print('all=%d %s' % (r.status_code, got == ['t%d' % i for i in reversed(range(30))]))
print('pages=%s' % sizes)
# The database fails part way: the download must BREAK, not end early.
n = {'n': 0}; page = audit._export_page
def flaky(db, below):
    n['n'] += 1
    if n['n'] == 2: raise sqlite3.OperationalError('disk I/O error')
    return page(db, below)
audit._export_page = flaky
try:
    c.get('/api/audit/export').get_data(); print('partial=ended cleanly')
except sqlite3.OperationalError:
    print('partial=broken off')
audit._export_page = page
d = models.get_db(cfg)
print('row=%s' % (d.execute('SELECT detail, outcome, user FROM audit_log ORDER BY id DESC LIMIT 1').fetchone(),))
")" || _tm_afail "the probe failed"
    tm_assert_eq "all=200 True" "$(_line all "$out")" "the paged export is not the whole trail, newest first: ${out}"
    tm_assert_eq "default=True" "$(_line default "$out")" "a page is not a small part of the table"
    tm_assert_eq "pages=[11, 10, 10]" "$(_line pages "$out")" "the export was not built a page at a time"
    tm_assert_eq "partial=broken off" "$(_line partial "$out")" "a truncated export looks complete"
    tm_assert_eq "row=('CSV export stopped part way: OperationalError', 'failure', 'admin')" "$(_line row "$out")" "a truncated export is not a failure row"
}
tm_case "the-audit-export-is-paged-and-a-broken-one-shows" tmapp c_export_pages

s_single_delivery() {
    local c job='{"syslog_enabled":"true","syslog_host":"192.0.2.12","syslog_port":"5555","syslog_protocol":"udp","syslog_app_id":"tm"}'
    fx_setup; c="$FX/etc/rsyslog.d/30-topic-manager.conf"
    _audit_rule() { sed -n '/"topic-manager-audit"/,/^}/p' "$c"; }
    _apply() { fx_stage syslog "$job" >/dev/null; fx_helper syslog
               tm_assert_eq ok "$(fx_field "d['state']")" "state: $(cat "$FX_RES")"; }
    # No other rule, another collector, another port, a comment: kept as it was.
    printf 'action(type="omfwd" target="192.0.2.12" port="514" protocol="udp")\n#*.* @192.0.2.12:5555\n*.* @@192.0.2.13:5555\n' \
        > "$FX/etc/rsyslog.d/61-other.conf"
    _apply
    grep -q 'call tm_forward' <<<"$(_audit_rule)" || _tm_afail "the audit trail is not forwarded"
    grep -qw stop <<<"$(_audit_rule)" && _tm_afail "audit records end here although nothing else forwards them there"
    # A later file sends to two collectors and a local file.
    cat > "$FX/etc/rsyslog.d/61-multi.conf" <<'RSYSLOG'
action(type="omfwd" target="192.0.2.12" port="5555" protocol="udp"
       template="RSYSLOG_SyslogProtocol23Format" queue.type="LinkedList")
*.* @@192.0.2.13:5555
*.* /var/log/local-audit.log
RSYSLOG
    _apply
    grep -q 'call tm_forward' <<<"$(_audit_rule)" || _tm_afail "the product stopped forwarding"
    grep -qw stop <<<"$(_audit_rule)" && _tm_afail "the audit rule suppresses other receivers"
    grep -q 'only the matching host forwarding action' "$FX_RES" || _tm_afail "missing action-specific guidance"
    grep -q '61-multi.conf also forwards to the same collector' "$FX_RES" || _tm_afail "the overlapping forward was missed"
    return 0
}
tm_case "overlapping-host-forwards-preserve-other-receivers" linux,chown s_single_delivery

# The option parser up to the package step, run from a stand-in tree.
_offline() {   # _offline <args...>
    local d="${TM_TMP}/src"
    {
        echo 'set -euo pipefail'
        echo 'die() { echo "[FAIL] $*"; exit 1; }; info() { echo "$*"; }'
        echo "SCRIPT_DIR='$d'; PACKAGES_ONLY=${1}; FORCE_OFFLINE=${2}"
        echo 'curl() { echo NETWORK; return 0; }; python3() { echo NETWORK; return 0; }'
        tm_extract_func "$INSTALL_SH" require_offline_bundle
        tm_extract_between "$INSTALL_SH" '^ONLINE=false$' '^info "Install mode:'
        echo 'echo "ONLINE=$ONLINE"'
    } > "${TM_TMP}/off.sh"
    RC=0; bash "${TM_TMP}/off.sh" > "${TM_TMP}/out" 2>&1 || RC=$?
}
o_offline() {
    local d="${TM_TMP}/src"; mkdir -p "$d/install/packages/apt" "$d/install/packages/python" "$d/lib"
    grep -qE '^ +--offline\) +FORCE_OFFLINE=true ;;$' "$INSTALL_SH" || _tm_afail "install.sh has no --offline option"
    _offline false true
    tm_assert_rc 1 "$RC" "--offline accepted a tree with no bundle"
    grep -q 'missing: install/packages/apt/\*.deb install/packages/python/\*.whl lib/vue.global.prod.js' "${TM_TMP}/out" \
        || _tm_afail "the missing parts were not named: $(cat "${TM_TMP}/out")"
    : > "$d/install/packages/apt/a.deb"
    _offline true true; tm_assert_rc 0 "$RC" "--packages-only --offline asked for more than the .debs: $(cat "${TM_TMP}/out")"
    : > "$d/install/packages/python/a.whl"
    _offline false true; tm_assert_rc 1 "$RC" "--offline accepted a bundle without Vue"
    : > "$d/lib/vue.global.prod.js"
    _offline false true
    tm_assert_rc 0 "$RC" "a complete bundle was refused: $(cat "${TM_TMP}/out")"
    grep -q NETWORK "${TM_TMP}/out" && _tm_afail "--offline probed the network"
    tm_assert_grep 'ONLINE=false' "${TM_TMP}/out" "--offline on a host with internet is not offline"
    _offline false false
    tm_assert_grep 'ONLINE=true' "${TM_TMP}/out" "without --offline a reachable pypi.org no longer means online"
}
tm_case "offline-is-forced-checked-first-and-never-probes" none o_offline

tm_finish
