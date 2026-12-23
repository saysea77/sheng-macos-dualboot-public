#!/usr/bin/env bash
set -euo pipefail

# Local M4 incremental builder for Xiaomi Pad 6S Pro (sheng) macOS 27.3
# Usage:
#   UNIXNU_UNIQUE_CHIP_ID=<16hex> UNIXNU_LAB_PASSWORD=<pw> bash build_m4.sh [12gb|8gb|16gb] [routeB_223|routeA_168]

SHENG_RAM_GB="${1:-12gb}"
FP_ROUTE="${2:-routeB_223}"

case "$SHENG_RAM_GB" in
  8gb)  OWNED_MEM_HEX="0x180000000" ;;
  12gb) OWNED_MEM_HEX="0x240000000" ;;
  16gb) OWNED_MEM_HEX="0x280000000" ;;
  *) echo "Unsupported RAM tier: $SHENG_RAM_GB (use 8gb|12gb|16gb)" >&2; exit 1 ;;
esac

if [[ ! ${UNIXNU_UNIQUE_CHIP_ID:-} =~ ^[0-9a-fA-F]{16}$ || ${UNIXNU_UNIQUE_CHIP_ID:-} == 0000000000000000 || -z ${UNIXNU_LAB_PASSWORD:-} ]]; then
  echo "ERROR: Please export UNIXNU_UNIQUE_CHIP_ID (16 hex chars) and UNIXNU_LAB_PASSWORD before running." >&2
  exit 1
fi

export http_proxy="${http_proxy:-http://127.0.0.1:7897}"
export https_proxy="${https_proxy:-http://127.0.0.1:7897}"
unset all_proxy
eval "$(/opt/homebrew/bin/brew shellenv)"
export PATH="$(brew --prefix rustup)/bin:$HOME/.cargo/bin:$(brew --prefix python@3.14)/libexec/bin:$(brew --prefix bison)/bin:$PATH"
export DEVELOPER_DIR="$(xcode-select -p)"
export UNIXNU_IPSW_JOBS=16

CORE_REF="6a8a3639b16b2bae452034e3701b03d8d9a4b111"
DEVICE_REF="7ef60815836d540da312697b89712956094d2a77"
UEFI_REF="f8cd5789f33614fabee0901fbb512b050efbaa58"
LINUX_PART_BYTES="124748038144"
DATA_GIB="90"

WS="$HOME/sheng-work"
OUT_DIR="$HOME/Desktop/sheng_out_${SHENG_RAM_GB}_${FP_ROUTE}"
REPORT="$OUT_DIR/pr_integration_report.txt"
mkdir -p "$WS" "$OUT_DIR"
: > "$REPORT"

echo "=== M4 Build Start: RAM=$SHENG_RAM_GB OWNED_MEM=$OWNED_MEM_HEX FP_ROUTE=$FP_ROUTE ===" | tee -a "$REPORT"

clone_or_reset() {
  local dest=$1 repo=$2 ref=$3
  if [[ ! -d "$dest/.git" ]]; then
    git init -q "$dest"
    git -C "$dest" remote add origin "https://github.com/UniXNU/$repo.git"
    git -C "$dest" fetch --depth 1 origin "$ref"
  else
    git -C "$dest" fetch --depth 1 origin "$ref" 2>/dev/null || true
    git -C "$dest" reset --hard HEAD >/dev/null 2>&1 || true
    git -C "$dest" clean -fd -e .cache -e out >/dev/null 2>&1 || true
  fi
  git -C "$dest" checkout -B sheng/full-integration "$ref"
  git -C "$dest" config user.name "sheng-builder"
  git -C "$dest" config user.email "builder@local"
  echo "PINNED $repo $(git -C "$dest" rev-parse HEAD)" | tee -a "$REPORT"
}

clone_or_reset "$WS/UniXNU" UniXNU "$CORE_REF"
clone_or_reset "$WS/UniXNU-sheng" UniXNU-sheng "$DEVICE_REF"
clone_or_reset "$WS/uefi-sheng" uefi-sheng "$UEFI_REF"

git -C "$WS/UniXNU" submodule update --init --recursive --depth 1
git -C "$WS/UniXNU-sheng" submodule update --init --recursive --depth 1
git -C "$WS/uefi-sheng" submodule update --init --recursive --depth 1

