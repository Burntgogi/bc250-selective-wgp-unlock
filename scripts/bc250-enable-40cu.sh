#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# bc250-enable-40cu.sh — Build and install a patched amdgpu for 40 CU on BC-250
#
# Usage:
#   ./bc250-enable-40cu.sh build ./amdgpu.ko  # unprivileged; prints source version and SHA-256
#   sudo ./bc250-enable-40cu.sh install SOURCE_VERSION SHA256 < ./amdgpu.ko
#   sudo ./bc250-enable-40cu.sh enable    # set 40 CU mode and reboot
#   sudo ./bc250-enable-40cu.sh disable   # return to stock 24 CU and reboot
#   sudo ./bc250-enable-40cu.sh status    # show current CU state
#   sudo ./bc250-enable-40cu.sh restore   # restore original amdgpu module
#
# Requirements: Debian kernel headers and authenticated APT metadata, gcc, make, kmod.
# Patch baseline: Debian Forky kernel 6.19.14+deb14-amd64
#
# Derived from duggasco/bc250-40cu-unlock; downstream mode7 changes by this repository.
# License: GPL-2.0-only. See ../LICENSES/GPL-2.0-only.txt.

set -euo pipefail

KVER="$(uname -r)"
MODDIR="/lib/modules/${KVER}"
MODPATH="${MODDIR}/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko"
MODSRC=""
BUILDDIR=""
CONF40="/etc/modprobe.d/bc250-40cu.conf"
BC250_PCI_ID="13fe"

info()  { printf '\033[0;32m[+]\033[0m %s\n' "$*" >&2; }
warn()  { printf '\033[0;33m[!]\033[0m %s\n' "$*" >&2; }
err()   { printf '\033[0;31m[E]\033[0m %s\n' "$*" >&2; }
die()   { err "$@"; exit 1; }

write_param_patch() {
    cat > "$1" << 'ENDPARAM'

/* BC-250 CU control: clears or reduces harvest mask + enables SPI dispatch WGPs */
static int bc250_cc_write_mode;
module_param(bc250_cc_write_mode, int, 0444);
MODULE_PARM_DESC(bc250_cc_write_mode,
	"BC-250: 0=off 1=probe-SE0SH0 2=clear-SE0SH0 3=40CU-clear-all-SAs 4=probe-all-SAs 5=32CU-wgp4-off 6=32CU-wgp3-off 7=coherent-disable-cus");
#define BC250_PCI_DEVICE_ID 0x13FE

ENDPARAM
}

