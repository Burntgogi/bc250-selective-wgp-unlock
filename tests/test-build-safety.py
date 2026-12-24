#!/usr/bin/env python3
"""Hardware-free regression checks for the unprivileged build's trust boundaries."""

import hashlib
import lzma
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/bc250-enable-40cu.sh"


class BuildSafetyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="bc250-build-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.source = self.root / "source"
        self.amdgpu = self.source / "drivers/gpu/drm/amd/amdgpu"
        self.amdgpu.mkdir(parents=True)
        (self.amdgpu / "gfx_v10_0.c").write_text(
            "/* bc250_cc_write_mode coherent-disable-cus */\n"
        )
        sibling = self.amdgpu.parent / "amdkfd"
        sibling.mkdir()
        (sibling / "Makefile").touch()
        (self.root / "kernel/build").mkdir(parents=True)
        self.package = self.root / "linux-source.tar"
        with tarfile.open(self.package, "w") as archive:
            archive.add(self.source, arcname="linux-source-test")
        self.command(
            "make",
            '''#!/usr/bin/env bash
set -eu
module_dir=""
for arg in "$@"; do
    case "$arg" in M=*) module_dir="${arg#M=}" ;; esac
done
[ -n "$module_dir" ]
printf 'compiler output must not enter the module path\n'
case "${MAKE_MODE:-success}" in
    fail) exit 42 ;;
    fail-with-output)
        printf 'bc250_cc_write_mode\\nfailed build artifact\\n' > "$module_dir/amdgpu.ko"
        exit 42 ;;
    no-output) exit 0 ;;
    *) printf 'bc250_cc_write_mode\nnew module\n' > "$module_dir/amdgpu.ko" ;;
esac
''',
        )
        self.command("modinfo", r"""#!/usr/bin/env bash
set -eu
case "$2" in
    vermagic) uname -r ;;
    name) printf 'amdgpu\n' ;;
    parm) grep -aq 'bc250_cc_write_mode' "$3"; printf 'bc250_cc_write_mode:fixture\n' ;;
esac
""")
        self.env = os.environ.copy()
        self.env.update(
            SOURCE_SCRIPT=SCRIPT.as_posix(),
            TEST_ROOT=self.root.as_posix(),
            SOURCE_PACKAGE=self.package.as_posix(),
            TMPDIR=self.tmp.as_posix(),
        )

    def command(self, name, content):
        path = self.bin / name
        path.write_text(content, newline="\n")
        path.chmod(0o755)

    def shell(self, body, **environment):
        bin_dir = '$(cygpath -u "$TEST_ROOT/bin")' if os.name == "nt" else '$TEST_ROOT/bin'
        return subprocess.run(
            ["bash", "-c", f'export PATH="{bin_dir}:$PATH"\nsource "$SOURCE_SCRIPT"\n' + body],
            env={**self.env, **environment},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def lifecycle(self, **environment):
        # The privilege guard and package selection are exercised separately.
        # Extraction, patch recognition, build output and lifecycle are real code.
        return self.shell(
            '''
require_unprivileged() { :; }
check_bc250() { :; }
check_deps() { :; }
find_source() {
    printf '%s\\n' "$BUILDDIR" "$(stat -c %a "$BUILDDIR")" >> "$TEST_ROOT/workspaces"
    extract_source "$SOURCE_PACKAGE"
    SOURCE_VERSION=6.19.14-1
}
# A caller-supplied old workspace must not survive the per-build allocation.
BUILDDIR="$TMPDIR/bc250-40cu-build"
do_build "$TEST_ROOT/built.ko"
''',
            **environment,
        )

    def test_each_build_is_private_fresh_and_cleaned(self):
        predictable = self.tmp / "bc250-40cu-build"
        old_source = predictable / "src/drivers/gpu/drm/amd/amdgpu"
        old_source.mkdir(parents=True)
        (old_source / "gfx_v10_0.c").write_text("old untrusted source\n")
        (old_source / "amdgpu.ko").write_text("old untrusted module\n")
        sentinel = predictable / "sentinel"
        sentinel.write_text("untouched\n")
        result = self.lifecycle()
        self.assert_success(result)
        digest = hashlib.sha256((self.root / "built.ko").read_bytes()).hexdigest()
        self.assertEqual(result.stdout, f"6.19.14-1 {digest}\n")
        (self.root / "built.ko").unlink()
        self.assert_success(self.lifecycle())
        records = (self.root / "workspaces").read_text().splitlines()
        workspaces = [Path(records[0]), Path(records[2])]
        if os.name != "nt":
            self.assertEqual(records[1::2], ["700", "700"])
        self.assertNotEqual(workspaces[0], workspaces[1])
        for workspace in workspaces:
            self.assertNotEqual(workspace, predictable)
            self.assertFalse(workspace.exists())
        self.assertEqual(sentinel.read_text(), "untouched\n")
        self.assertEqual((old_source / "amdgpu.ko").read_text(), "old untrusted module\n")
        self.assertIn("new module", (self.root / "built.ko").read_text())

    def test_build_failure_cleans_workspace_and_does_not_install(self):
        result = self.lifecycle(MAKE_MODE="fail")
        self.assertNotEqual(result.returncode, 0)
        workspace = Path((self.root / "workspaces").read_text().splitlines()[0])
        self.assertFalse(workspace.exists())
        self.assertFalse((self.root / "built.ko").exists())

    def test_successful_build_stdout_is_exactly_the_module_path(self):
        result = self.shell(
            '''
MODSRC="$TEST_ROOT/source"
MODDIR="$TEST_ROOT/kernel"
built="$(build_module)"
[ -f "$built" ] || exit 97
printf '%s\\n' "$built"
'''
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, (self.amdgpu / "amdgpu.ko").as_posix() + "\n")
        self.assertIn("compiler output", result.stderr)

    def test_failed_make_cannot_accept_an_old_module_in_conditional_substitution(self):
        module = self.amdgpu / "amdgpu.ko"
        module.write_text("bc250_cc_write_mode\nstale module\n")
        result = self.shell(
            '''
MODSRC="$TEST_ROOT/source"
MODDIR="$TEST_ROOT/kernel"
# Both command substitution and the conditional suppress ordinary errexit.
if built="$(build_module)"; then
    printf 'incorrectly accepted %s\\n' "$built"
    exit 98
fi
[ -z "$built" ]
[ ! -e "$MODSRC/drivers/gpu/drm/amd/amdgpu/amdgpu.ko" ]
''',
            MAKE_MODE="fail",
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "")
        self.assertFalse(module.exists())

    def test_make_failure_is_rejected_even_when_it_produces_a_module(self):
        result = self.shell(
            '''
MODSRC="$TEST_ROOT/source"
MODDIR="$TEST_ROOT/kernel"
if built="$(build_module)"; then exit 98; fi
[ -z "$built" ]
''',
            MAKE_MODE="fail-with-output",
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "")
        self.assertTrue((self.amdgpu / "amdgpu.ko").is_file())

    def test_successful_make_without_new_output_cannot_accept_an_old_module(self):
        (self.amdgpu / "amdgpu.ko").write_text("bc250_cc_write_mode\nstale module\n")
        result = self.shell(
            '''
MODSRC="$TEST_ROOT/source"
MODDIR="$TEST_ROOT/kernel"
if built="$(build_module)"; then exit 98; fi
[ -z "$built" ]
''',
            MAKE_MODE="no-output",
        )
        self.assert_success(result)
        self.assertEqual(result.stdout, "")

    def test_partial_extraction_failure_never_accepts_old_or_partial_source(self):
        # Simulate a tar that writes a plausible file and still fails (e.g. a
        # damaged archive). A prior source is also present in the workspace.
        self.command(
            "tar",
            '''#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
    if [ "$1" = -C ]; then target="$2"; break; fi
    shift
done
mkdir -p "$target/drivers/gpu/drm/amd/amdgpu"
printf 'partial source\\n' > "$target/drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c"
exit 2
''',
        )
        result = self.shell(
            '''
BUILDDIR="$(mktemp -d "$TMPDIR/extract.XXXXXXXX")"
trap 'rm -rf -- "$BUILDDIR"' EXIT
mkdir -p "$BUILDDIR/src/drivers/gpu/drm/amd/amdgpu"
printf old > "$BUILDDIR/src/drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c"
MODSRC="$BUILDDIR/src"
(extract_source "$SOURCE_PACKAGE")
printf 'extraction incorrectly accepted\\n'
'''
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(list(self.tmp.iterdir()), [])
        lifecycle = self.lifecycle()
        self.assertNotEqual(lifecycle.returncode, 0, lifecycle.stderr)
        workspace = Path((self.root / "workspaces").read_text().splitlines()[0])
        self.assertFalse(workspace.exists())
        self.assertFalse((self.root / "built.ko").exists())

    def test_root_build_refuses_before_hardware_or_download(self):
        result = self.shell("""
if (( EUID != 0 )); then
    # Simulate a root EUID in the real guard when the test runner is unprivileged.
    eval "$(declare -f require_unprivileged | sed 's/EUID/0/')"
fi
check_bc250() { printf 'unexpected hardware check'; }
do_build "$TEST_ROOT/build.ko"
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("regular user", result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertEqual(list(self.tmp.iterdir()), [])

    def source_package(self, **environment):
        checksum = hashlib.sha256(self.package.read_bytes()).hexdigest()
        return self.shell(r"""
KVER=6.19.14+deb14-amd64
VERSION=6.19.14-1
PACKAGE=linux-source-6.19
MODDIR="$TEST_ROOT/kernel"
BUILDDIR="$(mktemp -d "$TMPDIR/source-test.XXXXXXXX")"
trap 'rm -rf -- "$BUILDDIR"' EXIT
readlink() { printf '/usr/src/linux-headers-%s\n' "$KVER"; }
cat() {
    if [[ "$1" = */include/generated/utsrelease.h ]]; then
        printf '#define UTS_RELEASE "%s"\n' "$KVER"
    else
        command cat "$@"
    fi
}
dpkg-query() {
    case "$*" in
        *"-S "*) printf 'linux-binary-%s: /boot/vmlinuz-%s\n' "$KVER" "$KVER" ;;
        *linux-headers-*) printf 'installed|linux|%s' "$VERSION" ;;
        *linux-binary-*) printf 'installed|linux-signed-amd64|signed|linux (= %s)' "$IMAGE_VERSION" ;;
        *) return 1 ;;
    esac
}
apt-cache() {
    if [ "$*" = "policy $PACKAGE" ]; then
        printf '%s:\n  Version table:\n *** %s 500\n' "$PACKAGE" "$VERSION"
        printf '        500 https://example.test/debian testing/main amd64 Packages\n'
        printf '        100 /var/lib/dpkg/status\n'
        if [ "$AMBIGUOUS_REPO" = yes ]; then
            printf '        500 https://mirror.test/debian sid/main amd64 Packages\n'
        fi
        printf '     %s 500\n        500 https://example.test/debian testing/main amd64 Packages\n' "6.19.14-2"
        return
    fi
    [[ "$*" = "show $PACKAGE=$VERSION" ]] || return 91
    printf 'Package: %s\nVersion: %s\nSHA256: %s\n\n' "$PACKAGE" "$VERSION" "$DIGEST"
    if [ "$AMBIGUOUS" = yes ]; then
        printf 'Package: %s\nVersion: %s\nSHA256: %064d\n\n' "$PACKAGE" "$VERSION" 2
    fi
}
apt-get() {
    [[ "$*" = "--no-allow-unauthenticated download $PACKAGE=$VERSION" ]] || return 92
    if [ "$AUTHENTICATED" = no ]; then return 1; fi
    cp -- "$SOURCE_PACKAGE" source.deb
}
dpkg-deb() {
    case "$*" in
        "-f "*" Source") printf 'linux\n' ;;
        "-f "*" Package") printf '%s\n' "$PACKAGE" ;;
        "-f "*" Version") printf '%s\n' "$DEB_VERSION" ;;
        "-x "*)
            mkdir -p "$3/usr/src"
            cp -- "$SOURCE_PACKAGE" "$3/usr/src/$PACKAGE.tar.xz"
            ;;
        *) return 93 ;;
    esac
}
find_source
test -f "$MODSRC/drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c"
test -f "$MODSRC/drivers/gpu/drm/amd/amdkfd/Makefile"
""", **{
            "DIGEST": checksum, "DEB_VERSION": "6.19.14-1",
            "IMAGE_VERSION": "6.19.14-1", "AMBIGUOUS": "no", "AUTHENTICATED": "yes",
            "AMBIGUOUS_REPO": "no",
            **environment,
        })

    def test_exact_authenticated_package_extracts(self):
        self.assert_success(self.source_package())

    def test_mismatching_or_ambiguous_package_is_rejected(self):
        for environment, expected in (
            ({"IMAGE_VERSION": "6.19.14-2"}, "exact linux source version"),
            ({"AMBIGUOUS_REPO": "yes"}, "Expected one APT repository"),
            ({"AMBIGUOUS": "yes"}, "ambiguous APT SHA-256"),
            ({"AUTHENTICATED": "no"}, "Authenticated download failed"),
            ({"DIGEST": "0" * 64}, "SHA-256 differs"),
            ({"DEB_VERSION": "6.19.14-2"}, "exact installed version"),
        ):
            with self.subTest(environment=environment):
                result = self.source_package(**environment)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)

    def module_transaction(self, operation="install", **environment):
        payload = b"bc250_cc_write_mode\nnew module\n"
        (self.root / "input.ko").write_bytes(payload)
        checksum = hashlib.sha256(payload).hexdigest()
        return self.shell(r'''
MODPATH="$TEST_ROOT/amdgpu.ko"
TARGET="$MODPATH$EXTENSION"
modinfo() {
    if [ "$1" = -k ]; then
        printf '%s\n' "$TARGET"
    else
        command modinfo "$@"
    fi
}
if [[ "$OSTYPE" = msys* ]]; then
    # Git Bash has no flock, and Windows has different ownership semantics.
    flock() { [ "$*" = '-x 9' ]; }
    chown() { [ "$1" = "--reference=$TARGET" ]; }
fi
zstd() {
    printf 'fixture zstd\n'
    cat -- "$4"
}
mv() {
    if [[ "$*" = *"/replacement $TARGET" ]]; then
        if [ "$FAIL_RENAME" = yes ]; then return 1; fi
        [[ "$3" = "$TEST_ROOT"/.bc250-stage.*/replacement && -f "$TARGET" ]] || return 1
    fi
    command mv "$@"
}
depmod() {
    printf '%s\n' "$*" >> "$TEST_ROOT/depmod-calls"
    [ "$FAIL_DEPMOD" = no ] || [ "$(wc -l < "$TEST_ROOT/depmod-calls")" = 2 ]
}
if [ "$OPERATION" = install ]; then
    replace_module install "$DIGEST" < "$TEST_ROOT/input.ko"
else
    replace_module restore "$BACKUP"
fi
''', **{
            "OPERATION": operation, "DIGEST": checksum, "EXTENSION": "", "BACKUP": "",
            "FAIL_DEPMOD": "no", "FAIL_RENAME": "no", **environment,
        })

    def test_atomic_install_preserves_backups_for_all_module_formats(self):
        old_mtime = 1700000000
        for extension in ("", ".xz", ".zst"):
            with self.subTest(extension=extension):
                module = self.root / ("amdgpu.ko" + extension)
                module.write_bytes(b"old module")
                os.utime(module, (old_mtime, old_mtime))
                module.chmod(0o640)
                old_mode = module.stat().st_mode
                self.assert_success(self.module_transaction(EXTENSION=extension))
                backup, = self.root.glob(module.name + ".bc250-backup-*")
                self.assertEqual(backup.stat().st_mtime, old_mtime)
                if os.name != "nt":
                    self.assertEqual(backup.stat().st_mode, old_mode)
                    self.assertEqual(module.stat().st_mode, old_mode)
                self.assertEqual(backup.read_bytes(), b"old module")
                staged = module.read_bytes()
                if extension == ".xz":
                    self.assertEqual(staged[7], lzma.CHECK_CRC32)
                    staged = lzma.decompress(staged)
                if extension == ".zst":
                    self.assertTrue(staged.startswith(b"fixture zstd\n"))
                    staged = staged.removeprefix(b"fixture zstd\n")
                self.assertEqual(staged, (self.root / "input.ko").read_bytes())
                self.assertEqual(list(self.root.glob(".bc250-stage.*")), [])
                module.unlink()

    def test_depmod_failure_rolls_back_and_reindexes(self):
        module = self.root / "amdgpu.ko"
        module.write_bytes(b"old module")
        result = self.module_transaction(FAIL_DEPMOD="yes")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Restored the previous module and refreshed the module index", result.stderr)
        self.assertEqual(module.read_bytes(), b"old module")
        self.assertEqual(len((self.root / "depmod-calls").read_text().splitlines()), 2)
        backup, = self.root.glob("amdgpu.ko.bc250-backup-*")
        self.assertEqual(backup.read_bytes(), b"old module")
        self.assertEqual(list(self.root.glob(".bc250-stage.*")), [])

    def test_install_rejects_a_build_for_a_different_source_version(self):
        result = self.shell(r'''
require_root() { :; }
kernel_source_version() { printf '6.19.14-2\n'; }
replace_module() { printf 'unexpected install'; }
do_install 6.19.14-1 "$(printf '%064d' 0)"
''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match the installed kernel source version", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_rejected_artifact_leaves_module_and_index_untouched(self):
        module = self.root / "amdgpu.ko"
        module.write_bytes(b"old module")
        result = self.module_transaction(DIGEST="0" * 64)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256 does not match", result.stderr)
        self.assertEqual(module.read_bytes(), b"old module")
        self.assertFalse((self.root / "depmod-calls").exists())
        self.assertEqual(list(self.root.glob("amdgpu.ko.bc250-backup-*")), [])

    def test_failed_rename_keeps_previous_module(self):
        module = self.root / "amdgpu.ko"
        module.write_bytes(b"old module")
        result = self.module_transaction(FAIL_RENAME="yes")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Cannot atomically replace", result.stderr)
        self.assertEqual(module.read_bytes(), b"old module")
        self.assertEqual(list(self.root.glob(".bc250-stage.*")), [])

    def test_restore_selects_and_retains_requested_backup(self):
        module = self.root / "amdgpu.ko"
        module.write_bytes(b"current")
        older = self.root / "amdgpu.ko.bc250-backup-20260101"
        older.write_bytes(b"older")
        selected = self.root / "amdgpu.ko.bc250-backup-20260102"
        selected.write_bytes(b"selected")
        self.assert_success(self.module_transaction(operation="restore", BACKUP="20260102"))
        self.assertEqual(module.read_bytes(), b"selected")
        self.assertEqual(selected.read_bytes(), b"selected")
        self.assertTrue(any(p.read_bytes() == b"current" for p in self.root.glob("amdgpu.ko.bc250-backup-*")))

    def test_help_and_status_do_not_allocate_a_workspace(self):
        self.command("mktemp", "#!/usr/bin/env bash\n: > \"$TEST_ROOT/unexpected-mktemp\"\nexit 99\n")
        for name in ("lspci", "modinfo", "dmesg"):
            self.command(name, "#!/usr/bin/env bash\nexit 1\n")
        for command in ("--help", "status"):
            result = self.shell('CONF40="$TEST_ROOT/nonexistent.conf"\nmain "$CHECK_COMMAND"', CHECK_COMMAND=command)
            self.assert_success(result)
        self.assertFalse((self.root / "unexpected-mktemp").exists())
        self.assertEqual(list(self.tmp.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