cat > /tmp/filter_pr_diff.py <<'PYF'
import sys
raw = sys.stdin.read()
out = []
skip = False
for line in raw.splitlines(True):
    if line.startswith('diff --git '):
        parts = line.strip().split()
        bpath = parts[-1][2:] if len(parts) >= 4 and parts[-1].startswith('b/') else ''
        skip = (bpath == 'porting.toml' or bpath.startswith('reports/') or bpath.endswith('.md'))
    if not skip:
        out.append(line)
sys.stdout.write(''.join(out))
PYF

try_apply_pr() {
  local dir=$1 repo=$2 pr=$3 required=${4:-0}
  echo ">>> Trying PR ${repo}#${pr}" | tee -a "$REPORT"
  local patch="/tmp/pr_${repo}_${pr}.patch"
  if [[ ! -s "$patch" ]]; then
    if ! curl -fsSL --retry 2 "https://github.com/UniXNU/${repo}/pull/${pr}.diff" | python3 /tmp/filter_pr_diff.py > "$patch"; then
      rm -f "$patch"
      echo "PR_DEFERRED ${repo}#${pr} reason=diff_fetch_failed" | tee -a "$REPORT"
      [[ "$required" == "1" ]] && exit 1
      return 0
    fi
  fi
  if [[ ! -s "$patch" ]]; then
    echo "PR_SKIPPED ${repo}#${pr} reason=docs_only_empty_code_diff" | tee -a "$REPORT"
    [[ "$required" == "1" ]] && exit 1
    return 0
  fi
  if git -C "$dir" apply --3way --whitespace=nowarn "$patch" 2>>"$REPORT"; then
    git -C "$dir" add -A
    git -C "$dir" commit -m "Integrate ${repo}#${pr} (full PR diff)" --allow-empty >/dev/null 2>&1 || true
    echo "PR_APPLIED ${repo}#${pr} bytes=$(wc -c < "$patch")" | tee -a "$REPORT"
    return 0
  fi
  git -C "$dir" reset --hard HEAD >/dev/null 2>&1 || true
  git -C "$dir" clean -fd -e .cache -e out >/dev/null 2>&1 || true
  echo "PR_DEFERRED ${repo}#${pr} reason=apply_conflict" | tee -a "$REPORT"
  [[ "$required" == "1" ]] && exit 1
  return 0
}

prep_sub() {
  local d=$1
  [ -d "$d/.git" ] || [ -f "$d/.git" ] || return 1
  git -C "$d" reset --hard HEAD >/dev/null 2>&1 || true
  git -C "$d" clean -fd >/dev/null 2>&1 || true
  git -C "$d" config user.name "sheng-builder"
  git -C "$d" config user.email "builder@local"
  git -C "$d" checkout -B sheng/full-integration HEAD >/dev/null 2>&1 || true
}

for pr in 380 427 387 388 391 372 373 389 390 393 405; do
  try_apply_pr "$WS/UniXNU" UniXNU "$pr"
done

if prep_sub "$WS/UniXNU-sheng/drivers/QcomDwc3"; then try_apply_pr "$WS/UniXNU-sheng/drivers/QcomDwc3" QcomDwc3 6; fi
if prep_sub "$WS/UniXNU-sheng/drivers/ShengUfs"; then try_apply_pr "$WS/UniXNU-sheng/drivers/ShengUfs" ShengUfs 17; fi
if prep_sub "$WS/UniXNU-sheng/drivers/ShengNovatekTouch"; then try_apply_pr "$WS/UniXNU-sheng/drivers/ShengNovatekTouch" ShengNovatekTouch 6; fi
if prep_sub "$WS/UniXNU-sheng/drivers/ShengHidInput"; then try_apply_pr "$WS/UniXNU-sheng/drivers/ShengHidInput" ShengHidInput 8; fi
if prep_sub "$WS/UniXNU-sheng/drivers/QcomIris"; then try_apply_pr "$WS/UniXNU-sheng/drivers/QcomIris" QcomIris 4; fi
if prep_sub "$WS/UniXNU-sheng/drivers/Ath12kWifi"; then try_apply_pr "$WS/UniXNU-sheng/drivers/Ath12kWifi" Ath12kWifi 14; fi

