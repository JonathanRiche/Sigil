#!/usr/bin/env python3
"""Exercise core/src/desktop.py phone-screen actions (kinds 19-21) against a fake hyprctl.

No compositor is touched: PATH holds only a stub hyprctl and coreutils' timeout, the instance
signature and XDG_RUNTIME_DIR point at a throwaway directory, and every hyprctl call is recorded
and answered from canned JSON. Run: python3 -I scripts/test-desktop-actions.py
"""
import json, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER = os.path.join(ROOT, 'core', 'src', 'desktop.py')

FAKE = r'''#!PYTHON -I
import json, os, sys
state = json.load(open(os.environ['FAKE_STATE']))
args = sys.argv[1:]
with open(os.environ['FAKE_LOG'], 'a') as log: log.write(json.dumps(args) + '\n')
if args == ['instances', '-j']:
    print(json.dumps([{'instance': 'fake-instance', 'pid': int(os.environ['FAKE_PID']), 'wl_socket': 'wayland-fake'}])); sys.exit(0)
if len(args) == 2 and args[0] == '-j' and args[1] in ('monitors', 'workspaces', 'clients'):
    print(json.dumps(state[args[1]])); sys.exit(0)
if args and args[0] == 'dispatch':
    lua = len(args) == 2 and args[1].startswith('hl.dsp.')
    # Hyprland 0.56 with the Lua config rejects the legacy form; older releases only know it.
    if state['syntax'] == 'lua' and not lua: print('legacy dispatch rejected'); sys.exit(1)
    if state['syntax'] == 'legacy' and lua: print('unknown dispatcher'); sys.exit(1)
    print('ok'); sys.exit(0)
print('unexpected call'); sys.exit(3)
'''

MONITORS = [
    {'name': 'HDMI-A-1', 'x': 0, 'y': 0, 'focused': False, 'disabled': False, 'activeWorkspace': {'id': 2}},
    {'name': 'gliff-42', 'x': 2048, 'y': 0, 'focused': True, 'disabled': False, 'activeWorkspace': {'id': 31}},
]
WORKSPACES = [
    {'id': 1, 'monitor': 'HDMI-A-1'}, {'id': 2, 'monitor': 'HDMI-A-1'}, {'id': 3, 'monitor': 'gliff-42'},
    {'id': 31, 'monitor': 'gliff-42'}, {'id': -98, 'monitor': 'gliff-42'},
]
CLIENTS = [{'address': '0xabc', 'mapped': True}, {'address': '0xdef', 'mapped': False}]


def run(kind, identity, syntax='lua', monitors=MONITORS):
    work = tempfile.mkdtemp(prefix='sigil-desktop-test-')
    try:
        bin_dir = os.path.join(work, 'bin'); os.mkdir(bin_dir)
        with open(os.path.join(bin_dir, 'hyprctl'), 'w') as f: f.write(FAKE.replace('PYTHON', sys.executable))
        os.chmod(os.path.join(bin_dir, 'hyprctl'), 0o755)
        os.symlink(shutil.which('timeout'), os.path.join(bin_dir, 'timeout'))
        state = os.path.join(work, 'state.json'); log = os.path.join(work, 'log')
        with open(state, 'w') as f: json.dump({'syntax': syntax, 'monitors': monitors, 'workspaces': WORKSPACES, 'clients': CLIENTS}, f)
        runtime = os.path.join(work, 'runtime'); os.mkdir(runtime)
        env = {'PATH': bin_dir, 'HOME': work, 'XDG_RUNTIME_DIR': runtime, 'HYPRLAND_INSTANCE_SIGNATURE': 'fake-instance',
               'FAKE_STATE': state, 'FAKE_LOG': log, 'FAKE_PID': str(os.getpid())}
        result = subprocess.run([sys.executable, '-I', HELPER, str(kind), identity], env=env, cwd=work,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        calls = [json.loads(line) for line in open(log)] if os.path.exists(log) else []
        return result.returncode, [c for c in calls if c[0] == 'dispatch']
    finally:
        shutil.rmtree(work)


failures = []
def check(name, got, want):
    if got != want: failures.append(f'{name}:\n  got  {got}\n  want {want}')


code, calls = run(19, '1/gliff-42')
check('workspace to screen, Lua host', (code, calls), (0, [
    ['dispatch', 'moveworkspacetomonitor', '1', 'gliff-42'],
    ['dispatch', 'hl.dsp.workspace.move({ workspace = "1", monitor = "gliff-42" })'],
    ['dispatch', 'workspace', '1'],
    ['dispatch', 'hl.dsp.focus({ workspace = "1" })']]))
code, calls = run(19, '1/gliff-42', syntax='legacy')
check('workspace to screen, legacy host', (code, calls), (0, [
    ['dispatch', 'moveworkspacetomonitor', '1', 'gliff-42'], ['dispatch', 'workspace', '1']]))
code, calls = run(19, '3/gliff-42', syntax='legacy')
check('workspace already there is only shown', (code, calls), (0, [['dispatch', 'workspace', '3']]))
code, calls = run(20, '0xabc/gliff-42')
check('window to screen, Lua host', (code, calls), (0, [
    ['dispatch', 'movetoworkspacesilent', '31,address:0xabc'],
    ['dispatch', 'hl.dsp.window.move({ workspace = "31", follow = false, window = "address:0xabc" })'],
    ['dispatch', 'focuswindow', 'address:0xabc'],
    ['dispatch', 'hl.dsp.focus({ window = "address:0xabc" })']]))
code, calls = run(21, 'gliff-42')
check('return all, Lua host, legacy tried once', (code, calls), (0, [
    ['dispatch', 'moveworkspacetomonitor', '3', 'HDMI-A-1'],
    ['dispatch', 'hl.dsp.workspace.move({ workspace = "3", monitor = "HDMI-A-1" })'],
    ['dispatch', 'hl.dsp.workspace.move({ workspace = "31", monitor = "HDMI-A-1" })']]))
code, calls = run(21, 'gliff-42', syntax='legacy')
check('return all, legacy host', (code, calls), (0, [
    ['dispatch', 'moveworkspacetomonitor', '3', 'HDMI-A-1'], ['dispatch', 'moveworkspacetomonitor', '31', 'HDMI-A-1']]))
# Failures never dispatch anything.
for kind, identity, monitors, name in [
    (19, '3/HDMI-A-1', MONITORS, 'non-Gliff target'),
    (19, '3/gliff-99', MONITORS, 'vanished screen'),
    (19, '77/gliff-42', MONITORS, 'vanished workspace'),
    (20, '0xdef/gliff-42', MONITORS, 'unmapped window'),
    (21, 'gliff-42', [m for m in MONITORS if m['name'].startswith('gliff-')], 'nowhere to return to'),
    (21, 'HDMI-A-1', MONITORS, 'return from a real monitor'),
]:
    code, calls = run(kind, identity, monitors=monitors)
    check(name, (code != 0, calls), (True, []))

if failures:
    print('\n'.join(failures)); sys.exit(1)
print('desktop.py phone-screen actions: all checks passed')