write_cc_patch() {
    cat > "$1" << 'ENDCC'

	/* BC-250: control harvested CUs — CC (enumeration) + SPI (dispatch) + RLC (power)
	 * Stock BC-250 exposes 3 WGP/SH = 24 CU. Full mode exposes 5 WGP/SH = 40 CU.
	 * 32CU modes expose 4 WGP/SH: 2 SE * 2 SH/SE * 4 WGP/SH * 2 CU/WGP.
	 */
	if (bc250_cc_write_mode > 0 && adev->pdev->device == BC250_PCI_DEVICE_ID) {
		int bc_se, bc_sh;
		for (bc_se = 0; bc_se < adev->gfx.config.max_shader_engines; bc_se++) {
			for (bc_sh = 0; bc_sh < adev->gfx.config.max_sh_per_se; bc_sh++) {
				u32 bc_cc_orig, bc_cc_after, bc_spi_orig, bc_spi_after;
				u32 bc_cc_target = 0;
				u32 bc_wgp_mask = 0x1f;
				u32 bc_target_cu = 40;
				u32 bc_disable_wgp = 0;
				if (bc250_cc_write_mode == 2 && (bc_se > 0 || bc_sh > 0))
					continue;
				if (bc250_cc_write_mode == 5) {
					bc_cc_target = 0x00100000;
					bc_wgp_mask = 0x0f;
					bc_target_cu = 32;
				} else if (bc250_cc_write_mode == 6) {
					bc_cc_target = 0x00080000;
					bc_wgp_mask = 0x17;
					bc_target_cu = 32;
				} else if (bc250_cc_write_mode == 7) {
					bc_disable_wgp = disable_masks[bc_se * 2 + bc_sh] & 0x1f;
					bc_cc_target = bc_disable_wgp << GC_USER_SHADER_ARRAY_CONFIG__INACTIVE_WGPS__SHIFT;
					bc_wgp_mask = 0x1f & ~bc_disable_wgp;
					bc_target_cu = 0;
				}
				gfx_v10_0_select_se_sh(adev, bc_se, bc_sh, 0xffffffff, 0);
				bc_cc_orig = RREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG);
				WREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG, bc_cc_target);
				bc_cc_after = RREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG);
				bc_spi_orig = RREG32_SOC15(GC, 0, mmSPI_PG_ENABLE_STATIC_WGP_MASK);
				WREG32_SOC15(GC, 0, mmSPI_PG_ENABLE_STATIC_WGP_MASK, bc_wgp_mask);
				bc_spi_after = RREG32_SOC15(GC, 0, mmSPI_PG_ENABLE_STATIC_WGP_MASK);
				WREG32_SOC15(GC, 0, mmRLC_PG_ALWAYS_ON_WGP_MASK, bc_wgp_mask);
				if (bc250_cc_write_mode == 1 || bc250_cc_write_mode == 4) {
					WREG32_SOC15(GC, 0, mmCC_GC_SHADER_ARRAY_CONFIG, bc_cc_orig);
					WREG32_SOC15(GC, 0, mmSPI_PG_ENABLE_STATIC_WGP_MASK, bc_spi_orig);
					dev_info(adev->dev,
						"bc250-40cu-probe: se=%d sh=%d CC=0x%08x->0x%08x SPI=0x%08x->0x%08x (restored)",
						bc_se, bc_sh, bc_cc_orig, bc_cc_after, bc_spi_orig, bc_spi_after);
				} else {
					dev_info(adev->dev,
						"bc250-cu-enable: mode=%d target_cu=%u se=%d sh=%d CC=0x%08x->0x%08x SPI=0x%08x->0x%08x WGP_MASK=0x%08x",
						bc250_cc_write_mode, bc_target_cu, bc_se, bc_sh,
						bc_cc_orig, bc_cc_after, bc_spi_orig, bc_spi_after,
						bc_wgp_mask);
				}
			}
		}
		gfx_v10_0_select_se_sh(adev, 0xffffffff, 0xffffffff, 0xffffffff, 0);
	}

ENDCC
}

check_bc250() {
    if ! lspci -nn 2>/dev/null | grep -qi "${BC250_PCI_ID}"; then
        warn "No BC-250 (PCI ID 13fe) detected. This patch is BC-250 specific."
        printf "Continue anyway? [y/N] "
        read -r ans
        case "$ans" in y|Y) ;; *) exit 1 ;; esac
    fi
}

require_unprivileged() {
    (( EUID != 0 )) || die "Run build as a regular user, without sudo."
}

require_root() {
    (( EUID == 0 )) || die "Run $1 with sudo."
}

check_deps() {
    local command
    for command in gcc make apt-cache apt-get dpkg-query dpkg-deb sha256sum modinfo; do
        command -v "$command" >/dev/null || die "Missing dependency: $command"
    done
    [ -d "$MODDIR/build" ] || die "Missing linux-headers-${KVER}"
}

extract_source() {
    local srcpkg="$1"
    local source_dir
    source_dir="$(mktemp -d "${BUILDDIR}/source.XXXXXXXX")" ||
        die "Cannot create private source directory"
    info "Extracting kernel source from ${srcpkg}..."
    # amdgpu's Kbuild includes makefiles and headers from sibling AMD drivers.
    if ! tar --force-local -xf "$srcpkg" -C "$source_dir" --strip-components=1 \
        --wildcards '*/drivers/gpu/drm/amd/'; then
        die "Failed to extract kernel source from ${srcpkg}"
    fi
    [ -f "${source_dir}/drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c" ] ||
        die "Kernel source package does not contain gfx_v10_0.c"
    MODSRC="$source_dir"
}