for sub_spec in \
  "$WS/UniXNU/drivers/GopFramebuffer:GopFramebuffer:20,21" \
  "$WS/UniXNU/drivers/Adreno740:Adreno740:35" \
  "$WS/UniXNU/drivers/AdrenoMetal:AdrenoMetal:89,90,85,86,87,88" \
  "$WS/UniXNU/drivers/NativeMetal:NativeMetal:100,92,89,108" \
  "$WS/UniXNU/drivers/DarwinBoot:DarwinBoot:9" \
  "$WS/UniXNU/drivers/RamBlock:RamBlock:8,9"; do
  IFS=':' read -r sdir srepo sprs <<< "$sub_spec"
  if prep_sub "$sdir"; then
    IFS=',' read -ra pr_arr <<< "$sprs"
    for pr in "${pr_arr[@]}"; do try_apply_pr "$sdir" "$srepo" "$pr"; done
  fi
done

for pr in 294 291 280 247 200 260 164 165 196; do
  try_apply_pr "$WS/UniXNU-sheng" UniXNU-sheng "$pr"
done

if [[ "$SHENG_RAM_GB" == "16gb" ]]; then
  try_apply_pr "$WS/UniXNU-sheng" UniXNU-sheng 199
else
  echo "PR_SKIPPED UniXNU-sheng#199 reason=16gb_only_current_${SHENG_RAM_GB}" | tee -a "$REPORT"
fi

if [[ "$FP_ROUTE" == "routeB_223" ]]; then
  try_apply_pr "$WS/UniXNU-sheng" UniXNU-sheng 223 1
  if ! grep -rq "SFAuthorizationPluginView" "$WS/UniXNU-sheng"; then
    echo "ERROR: SFAuthorizationPluginView missing after #223!" | tee -a "$REPORT"
    exit 1
  fi
  echo "PR223_VERIFIED SFAuthorizationPluginView=present" | tee -a "$REPORT"
elif [[ "$FP_ROUTE" == "routeA_168" ]]; then
  try_apply_pr "$WS/UniXNU-sheng" UniXNU-sheng 168 1
fi

cat > /tmp/patch_m4.py <<'PYEOF'
import os, sys
from pathlib import Path

ws = Path(sys.argv[1])
data_gib = sys.argv[2]
part_bytes = int(sys.argv[3])
owned_mem = os.environ["OWNED_MEM_HEX"]
ram_gb = os.environ["SHENG_RAM_GB"]

def replace_once(path: Path, old: str, new: str):
    text = path.read_text()
    count = text.count(old)
    assert count == 1, f"{path}: expected 1 match for {old!r}, got {count}"
    path.write_text(text.replace(old, new, 1))
    print(f"PATCHED {path.name}")

replace_once(ws / "UniXNU-sheng/drivers/ShengUfs/RootLayout.h",
             'static const char wanted[] = "userdata";',
             'static const char wanted[] = "linux";')
replace_once(ws / "UniXNU-sheng/package/SourceStorage.cpp",
             'native_ufs_part_find("userdata",',
             'native_ufs_part_find("linux",')

bt = ws / "UniXNU-sheng/board.toml"
bt_txt = bt.read_text()
bt_txt = bt_txt.replace('"data_gib" = 210', f'"data_gib" = {data_gib}', 1)
bt_txt = bt_txt.replace('"max_image_bytes" = 202375168', '"max_image_bytes" = 201326592', 1)
bt_txt = bt_txt.replace('"timeout" = 1', '"timeout" = 0', 1)
bt_txt = bt_txt.replace('"aks-keybag=1"', '"aks-keybag=0"')
assert bt_txt.count('"owned_memory_size" = "0x180000000"') == 1
bt_txt = bt_txt.replace('"owned_memory_size" = "0x180000000"', f'"owned_memory_size" = "{owned_mem}"', 1)
bt.write_text(bt_txt)
print(f"PATCHED board.toml RAM={ram_gb} owned_memory_size={owned_mem} aks-keybag=0")

replace_once(ws / "UniXNU/scripts/unixnu/userdata.py",
             "capacity = (spec['last_lba'] - spec['first_lba'] + 1) * spec.get('lba_bytes', 4096)",
             f"capacity = {part_bytes}")

