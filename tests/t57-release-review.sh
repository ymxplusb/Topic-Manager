#!/usr/bin/env bash
set -uo pipefail
. "${TM_TESTS_DIR:-$(cd "$(dirname "$0")" && pwd)}/lib/harness.sh"
tm_header "v1.3.4 review regressions"
UP="$(tm_upgrade_sh)"

c_trusted_tools() {
    local p3="$TM_TMP/phase3" p4="$TM_TMP/phase4"
    awk '/^phase "Phase 3 / {show=1} /^phase "Phase 4 / {exit} show' "$UP" > "$p3"
    awk '/^phase "Phase 4 / {show=1} /^phase "Phase 5 / {exit} show' "$UP" > "$p4"
    grep -qx 'CFG_PY_BIN=/usr/bin/python3' "$p3" || _tm_afail "preflight does not fix Python to the system path"
    if grep -Eq 'CFG_PY_BIN=.*VENV|VENV.*/bin/(python|pip)' "$p3" "$p4"; then
        _tm_afail "preflight or backup can execute a tool from the old venv"
    fi
    grep -q '/usr/bin/python3 -I .*PYBACKUP' "$p4" || _tm_afail "backup Python is not isolated"
}
tm_case "root-backup-and-preflight-use-system-tools" none c_trusted_tools

c_quiesced_backup() {
    local rc=0
    awk '/^phase "Phase 4 / {phase4=1}
         phase4 && /stop_backup_writers "\${BACKUP_WRITER_UNITS/ {stopped=1}
         phase4 && /^info "Backing up/ {exit !stopped}
         END {if (!stopped) exit 1}' "$UP" || _tm_afail "backup is not gated on stopped writers"
    mkdir -p "$TM_TMP/state"
    {
        tm_extract_func "$UP" verify_backup_writers_stopped
        tm_extract_func "$UP" stop_backup_writers
        cat <<'BASH'
systemctl() {
    case "$1 $2" in
        'show --property=LoadState') echo loaded ;;
        'show --property=ActiveState') cat "$STATE/$4" ;;
        'stop tm-audit.service')
            if [[ "$STUCK" == yes ]]; then return 0; fi
            echo inactive > "$STATE/$2" ;;
        'stop tm.socket'|'stop tm.service') echo inactive > "$STATE/$2" ;;
        *) return 1 ;;
    esac
}
warn() { echo "$*"; }
stop_backup_writers tm.socket tm.service tm-audit.service
BASH
    } > "$TM_TMP/probe.sh"
    for unit in tm.socket tm.service tm-audit.service; do echo active > "$TM_TMP/state/$unit"; done
    STATE="$TM_TMP/state" STUCK=yes bash "$TM_TMP/probe.sh" > "$TM_TMP/out" || rc=$?
    tm_assert_rc 1 "$rc" "a writer still running after stop was accepted"
    tm_assert_grep 'tm-audit.service is active' "$TM_TMP/out"
    STATE="$TM_TMP/state" STUCK=no bash "$TM_TMP/probe.sh" || _tm_afail "a stopped writer was refused"
    local p10="$TM_TMP/phase10"
    awk '/^phase "Phase 10 / {show=1} /^phase "Phase 11 / {exit} show' "$UP" > "$p10"
    tm_assert_nonempty "$(head -1 "$p10")" "Phase 10 was not found"
    if grep -Eq 'BACKUP_DIR.*/(clusters.d|cluster-certs|tm[.]consistent[.]db|tm[.]db)' "$p10"; then
        _tm_afail "the successful upgrade overwrites live state with backup files"
    fi
}
tm_case "full-backup-verifies-stop-and-upgrade-keeps-live-state" none c_quiesced_backup

c_retention_during_export() {
    cd "$TM_TMP" || return 1
    PYTHONPATH="$(tm_py_root)" "$(tm_python)" - "$TM_TMP/audit.db" <<'PY'
import csv
import io
import sys
from tm import audit, models

cfg = {'audit': {'db_path': sys.argv[1]}}
models.init_db(cfg)
with models.get_db(cfg) as db:
    db.executemany('INSERT INTO audit_log (ts, user, action, target, detail, cluster_id) '
                   'VALUES (?, ?, ?, ?, ?, ?)',
                   [('2026-01-01T00:00:00Z', 'user', 'CREATE', name, '', '')
                    for name in ('first', 'second', 'third')])
audit.EXPORT_PAGE_ROWS = 1
pages = audit.iter_audit_csv(cfg)
first = next(pages)
with models.get_db(cfg) as db:
    db.execute("DELETE FROM audit_log WHERE target IN ('first', 'second')")
rows = list(csv.reader(io.StringIO(first + ''.join(pages))))
assert [row[3] for row in rows[1:]] == ['third', 'second', 'first'], rows
PY
}
tm_case "csv-keeps-rows-pruned-during-export" none c_retention_during_export

c_syslog_action_scope() {
    "$(tm_python)" - "${TM_REPO_ROOT}/install/libexec/tm-apply" "$TM_TMP" <<'PY'
import runpy
import sys
from pathlib import Path
from types import SimpleNamespace

helper = runpy.run_path(sys.argv[1])
root = Path(sys.argv[2])
host_conf = root / 'etc/rsyslog.d/61-multi.conf'
host_conf.parent.mkdir(parents=True)
rules = ('action(type="omfwd" target="192.0.2.12" port="5555" protocol="udp")\n'
         '*.* @@192.0.2.13:5555\n*.* /var/log/local-audit.log\n')
host_conf.write_text(rules)
plan = helper['plan_syslog'](SimpleNamespace(p=lambda path: str(root / path.lstrip('/'))), {
    'syslog_enabled': 'true', 'syslog_protocol': 'udp', 'syslog_host': '192.0.2.12',
    'syslog_port': '5555', 'syslog_app_id': 'tm',
})
config = plan.files[0][1].decode()
audit_rule = config.split('if ($programname == "topic-manager-audit"', 1)[1].split('}', 1)[0]
assert 'call tm_forward' in audit_rule and 'stop' not in audit_rule, audit_rule
assert any('61-multi.conf' in detail and 'only the matching host forwarding action' in detail
           for detail in plan.details), plan.details
assert host_conf.read_text() == rules
PY
}
tm_case "syslog-overlap-preserves-other-actions" posix c_syslog_action_scope

tm_finish