kernel_source_version() {
    local header image headers_path kernel_release status source version built_using
    headers_path="$(readlink -e -- "$MODDIR/build")" || die "Cannot resolve the kernel headers"
    [ "$headers_path" = "/usr/src/linux-headers-${KVER}" ] ||
        die "The running kernel does not use the expected Debian header package"
    kernel_release="$(cat "$headers_path/include/generated/utsrelease.h")" ||
        die "Cannot read the installed headers' kernel release"
    [ "$kernel_release" = "#define UTS_RELEASE \"$KVER\"" ] ||
        die "Installed header release does not match ${KVER}"

    header="$(dpkg-query -W -f='${db:Status-Status}|${source:Package}|${source:Version}' \
        "linux-headers-${KVER}")" || die "Cannot identify the installed kernel header package"
    IFS='|' read -r status source version <<< "$header"
    [[ "$header" != *$'\n'* && "$status" = installed && "$source" = linux &&
       "$version" =~ ^[0-9][0-9a-zA-Z.+:~-]*$ ]] ||
        die "Cannot determine a unique Debian linux source version from the installed headers"

    image="$(dpkg-query -S "/boot/vmlinuz-${KVER}")" || die "Cannot identify the installed kernel image package"
    [[ "$image" != *$'\n'* && "$image" = *": /boot/vmlinuz-${KVER}" ]] ||
        die "Cannot determine a unique installed kernel image package"
    image="${image%: *}"
    [[ "$image" =~ ^linux-(image|binary)-[a-zA-Z0-9.+~-]+(:[a-z0-9-]+)?$ ]] ||
        die "Unexpected Debian kernel image package: $image"
    image="$(dpkg-query -W -f='${db:Status-Status}|${source:Package}|${source:Version}|${Built-Using}' \
        "$image")" || die "Cannot read metadata from the installed kernel image"
    IFS='|' read -r status source kernel_release built_using <<< "$image"
    [[ "$image" != *$'\n'* && "$status" = installed ]] || die "Kernel image package is not installed"
    if [ "$source" = linux ]; then
        [ "$kernel_release" = "$version" ] || die "Kernel image and headers have different source versions"
    else
        # A signed Debian image names its linux build in Built-Using.
        [[ "$source" = linux-signed-* && "$built_using" = "linux (= $version)" ]] ||
            die "Signed kernel image does not identify the headers' exact linux source version"
    fi
    printf '%s\n' "$version"
}