seed_py = ws / "UniXNU/scripts/make-macos-data-seed.py"
helper = '''
def add_zh_cn_defaults(mount, user_name=None, uid=501, gid=20):
    global_path = mount / 'Library/Preferences/.GlobalPreferences.plist'
    gprefs = plistlib.loads(global_path.read_bytes()) if global_path.is_file() else {}
    gprefs['AppleLanguages'] = ['zh-Hans-CN']
    gprefs['AppleLocale'] = 'zh_CN'
    gprefs['AppleTextDirection'] = False
    write_root(global_path, plistlib.dumps(gprefs, fmt=plistlib.FMT_BINARY), 0o644)

    ld_disabled = mount / 'private/var/db/com.apple.xpc.launchd/disabled.plist'
    ld_disabled.parent.mkdir(parents=True, exist_ok=True)
    dp = plistlib.loads(ld_disabled.read_bytes()) if ld_disabled.is_file() else {}
    dp['com.openssh.sshd'] = False
    write_root(ld_disabled, plistlib.dumps(dp, fmt=plistlib.FMT_XML), 0o644)

    localtime = mount / 'private/etc/localtime'
    localtime.parent.mkdir(parents=True, exist_ok=True)
    if localtime.exists() or localtime.is_symlink():
        localtime.unlink()
    os.symlink('/var/db/timezone/zoneinfo/Asia/Shanghai', localtime)
    os.lchown(localtime, 0, 0)

    if user_name:
        uprefs_dir = mount / 'Users' / user_name / 'Library/Preferences'
        uprefs_dir.mkdir(parents=True, exist_ok=True)
        ugp = uprefs_dir / '.GlobalPreferences.plist'
        ug = plistlib.loads(ugp.read_bytes()) if ugp.is_file() else {}
        ug['AppleLanguages'] = ['zh-Hans-CN']
        ug['AppleLocale'] = 'zh_CN'
        ug['AppleMeasurementUnits'] = 'Centimeters'
        ug['AppleMetricUnits'] = True
        ug['AppleTemperatureUnit'] = 'Celsius'
        ugp.write_bytes(plistlib.dumps(ug, fmt=plistlib.FMT_BINARY))
        os.chown(ugp, uid, gid)
        ugp.chmod(0o600)

        ss = uprefs_dir / 'com.apple.screensaver.plist'
        ss.write_bytes(plistlib.dumps({'askForPassword': 0, 'askForPasswordDelay': 0}, fmt=plistlib.FMT_BINARY))
        os.chown(ss, uid, gid)
        ss.chmod(0o600)

        tim = uprefs_dir / 'com.apple.TextInputMenu.plist'
        tim.write_bytes(plistlib.dumps({'visible': True}, fmt=plistlib.FMT_BINARY))
        os.chown(tim, uid, gid)
        tim.chmod(0o600)

        hitoolbox = uprefs_dir / 'com.apple.HIToolbox.plist'
        abc = {'InputSourceKind': 'Keyboard Layout', 'KeyboardLayout ID': 252, 'KeyboardLayout Name': 'ABC'}
        scim_bundle = {'Bundle ID': 'com.apple.inputmethod.SCIM', 'InputSourceKind': 'Keyboard Input Method'}
        pinyin = {'Bundle ID': 'com.apple.inputmethod.SCIM', 'Input Mode': 'com.apple.inputmethod.SCIM.ITABC', 'InputSourceKind': 'Input Mode'}
        hitoolbox.write_bytes(plistlib.dumps({
            'AppleCurrentKeyboardLayoutInputSourceID': 'com.apple.keylayout.ABC',
            'AppleEnabledInputSources': [abc, scim_bundle, pinyin],
            'AppleInputSourceHistory': [pinyin, abc],
            'AppleSelectedInputSources': [pinyin],
        }, fmt=plistlib.FMT_BINARY))
        os.chown(hitoolbox, uid, gid)
        hitoolbox.chmod(0o600)
'''
replace_once(seed_py, "def add_keyboard_types(mount, entries):", helper + "\n\ndef add_keyboard_types(mount, entries):")
replace_once(seed_py, "            remove_volume_logs(scratch)",
             "            add_zh_cn_defaults(scratch, args.user.split(':', 1)[0] if args.user else None)\n            remove_volume_logs(scratch)")

