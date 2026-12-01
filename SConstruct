#!/usr/bin/env python
# -*- coding: utf-8 -*-
# =============================================================================
# SConstruct — on-device build for the ke EON fork (Termux / Android bionic).
#
# WHY THIS BUILD SYSTEM IS SMALL (by design, not laziness):
#   * Every other native artifact in this fork ships as a PREBUILT bionic
#     binary: cereal/messaging/messaging_pyx.so, opendbc can/parser_pyx.so +
#     packer_pyx.so, common/transformations, common/kalman/simple_kalman_impl,
#     acados (third_party/acados/earch64), SNPE, selfdrive/ui/_ui, ...
#   * capnp schemas are compiled AT RUNTIME by pycapnp — cereal/__init__.py
#     calls capnp.load() on the .capnp files. Editing cereal/*.capnp or
#     opendbc/*.capnp therefore needs NO build step.
#   * All selfdrive/system/controls code is pure Python — no build step.
#   The ONLY source-built artifact on the phone is common/params_pyx.so:
#   the Params key whitelist (dp_cam_decel/dp_curve_decel/... keys) is
#   compiled into common/params_min.cc, so it must be rebuilt whenever
#   common/params.h or common/params_min.cc change.
#
# This file mirrors build_params_pyx.sh command-for-command (proven on-device
# and in the rsl-base Docker container). launch_chffrplus.sh keeps calling
# build_params_pyx.sh at boot (verify-first); both entry points produce the
# identical artifact — scons just adds incremental rebuilds + a normal
# `cd /data/openpilot && scons` workflow on the phone.
#
# Usage (EON, Termux):
#   cd /data/openpilot && scons      # rebuild params_pyx.so if stale + verify
#   scons verify                     # only run the import + dp_* key check
#   scons -c                         # remove generated params_pyx.cpp/.so
#                                    # (boot chain rebuilds it automatically)
# =============================================================================

import os
import subprocess
import sys
import sysconfig

import SCons
from SCons.Action import Action

BASEDIR = Dir('#').abspath

# When invoked from a bare SSH shell, Termux's bin (g++, python) may not be on
# PATH; the launch chain sets it via launch_env.sh. Prepend it if present.
_termux_bin = os.path.join(os.environ.get('PREFIX', '/data/data/com.termux/files/usr'), 'bin')
if os.path.isdir(_termux_bin) and _termux_bin not in os.environ.get('PATH', ''):
    os.environ['PATH'] = _termux_bin + os.pathsep + os.environ.get('PATH', '')

CXX = os.environ.get('CXX', 'g++')

# --- python bits: scons runs under the SAME interpreter that will import the
# --- .so (Termux python3.8 on the device), so sysconfig is authoritative.
PY_INCLUDE = sysconfig.get_path('include')
PY_LIBDIR = sysconfig.get_config_var('LIBDIR') or ''
PY_LIB = sysconfig.get_config_var('LDLIBRARY') or ''

# On bionic (Termux) undefined symbols in a dlopen'ed module must come from the
# global namespace or an explicit NEEDED entry. Link libpython explicitly so the
# Py* symbols (Cython runtime) always resolve. (Same logic as build_params_pyx.sh.)
PY_LINK = []
if PY_LIB and PY_LIBDIR and os.path.exists(os.path.join(PY_LIBDIR, PY_LIB)):
    _name = PY_LIB
    if _name.startswith('lib'):
        _name = _name[3:]
    _name = _name.split('.so')[0]
    PY_LINK = ['-L' + PY_LIBDIR, '-l' + _name, '-Wl,-rpath,' + PY_LIBDIR]
    print('  linking against %s/%s' % (PY_LIBDIR, PY_LIB))
else:
    print('  (no shared libpython found; relying on global symbols)')


def _ensure_cython():
    try:
        import Cython  # noqa: F401
    except ImportError:
        print('  cython not found, installing...')
        subprocess.check_call([sys.executable, '-m', 'pip', 'install', 'cython'])
        import Cython  # noqa: F401
    print('  cython %s' % Cython.__version__)


