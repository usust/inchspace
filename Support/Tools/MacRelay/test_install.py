"""Offline checks of install.sh with fake systemd, relay and a private filesystem."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


STUBS = r'''
id() { echo 0; }
uname() { if [ "$1" = -s ]; then echo Linux; else echo "$ARCH"; fi; }
stat() {
    if [ "$(command uname -s)" = Darwin ]; then mode=$(command stat -f '%Lp' "$3")
    else mode=$(command stat -c '%a' "$3"); fi
    case "$2" in %u) echo 0 ;; %a) echo "$mode" ;; %u:%a:%h) echo "0:$mode:1" ;; *) exit 1 ;; esac
}
mv() { [ "$1" = -fT ] && command mv -f "$2" "$3"; }
sleep() { :; }
flock() { [ ! -f "$ROOT/busy" ]; }
sha256sum() {
    if [ "${1:-}" = --status ]; then shift; shasum -a 256 "$@" >/dev/null
    else shasum -a 256 "$@"; fi
}
journalctl() { printf '%s\n' '{"event":"joined"}' 'DO_NOT_LEAK' '{"event":"error","private":"DO_NOT_LEAK"}'; }
systemctl() {
    case "$1" in
        --version) echo "systemd 252" ;;
        show) case "$3" in
            FragmentPath) if [ -f "$unit_file" ]; then echo "$unit_file"; fi ;;
            DropInPaths) if [ -f "$ROOT/drop-ins" ]; then cat "$ROOT/drop-ins"; fi ;;
            LoadState) if [ -f "$unit_file" ]; then echo loaded; else echo not-found; fi ;;
            *) exit 1 ;; esac ;;
        is-active) [ -f "$ROOT/active" ] ;;
        is-enabled) [ -f "$ROOT/enabled" ] ;;
        enable) touch "$ROOT/enabled" ;;
        disable) rm -f "$ROOT/enabled" "$ROOT/active" ;;
        start|restart) touch "$ROOT/active" ;;
        stop) rm -f "$ROOT/active" ;;
        daemon-reload) : ;;
        *) exit 1 ;;
    esac
}
'''

BINARY = r'''#!/bin/sh
set -eu
case "$1" in
    init) echo '100' >"$3"; echo DO_NOT_LEAK ;;
    status) [ ! -f "$ROOT/failed" ] && [ "$(cat "$3")" != 999 ] && cat "$3" ;;
    summary) cat "$3" ;;
    info) echo DO_NOT_LEAK ;;
    set-rate) echo "$5" >"$3" ;;
    block) echo "$5" >>"$3" ;;
    unblock) head -n1 "$3" >"$3.tmp"; mv "$3.tmp" "$3" ;;
    *) exit 1 ;;
esac
'''


class RelayInstallerTests(unittest.TestCase):
    def setUp(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        self.root = Path(area.name).resolve()
        self.arch = 'x86_64'
        for name in ('run/systemd/system', 'usr/local/bin', 'etc/systemd/system', 'proc/net'):
            (self.root / name).mkdir(parents=True)
        self.config = self.root / 'etc/inchspace-relay/config.json'
        self.exe = self.root / 'usr/local/bin/inchspace-relay'
        self.unit = self.root / 'etc/systemd/system/inchspace-relay.service'
        text = Path(__file__).with_name('install.sh').read_text()
        # Never use production destinations or systemctl in this test.
        text = re.sub(r'/(?:run|usr/local|etc|proc/net)\b', lambda m: str(self.root) + m[0], text)
        self.assertIn(f'exe={self.exe}', text)
        self.assertIn(f'unit_file={self.unit.parent}/$unit', text)
        self.assertIn(f'config_dir={self.config.parent}', text)
        self.script = text.replace('main "$@" </dev/null', STUBS + '\nmain "$@" </dev/null')
        self.assertIn('systemctl() {', self.script)
        (self.root / 'install.sh').write_text(self.script)
        self.package(BINARY)

    def package(self, binary):
        (self.root / 'inchspace-relay').write_text(binary)
        lines = [hashlib.sha256((self.root / name).read_bytes()).hexdigest() + '  ' + name + '\n'
                 for name in ('inchspace-relay', 'install.sh')]
        (self.root / 'SHA256SUMS').write_text(''.join(lines))

    def invoke(self, *args, expected=0):
        result = subprocess.run([shutil.which('dash') or '/bin/sh', '-s', '--', *args], cwd=self.root,
                                env={'ROOT': str(self.root), 'ARCH': self.arch, 'PATH': '/bin:/usr/bin:/sbin:/usr/sbin'},
                                input=self.script, capture_output=True, text=True, timeout=12)
        self.assertEqual(result.returncode, expected, result.stderr)
        if args[0] != 'info':
            self.assertNotIn('DO_NOT_LEAK', result.stdout + result.stderr)
        self.assertFalse(list((self.root / 'run').glob('inchspace-relay-recovery.*')))
        return result.stdout

    def install(self, expected=0):
        return self.invoke('install', 'new', 'amd64', '203.0.113.5', '8443', '3478', '100', expected=expected)

    @staticmethod
    def revision(reply):
        return reply.splitlines()[0].split()[-1]

    def test_preflight_and_rejected_changes(self):
        self.assertEqual(self.invoke('inspect'), 'relay-v1 amd64 252 empty no new\n')
        self.assertFalse((self.root / 'run/inchspace-relay-admin.lock').exists())
        self.arch = 'aarch64'
        self.assertIn('arm64', self.invoke('inspect'))
        self.install(expected=65)
        self.arch = 'x86_64'
        (self.root / 'proc/net/tcp').write_text('header\n0: 00000000:20FB 0 0A\n')
        self.install(expected=72)
        (self.root / 'inchspace-relay').write_text('tampered')
        self.install(expected=71)
        self.assertFalse(self.config.exists())
        self.exe.symlink_to(self.root / 'missing')
        self.invoke('inspect', expected=67)

    def test_distro_service_defaults_and_unit_specific_overrides(self):
        defaults = '/usr/lib/systemd/system/service.d/10-timeout-abort.conf'
        drop_ins = self.root / 'drop-ins'
        drop_ins.write_text(defaults + ' /lib/systemd/system/service.d/50-defaults.conf\n')
        self.assertIn('empty no new', self.invoke('inspect'))
        self.assertIn('running yes', self.install())
        for name in ('inchspace-relay.service.d', 'inchspace-.service.d'):
            drop_ins.write_text(f'{defaults} /usr/lib/systemd/system/{name}/override.conf\n')
            self.invoke('inspect', expected=67)
        drop_ins.write_text('/etc/systemd/system/service.d/local.conf\n')
        self.invoke('inspect', expected=67)

    def test_lifecycle_and_redaction(self):
        start = self.install()
        self.assertIn('running yes', start)
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.assertIn('LoadCredential=', self.unit.read_text())
        rev = self.revision(start)
        self.assertEqual(self.invoke('logs', rev), '{"event":"joined"}\n')
        self.assertEqual(self.invoke('info', rev), 'DO_NOT_LEAK\n')
        self.assertEqual(self.invoke('restart', rev), start)
        self.invoke('uninstall', 'new', expected=68)
        stopped = self.invoke('stop', rev)
        self.assertIn('stopped yes', stopped)
        self.invoke('restart', self.revision(stopped), expected=68)
        self.invoke('rate', rev, '200', expected=68)
        limited = self.invoke('rate', self.revision(stopped), '400')
        self.assertIn('stopped yes', limited)
        self.assertEqual(self.config.read_text(), '400\n')
        updated = self.invoke('update', self.revision(limited), 'amd64')
        self.assertIn('running yes', updated)
        self.assertEqual(self.config.read_text(), '400\n')
        self.invoke('block', self.revision(updated), 'invalid', expected=64)
        blocked = self.invoke('block', self.revision(updated), 'a' * 64)
        self.assertIn('a' * 64, self.config.read_text())
        restored = self.invoke('unblock', self.revision(blocked), 'a' * 64)
        self.assertEqual(self.config.read_text(), '400\n')
        self.assertIn('empty no new', self.invoke('uninstall', self.revision(restored)))
        for path in (self.config.parent, self.exe, self.unit):
            self.assertFalse(path.exists())

    def test_rollback_on_failed_health_checks_and_uninstall(self):
        marker = self.root / 'failed'
        marker.touch()
        self.install(expected=73)
        self.assertIn('empty no new', self.invoke('inspect'))
        marker.unlink()
        original = self.install()
        rev = self.revision(original)
        self.invoke('rate', rev, '999', expected=73)
        self.assertEqual(self.invoke('inspect'), original)
        self.package('#!/bin/sh\nexit 1\n')
        self.invoke('update', rev, 'amd64', expected=73)
        self.assertEqual(self.invoke('inspect'), original)
        extra = self.config.parent / 'other'
        extra.write_text('keep')
        self.invoke('uninstall', rev, expected=73)
        self.assertEqual(extra.read_text(), 'keep')
        self.assertEqual(self.invoke('inspect'), original)


if __name__ == '__main__':
    unittest.main()