fb_serial = ws / "uefi-sheng/Silicon/Silicium/SiliciumPkg/Library/FrameBufferSerialPortLib/FrameBufferSerialPortLib.c"
replace_once(fb_serial, "  EFI_FRAME_BUFFER_POSITION *CurrentPosition;",
             "  volatile BOOLEAN _quiet_fb = TRUE;\n  if (_quiet_fb) { (VOID)FbBase; (VOID)FbLength; (VOID)Character; return; }\n  EFI_FRAME_BUFFER_POSITION *CurrentPosition;")

menu_c = ws / "UniXNU/package/UniXNUPkg/Library/UniXNULib/Menu.c"
replace_once(menu_c, "  UniXNUUiDrawFrame (Ui, Config);",
             '  if (RemainingMs == 0) {\n    UniXNULog ("menu: timeout 0, silent boot default");\n    return Config->DefaultIndex;\n  }\n  UniXNUUiDrawFrame (Ui, Config);')

darwin_c = ws / "UniXNU/drivers/DarwinBoot/DarwinBootPkg/Driver/DarwinBoot.c"
replace_once(darwin_c, '#include "LoaderInputs.h"',
             '#include "LoaderInputs.h"\nSTATIC UINTN QuietDarwinPrint (IN CONST CHAR16 *Format, ...) { (VOID)Format; return 0; }\n#undef Print\n#define Print QuietDarwinPrint')
dc_txt = darwin_c.read_text()
darwin_c.write_text(dc_txt.replace("DEBUG ((DEBUG_ERROR,", "DEBUG ((DEBUG_VERBOSE,"))
PYEOF
OWNED_MEM_HEX="$OWNED_MEM_HEX" SHENG_RAM_GB="$SHENG_RAM_GB" python3 /tmp/patch_m4.py "$WS" "$DATA_GIB" "$LINUX_PART_BYTES" | tee -a "$REPORT"

cd "$WS/UniXNU"
llvm=$(brew --prefix llvm@22)
lld=$(brew --prefix lld@22)
mkdir -p .cache/edk2-llvm22
for tool in clang llvm-lib llvm-rc; do ln -sfn "$llvm/bin/$tool" ".cache/edk2-llvm22/$tool"; done
ln -sfn "$lld/bin/lld-link" .cache/edk2-llvm22/lld-link
export CLANG_BIN="$PWD/.cache/edk2-llvm22/"

./unixnu defconfig sheng_macos_defconfig -D ../UniXNU-sheng --os macos-27
./unixnu fetch --os macos-27
for mf in out/feeds/mu_basecore-*/BaseTools/Source/C/VfrCompile/GNUmakefile; do
  if [ -f "$mf" ] && ! grep -q '^\.NOTPARALLEL:' "$mf"; then printf '\n.NOTPARALLEL:\n' >> "$mf"; fi
done
python3 ../UniXNU-sheng/scripts/prepare-macos-install.py
../UniXNU-sheng/scripts/package.sh --os macos-27 --ram "$SHENG_RAM_GB" --uefi ../uefi-sheng

target=out/sheng/macos-27.3-26C5035r/sheng_macos
boot_src="$target/boot/boot-${SHENG_RAM_GB}.img"
[ -f "$boot_src" ] || boot_src="$target/boot/boot.img"
cp "$boot_src" "$OUT_DIR/boot.img"
cp "$target/package.manifest.json" "$OUT_DIR/package.manifest.json"
cp "$target/runtime/data.dbr" "$OUT_DIR/data.dbr"

python3 - <<'PYEOF'
import re
from pathlib import Path
p = Path("../UniXNU-sheng/board.toml")
t = p.read_text()
m = re.search(r'("fingerprint=1")(\s*\])', t)
assert m
p.write_text(t[:m.start()] + m.group(1) + ', "data-reset=1"' + m.group(2) + t[m.end():])
PYEOF

./unixnu build payload -D ../UniXNU-sheng --os macos-27 --uefi ../uefi-sheng --data-ramdisk "$target/runtime/data.dbr"
./unixnu bootimg -D ../UniXNU-sheng --os macos-27 --uefi ../uefi-sheng
cp "$target/boot/boot.img" "$OUT_DIR/boot_init.img"

cd "$OUT_DIR"
shasum -a 256 boot.img boot_init.img data.dbr package.manifest.json pr_integration_report.txt > SHA256SUMS
ls -lh "$OUT_DIR"
echo "=== M4_BUILD_PASS: $OUT_DIR ==="