_ensure_cython()

# Drift guard: the phone compiles params_min.cc, NOT params.cc. If someone
# edits the key table in params.cc and forgets params_min.cc, the .so silently
# keeps the old whitelist. Warn loudly.
_cc = os.path.join(BASEDIR, 'common', 'params.cc')
_min = os.path.join(BASEDIR, 'common', 'params_min.cc')
if os.path.exists(_cc) and os.path.exists(_min) and \
        os.path.getmtime(_cc) > os.path.getmtime(_min):
    print('WARNING: common/params.cc is NEWER than common/params_min.cc.')
    print('WARNING: the on-device build compiles params_min.cc only — mirror any')
    print('WARNING: key-table changes from params.cc into params_min.cc first.')

# --- actions (python callables: no shell-quoting hazards on Termux) ---------

def _cythonize(target, source, env):
    pyx_src = next(str(s) for s in source if str(s).endswith('.pyx'))
    subprocess.check_call([sys.executable, '-m', 'cython', '--cplus', '-3',
                           '-o', str(target[0]), pyx_src])
    return None


def _compile_so(target, source, env):
    # params.h is a dependency for signature purposes only — never a compiler
    # input (passing a header to g++ = "cannot specify -o" error).
    srcs = [str(s) for s in source
            if os.path.splitext(str(s))[1] in ('.c', '.cpp', '.cc')]
    cmd = [CXX, '-shared', '-fPIC', '-std=c++17', '-O2',
           '-I', BASEDIR, '-I', PY_INCLUDE]
    cmd += srcs
    cmd += PY_LINK + ['-o', str(target[0])]
    subprocess.check_call(cmd)
    return None


_VERIFY_CODE = r'''
import sys
sys.path.insert(0, %r)
from common.params_pyx import Params, UnknownKeyName
p = Params()
for k in ['dp_car_list', 'dp_cam_decel', 'dp_cam_decel_mode', 'dp_cam_decel_start',
          'dp_cam_decel_end', 'dp_cam_decel_bump_dist', 'dp_cam_decel_bump_speed',
          'dp_curve_decel', 'dp_curve_decel_curv_factor', 'dp_cam_decel_safety_factor']:
    assert p.check_key(k), 'MISSING: ' + k
print('  All dp_cam_decel keys OK')
try:
    p.check_key('NonExistentKey123')
    print('  ERROR: should have raised')
    sys.exit(1)
except UnknownKeyName:
    print('  UnknownKeyName raised correctly')
print('SUCCESS')
''' % BASEDIR


def _verify(target, source, env):
    subprocess.check_call([sys.executable, '-c', _VERIFY_CODE])
    with open(str(target[0]), 'w') as f:
        f.write('OK\n')
    return None


# --- graph ------------------------------------------------------------------

env = Environment()

pyx = File('common/params_pyx.pyx')
params_h = File('common/params.h')
params_min_cc = File('common/params_min.cc')
cpp = File('common/params_pyx.cpp')
so = File('common/params_pyx.so')
stamp = File('common/params_pyx.verified')

env.Command(cpp, [pyx, params_h], Action(_cythonize, 'CYTHON  $TARGET'))
env.Command(so, [cpp, params_min_cc, params_h], Action(_compile_so, 'CXX+LINK $TARGET'))
env.Command(stamp, [so], Action(_verify, 'VERIFY  $SOURCE'))

Alias('verify', stamp)
Default(so, stamp)

Help("""
ke EON fork — on-device build (Termux/bionic)

  scons            rebuild common/params_pyx.so if sources changed, then verify
  scons verify     run only the import + dp_* key check
  scons -c         remove generated common/params_pyx.cpp / .so

Everything else (capnp schemas, Python, prebuilt .so/_ui) needs NO build.
If you changed the Params key table in common/params.cc, mirror it into
common/params_min.cc before building.
""")