find_source() {
    local series version package policy repository_count metadata checksum downloaded deb_source
    local -a packages archives
    local -x LC_ALL=C
    [[ "$KVER" =~ ^([0-9]+\.[0-9]+) ]] || die "Cannot determine the kernel source series"
    series="${BASH_REMATCH[1]}"
    version="$(kernel_source_version)" || die "Cannot verify the running kernel's source version"
    package="linux-source-${series}"
    policy="$(apt-cache policy "$package")" || die "Cannot read repository metadata for $package"
    # apt-cache show can collapse identical version strings from different indexes.
    # Count the repositories for this version in policy output before trusting a record.
    repository_count="$(awk -v ver="$version" '
        $1 == "***" && NF == 3 { selected = ($2 == ver); next }
        NF == 2 && $2 ~ /^-?[0-9]+$/ { selected = ($1 == ver); next }
        selected && $1 ~ /^-?[0-9]+$/ && $NF == "Packages" { count++ }
        END { print count + 0 }
    ' <<< "$policy")"
    [ "$repository_count" = 1 ] ||
        die "Expected one APT repository for ${package}=${version}; found $repository_count"
    metadata="$(apt-cache show "${package}=${version}")" ||
        die "Cannot find ${package}=${version} in the configured APT indexes"
    checksum="$(awk -v pkg="$package" -v ver="$version" '
        BEGIN { RS = ""; FS = "\n" }
        {
            name = version = hash = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^Package: /) name = substr($i, 10)
                if ($i ~ /^Version: /) version = substr($i, 10)
                if ($i ~ /^SHA256: /) hash = substr($i, 9)
            }
            if (name == pkg && version == ver && hash != "") print hash
        }
    ' <<< "$metadata" | sort -u)"
    [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] ||
        die "Missing or ambiguous APT SHA-256 for ${package}=${version}"

    info "Downloading ${package}=${version} from an authenticated APT repository..."
    (cd "$BUILDDIR" && apt-get --no-allow-unauthenticated download "${package}=${version}" >&2) ||
        die "Authenticated download failed for ${package}=${version}"
    packages=("$BUILDDIR"/*.deb)
    [[ "${#packages[@]}" = 1 && -f "${packages[0]}" && ! -L "${packages[0]}" ]] ||
        die "Expected exactly one downloaded source package"
    downloaded="${packages[0]}"
    printf '%s  %s\n' "$checksum" "$downloaded" | sha256sum --check --status ||
        die "Downloaded kernel source package SHA-256 differs from APT metadata"

    deb_source="$(dpkg-deb -f "$downloaded" Source)" || die "Cannot read kernel source package metadata"
    [[ "$(dpkg-deb -f "$downloaded" Package)" = "$package" &&
       "$(dpkg-deb -f "$downloaded" Version)" = "$version" &&
       ( "$deb_source" = linux || "$deb_source" = "linux ($version)" ) ]] ||
        die "Downloaded package does not contain linux source from the exact installed version"

    dpkg-deb -x "$downloaded" "$BUILDDIR/package" || die "Cannot extract the verified source package"
    archives=("$BUILDDIR/package/usr/src/$package".tar.*)
    [[ "${#archives[@]}" = 1 && -f "${archives[0]}" && ! -L "${archives[0]}" ]] ||
        die "Expected exactly one source archive in the verified package"
    extract_source "${archives[0]}"
    SOURCE_VERSION="$version"
}

patch_source() {
    local gfx="${MODSRC}/drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c"
    [ -f "$gfx" ] || die "gfx_v10_0.c not found at ${gfx}"

    if grep -q 'bc250_cc_write_mode' "$gfx"; then
        if grep -q 'coherent-disable-cus' "$gfx"; then
            info "Source already has coherent selective BC-250 patch."
            return 0
        fi
        command -v python3 >/dev/null 2>&1 ||
            die "Source has an older BC-250 patch without mode7 and python3 is needed to upgrade it."
        info "Upgrading older BC-250 source patch to coherent selective mode7."
        cp "$gfx" "${gfx}.pre-bc250-mode7-$(date +%Y%m%d%H%M%S)"

        local cc_file
        cc_file="$(mktemp "${BUILDDIR}/cc.XXXXXXXX")"
        write_cc_patch "$cc_file"
        python3 - "$gfx" "$cc_file" <<'PY'
import pathlib
import re
import sys

gfx = pathlib.Path(sys.argv[1])
cc_file = pathlib.Path(sys.argv[2])
text = gfx.read_text(encoding="utf-8", errors="surrogateescape")
cc_block = cc_file.read_text(encoding="utf-8", errors="surrogateescape").strip("\n")

desc = (
    'MODULE_PARM_DESC(bc250_cc_write_mode,\n'
    '\t"BC-250: 0=off 1=probe-SE0SH0 2=clear-SE0SH0 '
    '3=40CU-clear-all-SAs 4=probe-all-SAs 5=32CU-wgp4-off '
    '6=32CU-wgp3-off 7=coherent-disable-cus");'
)
text, desc_count = re.subn(
    r'MODULE_PARM_DESC\(bc250_cc_write_mode,\n\t"BC-250: .*?"\);',
    desc,
    text,
    count=1,
    flags=re.S,
)
if desc_count != 1:
    raise SystemExit("failed to update MODULE_PARM_DESC")

start_markers = (
    "\t/* BC-250: unlock harvested CUs",
    "\t/* BC-250: control harvested CUs",
)
start = -1
for marker in start_markers:
    start = text.find(marker)
    if start >= 0:
        break
if start < 0:
    raise SystemExit("failed to locate existing BC-250 patch block")

end = text.find("\n\n\tfor (i = 0;", start)
if end < 0:
    raise SystemExit("failed to locate end of existing BC-250 patch block")

text = text[:start] + cc_block + text[end:]
gfx.write_text(text, encoding="utf-8", errors="surrogateescape")
PY
        rm -f "$cc_file"
        grep -q 'coherent-disable-cus' "$gfx" || die "Failed to upgrade source patch to mode7."
        return 0
    fi

    info "Patching gfx_v10_0.c..."
    cp "$gfx" "${gfx}.orig"

    # Step 1: insert module parameter before '#include "amdgpu.h"'
    if ! grep -q '#include "amdgpu.h"' "$gfx"; then
        die "Cannot find anchor: #include amdgpu.h"
    fi

    local param_file
    param_file="$(mktemp "${BUILDDIR}/param.XXXXXXXX")"
    write_param_patch "$param_file"
    sed -i "/#include \"amdgpu.h\"/r ${param_file}" "$gfx"
    rm -f "$param_file"

    # Step 2: insert CC write block in gfx_v10_0_get_cu_info after mutex_lock
    local cc_file
    cc_file="$(mktemp "${BUILDDIR}/cc.XXXXXXXX")"
    write_cc_patch "$cc_file"

    awk -v insertfile="$cc_file" '
    /static.*gfx_v10_0_get_cu_info/ { maybe_func = 1 }
    maybe_func && /;/ { maybe_func = 0 }
    maybe_func && /^[[:space:]]*\{/ {
        in_cu_info = 1
        maybe_func = 0
    }
    in_cu_info && /mutex_lock/ && !inserted {
        print
        while ((getline line < insertfile) > 0) print line
        close(insertfile)
        inserted = 1
        next
    }
    { print }
    ' "$gfx" > "${gfx}.new"

    if grep -q 'coherent-disable-cus' "${gfx}.new" && grep -q 'bc250-cu-enable' "${gfx}.new"; then
        mv "${gfx}.new" "$gfx"
        rm -f "$cc_file"
        info "Patch applied successfully."
    else
        rm -f "${gfx}.new" "$cc_file"
        mv "${gfx}.orig" "$gfx"
        die "Failed to insert CC write block. Kernel source layout may differ."
    fi
}

build_module() {
    local amdgpu_dir="${MODSRC}/drivers/gpu/drm/amd/amdgpu"
    [ -d "$amdgpu_dir" ] || die "amdgpu source directory not found"

    local built="${amdgpu_dir}/amdgpu.ko"
    # /usr/src may contain an earlier build; never accept its module as new output.
    rm -f -- "$built" || die "Cannot remove previous amdgpu.ko"
    info "Building amdgpu module for kernel ${KVER} (2-5 min)..."
    if ! make -C "${MODDIR}/build" M="$amdgpu_dir" -j"$(nproc)" modules 2>&1 | tail -5 >&2; then
        die "amdgpu module compilation failed"
    fi
    [ -f "$built" ] || die "Build failed - amdgpu.ko not produced"

    verify_module "$built"

    info "Build successful: ${built} ($(du -h "$built" | cut -f1))"
    echo "$built"
}

module_target() {
    local candidate target=""
    for candidate in "$MODPATH" "$MODPATH.zst" "$MODPATH.xz"; do
        if [[ -e "$candidate" || -L "$candidate" ]]; then
            [[ -z "$target" && -f "$candidate" && ! -L "$candidate" ]] ||
                die "Expected one regular installed amdgpu module for ${KVER}"
            target="$candidate"
        fi
    done
    [ -n "$target" ] || die "Cannot find the existing amdgpu module for ${KVER}"
    printf '%s\n' "$target"
}

verify_module() {
    local module="$1" vermagic module_name parameters
    vermagic="$(modinfo -F vermagic "$module")" || die "Cannot read module vermagic"
    module_name="$(modinfo -F name "$module")" || die "Cannot read module name"
    parameters="$(modinfo -F parm "$module")" || die "Cannot read module parameters"
    [[ "${vermagic%% *}" = "$KVER" && "$module_name" = amdgpu ]] &&
        grep -q '^bc250_cc_write_mode:' <<< "$parameters" ||
        die "Build is not a patched amdgpu module for the running kernel ${KVER}"
}

stage_module() {
    local raw="$1" stage="$2" target="$3" checksum="$4"
    cat > "$raw" || die "Cannot stage the build on the target filesystem"
    printf '%s  %s\n' "$checksum" "$raw" | sha256sum --check --status ||
        die "Module SHA-256 does not match the build"
    verify_module "$raw"

    case "$target" in
        *.zst) zstd -q -c -- "$raw" > "$stage" || die "Cannot compress the module with zstd" ;;
        *.xz)  xz --check=crc32 --lzma2=dict=1MiB -c -- "$raw" > "$stage" ||
                   die "Cannot compress the module with xz" ;;
        *)     mv -T -- "$raw" "$stage" || die "Cannot prepare the uncompressed module" ;;
    esac
    chown --reference="$target" -- "$stage" && chmod --reference="$target" -- "$stage" ||
        die "Cannot set the staged module's ownership and permissions"
}

finish_module_transaction() {
    local result="$1"
    if [ "$rollback" = yes ]; then
        if [[ "$work/previous" -ef "$target" ]] || mv -fT -- "$work/previous" "$target"; then
            if depmod -a "$KVER"; then
                warn "Restored the previous module and refreshed the module index."
            else
                err "Previous module restored at $target, but depmod failed again. Run sudo depmod -a $KVER before rebooting."
            fi
        else
            err "Automatic rollback failed. The previous module is backed up at $backup."
        fi
    fi
    rm -rf -- "$work"
    return "$result"
}

replace_module() (
    local operation="$1" argument="$2" target work backup indexed resolved active rollback=no
    local -a backups
    export LC_ALL=C
    # Keep install and restore serialized on this module directory.
    exec 9< "${MODPATH%/*}" || die "Cannot open the installed module directory"
    flock -x 9 || die "Cannot lock the installed module directory"
    target="$(module_target)" || die "Cannot select an unambiguous amdgpu module"
    work="$(mktemp -d "${target%/*}/.bc250-stage.XXXXXXXX")" || die "Cannot create same-filesystem staging directory"
    trap 'finish_module_transaction "$?"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [ "$operation" = restore ]; then
        backups=("$target".bc250-backup-*)
        if [ -n "$argument" ]; then backups=("${target}.bc250-backup-${argument}"); fi
        [[ -f "${backups[0]}" && ! -L "${backups[0]}" ]] || die "Cannot find a regular rollback backup"
        cp -aT -- "${backups[0]}" "$work/replacement" || die "Cannot stage the rollback backup"
    else
        active="$(modinfo -k "$KVER" -n amdgpu)" || die "Cannot locate amdgpu from the module index"
        indexed="$(readlink -e -- "$active")" && resolved="$(readlink -e -- "$target")" &&
            [ "$indexed" = "$resolved" ] || die "The amdgpu module index points to a different module"
        stage_module "$work/amdgpu.ko" "$work/replacement" "$target" "$argument"
    fi

    backup="${target}.bc250-backup-$(date -u +%Y%m%dT%H%M%S%NZ)-${work##*.}"
    ln -T -- "$target" "$work/previous" || die "Cannot retain the installed module for rollback"
    cp -aT -- "$work/previous" "$work/backup" && ln -T -- "$work/backup" "$backup" ||
        die "Cannot preserve a rollback backup"
    info "Previous module saved at $backup"

    rollback=yes
    mv -fT -- "$work/replacement" "$target" || die "Cannot atomically replace $target"
    depmod -a "$KVER" || die "depmod failed for $KVER"
    rollback=no
    info "Module in place at ${target}"
)

do_build() (
    require_unprivileged
    [[ "$#" = 1 && "$1" = *.ko ]] || die "Usage: $0 build OUTPUT.ko"
    local output="$1" built checksum SOURCE_VERSION temp_root="${TMPDIR:-/tmp}"
    check_bc250
    check_deps
    BUILDDIR="$(mktemp -d "$temp_root/bc250-build.XXXXXXXX")" || die "Cannot create private build directory"
    trap 'rm -rf -- "$BUILDDIR"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    unset APT_CONFIG
    find_source
    patch_source
    built="$(build_module)" || die "Cannot build amdgpu module"
    (umask 077; set -C; cat -- "$built" > "$output") ||
        die "Cannot write a new module to $output"
    checksum="$(sha256sum < "$output")" || die "Cannot hash the built module"
    info "Build complete. Pass the source version and SHA-256 below to install."
    printf '%s %s\n' "$SOURCE_VERSION" "${checksum%% *}"
)

do_install() {
    require_root install
    [[ "$#" = 2 && "$2" =~ ^[0-9a-fA-F]{64}$ ]] ||
        die "Usage: sudo $0 install SOURCE_VERSION SHA256 < OUTPUT.ko"
    local expected
    expected="$(kernel_source_version)" || die "Cannot verify the installed kernel source version"
    [ "$1" = "$expected" ] || die "Build source version $1 does not match the installed kernel source version $expected"
    replace_module install "${2,,}" || return
    info "Refresh the initramfs if it contains amdgpu, then reboot to apply."
}

do_enable() {
    require_root enable
    printf '# BC-250 40 CU re-enablement\noptions amdgpu bc250_cc_write_mode=3\n' > "$CONF40"
    info "40 CU mode configured in ${CONF40}"
    if ! ( set +o pipefail; modinfo amdgpu 2>/dev/null | grep -qa 'bc250_cc_write_mode' ); then
        warn "Patched module not detected. Build and install it first. See $0 --help."
        rm -f "$CONF40"
        exit 1
    fi
    info "Rebooting..."
    sleep 2
    reboot
}

do_disable() {
    require_root disable
    rm -f "$CONF40"
    info "40 CU config removed. Rebooting to stock 24 CU..."
    sleep 2
    reboot
}

do_restore() {
    require_root restore
    [[ "$#" -le 1 && "${1:-}" =~ ^[a-zA-Z0-9-]*$ ]] ||
        die "Usage: sudo $0 restore [BACKUP_SUFFIX]"
    replace_module restore "${1:-}" || return
    rm -f -- "$CONF40" || die "Module restored, but cannot remove $CONF40"
    info "Module restored. Refresh the initramfs if it contains amdgpu, then reboot to apply."
}

do_status() {
    printf '\033[1m=== BC-250 CU Status ===\033[0m\n\n'

    if lspci -nn 2>/dev/null | grep -qi "${BC250_PCI_ID}"; then
        printf '  PCI device:     \033[0;32mBC-250 detected\033[0m\n'
    else
        printf '  PCI device:     \033[0;31mBC-250 not found\033[0m\n'
    fi

    if ( set +o pipefail; modinfo amdgpu 2>/dev/null | grep -qa 'bc250_cc_write_mode' ); then
        printf '  amdgpu module:  \033[0;32mpatched\033[0m\n'
    else
        printf '  amdgpu module:  \033[0;33mstock (unpatched)\033[0m\n'
    fi

    local mode
    mode="$(cat /sys/module/amdgpu/parameters/bc250_cc_write_mode 2>/dev/null || echo 'N/A')"
    printf '  write_mode:     %s\n' "$mode"

    local cu_line
    cu_line="$(dmesg 2>/dev/null | grep 'active_cu_number' | tail -1 || true)"
    if [ -n "$cu_line" ]; then
        local cus
        cus="$(echo "$cu_line" | grep -o 'active_cu_number [0-9]*' | awk '{print $2}')"
        if [ "$cus" = "40" ]; then
            printf '  active CUs:     \033[0;32m\033[1m40\033[0m (full die)\n'
        elif [ "$cus" = "24" ]; then
            printf '  active CUs:     \033[0;33m24\033[0m (stock)\n'
        else
            printf '  active CUs:     %s\n' "$cus"
        fi
    fi

    if [ -f "$CONF40" ]; then
        if grep -q 'bc250_cc_write_mode=7' "$CONF40"; then
            printf '  modprobe conf:  \033[0;32m%s (coherent selective mode)\033[0m\n' "$CONF40"
        elif grep -q 'bc250_cc_write_mode=3' "$CONF40"; then
            printf '  modprobe conf:  \033[0;32m%s (40 CU enabled)\033[0m\n' "$CONF40"
        else
            printf '  modprobe conf:  \033[0;32m%s (BC-250 config present)\033[0m\n' "$CONF40"
        fi
    else
        printf '  modprobe conf:  (none - stock mode)\n'
    fi
    echo ""
}

main() {
case "${1:-}" in
    build)   shift; do_build "$@" ;;
    install) shift; do_install "$@" ;;
    enable)  do_enable ;;
    disable) do_disable ;;
    restore) shift; do_restore "$@" ;;
    status)  do_status ;;
    *)
        echo "BC-250 40 CU Re-enablement Tool"
        echo ""
        echo "Usage: ./scripts/bc250-enable-40cu.sh <command>"
        echo ""
        echo "  build OUTPUT.ko        Verify source and build a module as a regular user"
        echo "  install VERSION SHA256 Install from stdin (sudo)"
        echo "  enable    Activate 40 CU mode and reboot"
        echo "  disable   Return to stock 24 CU and reboot"
        echo "  status    Show current CU state"
        echo "  restore [BACKUP_SUFFIX] Restore the oldest backup or select one (sudo)"
        echo ""
        echo "Selective mode:"
        echo "  ./scripts/bc250-mode7-mask.sh module-check"
        echo "  ./scripts/bc250-wgp-autotest.sh queue singles"
        ;;
esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
