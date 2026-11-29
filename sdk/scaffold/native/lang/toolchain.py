"""Toolchain detection and installation. TODO(lang): implement both functions.

doctor(pack) answers "can `build` run right now?" without side effects.
setup(pack) makes doctor() ready: download a pinned release into
`data_dir()` (verify its SHA-256), or add a compiler target. It must be
idempotent and never need sudo. Return/raise; never print to stdout.

Look for tools in this order: your own install under data_dir(), a
version manager's install (mise, rustup, swiftly, ...), then PATH. Check the
version you need, not just presence: a different compiler version can
produce a different module.
"""
from wasdon_pack import which, run, data_dir, install_archive, host  # noqa: F401


def doctor(pack):
    # TODO(lang): locate the compiler and any target/SDK it needs.
    # Return {"ready": True, "compiler": "/path/to/cc", "version": "x.y.z"} when usable,
    # {"ready": False, "missing": "what setup() will install"} otherwise.
    return {"ready": False, "missing": "TODO(lang): implement lang/toolchain.py"}


def setup(pack):
    # TODO(lang): install what doctor() reported missing, e.g.
    #   system, arch = host()
    #   folder = install_archive(URL[system, arch], SHA256[system, arch], "mytool-1.2.3")
    raise NotImplementedError("TODO(lang): implement lang/toolchain.py setup()")
