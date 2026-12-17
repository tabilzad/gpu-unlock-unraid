#!/bin/bash
# gpu-unlock-ctl, post-install and remove against a fake root.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

setup_root
FLASH="$ROOT/boot/config/plugins/gpu-unlock"
CONF="$ROOT/boot/config/modprobe.d/gpu-unlock.conf"
# shellcheck disable=SC2016 # modprobe itself expands the CMDLINE_OPTS variable
RULE='install nvidia /bin/sh /boot/config/plugins/gpu-unlock/pre-nvidia.sh; /sbin/modprobe --ignore-install nvidia $CMDLINE_OPTS'
export GU_KVER=6.18.58-Unraid
fake_bzimage 6.18.60-Unraid
fake_card 0000:01:00.0 0x2208 nvidia
fake_card 0000:02:00.0 0x1234
out="$ROOT/out.txt"

echo "ctl: pending kernel from the bzImage header"
assert "pending-kernel reads the staged kernel" test "$(ctl pending-kernel)" = 6.18.60-Unraid
rm -f "$ROOT/boot/bzimage"
assert_rc "pending-kernel without a bzimage fails" 1 ctl pending-kernel
fake_bzimage 6.18.60-Unraid

echo "ctl: hook-install"
assert_rc "hook-install succeeds" 0 ctl hook-install
assert "rule written" test "$(cat "$CONF")" = "$RULE"
assert "hook copied to the flash drive" cmp -s "$FLASH/pre-nvidia.sh" "$REPO/src/usr/local/emhttp/plugins/gpu-unlock/hook/pre-nvidia.sh"
assert "hook copy is executable" test -x "$FLASH/pre-nvidia.sh"
assert_grep "daily cron job written" '^17 4 \* \* \* /usr/local/sbin/gpu-unlock-ctl check --quiet' "$FLASH/gpu-unlock.cron"
assert_grep "minute cron job written" '^\* \* \* \* \* /usr/local/sbin/gpu-unlock-ctl check --staged' "$FLASH/gpu-unlock.cron"
assert_rc "hook-install is idempotent" 0 ctl hook-install
rm -f "$CONF"
printf 'install nvidia /bin/true\n' >"$ROOT/boot/config/modprobe.d/other.conf"
assert_rc "conflicting rule: hook-install returns 1" 1 ctl hook-install
assert "conflicting rule: ours not written" test ! -e "$CONF"
assert_grep "conflicting rule: notified" 'conflicting modprobe rule' "$ROOT/notify.log"
rm -f "$ROOT/boot/config/modprobe.d/other.conf"
assert_rc "hook-install after the conflict is gone" 0 ctl hook-install

echo "ctl: fetch"
fake_release 6.18.58-Unraid
assert_rc "fetch the running kernel's module" 0 ctl fetch
assert "module on the flash drive" test -s "$FLASH/modules/6.18.58-Unraid/gpu_unlock.ko"
assert "SHA256SUMS verifies" bash -c "cd '$FLASH/modules/6.18.58-Unraid' && sha256sum -c SHA256SUMS > /dev/null"
assert_grep "manifest carries the module version" "^module_version=$MV\$" "$FLASH/modules/6.18.58-Unraid/manifest.txt"
assert_grep "manifest carries the source" '^source=file://' "$FLASH/modules/6.18.58-Unraid/manifest.txt"
assert_grep "manifest carries the pinned SHA-256" "^sha256=$(sha256sum "$FLASH/modules/6.18.58-Unraid/gpu_unlock.ko" | cut -d' ' -f1)\$" "$FLASH/modules/6.18.58-Unraid/manifest.txt"
assert "nothing but the module is taken from the release" test "$(find "$FLASH/modules/6.18.58-Unraid" -type f | wc -l)" = 3
ctl fetch >"$out" 2>&1
assert_grep "second fetch is a no-op" 'already on the flash drive' "$out"
assert_rc "fetch --force downloads again" 0 ctl fetch --force
fake_pin 6.18.99-Unraid
assert_rc "fetch of a listed but unpublished kernel fails" 1 ctl fetch 6.18.99-Unraid
assert "unpublished kernel leaves nothing behind" test ! -e "$FLASH/modules/6.18.99-Unraid"
assert_rc "fetch rejects a non-Unraid version" 1 ctl fetch 6.18.61

echo "ctl: only the module this plugin version lists is installed"
# The module was replaced in the release, with a matching .sha256 beside it.
fake_release 6.18.61-Unraid replaced
assert "the release is consistent with itself" bash -c "cd '$ROOT/releases/6.18.61-Unraid' && sha256sum -c 'gpu_unlock-$MV-6.18.61-Unraid.ko.sha256' > /dev/null"
ctl fetch 6.18.61-Unraid >"$out" 2>&1
assert_rc "a replaced module is refused" 1 ctl fetch 6.18.61-Unraid
assert_grep "and the reason names the pin" 'is not the module this plugin version pins for 6.18.61-Unraid' "$out"
assert "a replaced module leaves nothing behind" test ! -e "$FLASH/modules/6.18.61-Unraid"
# Published, but not in this plugin version's list.
fake_release 6.18.62-Unraid unpinned
ctl fetch 6.18.62-Unraid >"$out" 2>&1
assert_rc "a module this version does not list is refused with exit 2" 2 ctl fetch 6.18.62-Unraid
assert_grep "the user is told to update the plugin" 'pins no gpu_unlock .* module for 6.18.62-Unraid' "$out"
assert_not_grep "and nothing is downloaded" 'fetching ' "$out"
assert "an unlisted module leaves nothing behind" test ! -e "$FLASH/modules/6.18.62-Unraid"
assert_rc "--force does not get around the list" 2 ctl fetch 6.18.62-Unraid --force
# A module an earlier plugin version put on the flash drive, intact by its own
# SHA256SUMS: one for a kernel this version does not list, one that is not the
# listed bytes. The boot rule would load either, so the check removes them.
for k in 6.18.62-Unraid 6.18.99-Unraid; do
  mkdir -p "$FLASH/modules/$k"
  printf 'whatever an earlier fetch accepted for %s\n' "$k" >"$FLASH/modules/$k/gpu_unlock.ko"
  printf 'kernel=%s\nmodule_version=%s\n' "$k" "$MV" >"$FLASH/modules/$k/manifest.txt"
  (cd "$FLASH/modules/$k" && sha256sum gpu_unlock.ko manifest.txt >SHA256SUMS)
done
ctl status --json >"$out" 2>/dev/null
assert_rc "status counts neither as a usable module" 0 python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if all(not m["ok"] for m in d["modules"] if m["kernel"] in ("6.18.62-Unraid", "6.18.99-Unraid")) else 1)' "$out"
ctl check --quiet >/dev/null 2>&1
# (That check also looked at the staged kernel and the firmware; the tests
# below start from a boot that has not notified about either.)
rm -f "$ROOT"/run/gpu-unlock/notified-* "$ROOT"/run/gpu-unlock/fetch-failed-*
: >"$ROOT/notify.log"
assert "check removes the module of an unlisted kernel" test ! -e "$FLASH/modules/6.18.62-Unraid"
assert "check removes a module that is not the listed one" test ! -e "$FLASH/modules/6.18.99-Unraid"
assert "check keeps the listed module" test -s "$FLASH/modules/6.18.58-Unraid/gpu_unlock.ko"
# A mirror serves the same bytes: accepted, wherever they come from.
mkdir -p "$ROOT/mirror/6.18.58-Unraid"
cp "$ROOT/releases/6.18.58-Unraid/gpu_unlock-$MV-6.18.58-Unraid.ko" "$ROOT/mirror/6.18.58-Unraid/"
printf 'RELEASE_BASE="file://%s"\n' "$ROOT/mirror" >"$FLASH/gpu-unlock.cfg"
assert_rc "a mirror with the listed bytes is accepted" 0 ctl fetch --force
assert_grep "the manifest names the mirror" "^source=file://$ROOT/mirror/" "$FLASH/modules/6.18.58-Unraid/manifest.txt"
printf 'x' >>"$ROOT/mirror/6.18.58-Unraid/gpu_unlock-$MV-6.18.58-Unraid.ko"
assert_rc "a mirror with other bytes is refused" 1 ctl fetch --force
assert "and the module on the flash drive stays" test -s "$FLASH/modules/6.18.58-Unraid/gpu_unlock.ko"
printf 'RELEASE_BASE="file://%s"\n' "$ROOT/releases" >"$FLASH/gpu-unlock.cfg"
rm -rf "$ROOT/mirror"
printf 'module_version=0.9.0\n' >"$FLASH/modules/6.18.58-Unraid/manifest.txt"
(cd "$FLASH/modules/6.18.58-Unraid" && sha256sum gpu_unlock.ko manifest.txt >SHA256SUMS)
ctl fetch >"$out" 2>&1
assert_grep "an older module version is replaced" "installed module $MV" "$out"

echo "ctl: check"
fake_release 6.18.60-Unraid
: >"$ROOT/notify.log"
assert_rc "check: firmware missing counts as a problem" 1 ctl check
assert "check fetched the staged kernel's module" test -s "$FLASH/modules/6.18.60-Unraid/gpu_unlock.ko"
assert_grep "check notified about the staged kernel" 'ready for kernel 6.18.60-Unraid' "$ROOT/notify.log"
assert_grep "check notified about missing firmware" 'firmware not generated' "$ROOT/notify.log"
fake_firmware "$FLASH/firmware"
assert_rc "check --quiet with everything present" 0 ctl check --quiet
# A staged kernel this plugin version does not list: nothing to fetch, the
# user is asked to update the plugin, once.
fake_bzimage 6.18.71-Unraid
fake_release 6.18.71-Unraid unpinned
: >"$ROOT/notify.log"
assert_rc "check with an unlisted staged kernel fails" 1 ctl check --quiet
assert "the user is asked to update the plugin first" test "$(grep -c 'update the plugin before you reboot' "$ROOT/notify.log")" = 1
assert_grep "with the kernel named" 'the next boot runs kernel 6.18.71-Unraid' "$ROOT/notify.log"
assert "nothing was fetched" test ! -e "$FLASH/modules/6.18.71-Unraid"
ctl check --quiet >/dev/null 2>&1
assert_rc "the minute job has nothing to fetch either" 1 ctl check --staged
assert "asked once this boot" test "$(grep -c 'update the plugin before you reboot' "$ROOT/notify.log")" = 1
ctl status --json >"$out" 2>/dev/null
assert_rc "json: the staged kernel is not listed, the running one is" 0 python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["module_pinned"] is True and d["pending_module_pinned"] is False and d["pending_module_present"] is False else 1)' "$out"
ctl status >"$out" 2>/dev/null
assert_grep "status text says so" 'staged kernel:  6.18.71-Unraid  module: MISSING (this plugin version pins none for it: update the plugin)' "$out"
# The plugin update arrives: its list has the kernel, and its install runs the check.
fake_pin 6.18.71-Unraid
rm -f "$ROOT/run/gpu-unlock/fetch-failed-6.18.71-Unraid"
assert_rc "after the plugin update the module is fetched" 0 ctl check --quiet
assert "the staged kernel's module is on the flash drive" test -s "$FLASH/modules/6.18.71-Unraid/gpu_unlock.ko"
rm -rf "$FLASH/modules/6.18.71-Unraid" "$ROOT/releases/6.18.71-Unraid"

# A staged kernel that is listed but whose download fails.
fake_pin 6.18.70-Unraid
fake_bzimage 6.18.70-Unraid
: >"$ROOT/notify.log"
assert_rc "check with an unpublished staged kernel fails" 1 ctl check --quiet
assert "warned once" test "$(grep -c 'no module for kernel 6.18.70-Unraid' "$ROOT/notify.log")" = 1
ctl check --quiet >/dev/null 2>&1
assert "not warned again this boot" test "$(grep -c 'no module for kernel 6.18.70-Unraid' "$ROOT/notify.log")" = 1
assert_rc "check rejects an unknown option" 1 ctl check --bogus

echo "ctl: check --staged (the minute cron job)"
RUN="$ROOT/run/gpu-unlock"
stamp="$RUN/fetch-failed-6.18.70-Unraid"
assert "a failed fetch left its stamp" test -e "$stamp"
: >"$ROOT/notify.log"
touch -d '-10 minutes' "$stamp"
assert_rc "a kernel that failed within the half hour is not tried again" 1 ctl check --staged
assert "and the stamp is untouched" test -n "$(find "$stamp" -mmin +9)"
touch -d '-31 minutes' "$stamp"
assert_rc "after half an hour it is tried again (still unpublished)" 1 ctl check --staged
assert "a new attempt refreshes the stamp" test -z "$(find "$stamp" -mmin +30)"
assert "no new notification" test ! -s "$ROOT/notify.log"
fake_release 6.18.70-Unraid
assert_rc "a fresh stamp holds even once the build is published" 1 ctl check --staged
assert "the module is not fetched yet" test ! -e "$FLASH/modules/6.18.70-Unraid"
touch -d '-31 minutes' "$stamp"
assert_rc "the next attempt fetches it" 0 ctl check --staged
assert "the staged kernel's module is on the flash drive" test -s "$FLASH/modules/6.18.70-Unraid/gpu_unlock.ko"
assert "the stamp is gone" test ! -e "$stamp"
assert_grep "the user is told the update is ready" 'ready for kernel 6.18.70-Unraid' "$ROOT/notify.log"
assert_rc "nothing to do once it is there" 0 ctl check --staged
rm -f "$ROOT/boot/bzimage"
assert_rc "nothing to do without a staged kernel" 0 ctl check --staged
fake_bzimage 6.18.58-Unraid
assert_rc "nothing to do when the staged kernel is the running one" 0 ctl check --staged
# Back to the state the tests below expect: 6.18.70 staged, not published, no module.
rm -rf "$FLASH/modules/6.18.70-Unraid" "$ROOT/releases/6.18.70-Unraid"
fake_bzimage 6.18.70-Unraid

echo "ctl: retry (post-install starts it in the background after a boot)"
: >"$ROOT/notify.log"
assert_rc "retry with no delays gives up" 1 env GU_RETRY_DELAYS= "$ROOT/usr/local/sbin/gpu-unlock-ctl" retry
assert "the pid file is gone" test ! -e "$RUN/retry.pid"
(
  sleep 1
  fake_release 6.18.70-Unraid
) &
assert_rc "retry fetches the module once the build appears" 0 env GU_RETRY_DELAYS="2 2 2" "$ROOT/usr/local/sbin/gpu-unlock-ctl" retry
wait
assert "the module is on the flash drive" test -s "$FLASH/modules/6.18.70-Unraid/gpu_unlock.ko"
assert_grep "the user is told" 'ready for kernel 6.18.70-Unraid' "$ROOT/notify.log"
echo 999999999 >"$RUN/retry.pid"
assert_rc "a stale pid file does not block a retry" 1 env GU_RETRY_DELAYS= "$ROOT/usr/local/sbin/gpu-unlock-ctl" retry
rm -rf "$FLASH/modules/6.18.70-Unraid" "$ROOT/releases/6.18.70-Unraid" "$RUN/retry.pid"

echo "ctl: status"
set_cmdline gpu_unlock.targets=0000:01:00.0
printf '[    5.0] pci 0000:01:00.0: gpu_unlock: unlocked\n[    6.0] NVRM: loading NVIDIA UNIX Open Kernel Module\n' >"$ROOT/var/log/dmesg"
ctl status --json >"$out" 2>"$ROOT/err.txt"
assert_rc "status --json is valid JSON" 0 python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out"
check_json() {
  python3 - "$out" "$1" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
expr = sys.argv[2]
sys.exit(0 if eval(expr) else 1)
EOF
}
assert "json: kernel" check_json 'd["kernel"] == "6.18.58-Unraid"'
assert "json: pending kernel" check_json 'd["pending_kernel"] == "6.18.70-Unraid"'
assert "json: module present" check_json 'd["module_present"] is True'
assert "json: pending module absent" check_json 'd["pending_module_present"] is False'
assert "json: firmware present" check_json 'd["firmware_present"] is True'
assert "json: hook installed" check_json 'd["hook_installed"] is True and d["hook_conflict"] == ""'
assert "json: targets" check_json 'd["targets"] == "0000:01:00.0"'
assert "json: cards with support flag" check_json 'sorted((c["address"], c["supported"], c["driver"]) for c in d["cards"]) == [("0000:01:00.0", True, "nvidia"), ("0000:02:00.0", False, "none")]'
assert "json: kernel log lines" check_json 'any("gpu_unlock: unlocked" in l for l in d["kernel_log"])'
assert "json: card chip, and not experimental for Ampere" check_json 'any(c["address"] == "0000:01:00.0" and c["chip"] == "GA102" and c["experimental"] is False and c["name"] == "" for c in d["cards"])'
assert "json: an unsupported card has no chip" check_json 'any(c["address"] == "0000:02:00.0" and c["chip"] == "" and c["experimental"] is False for c in d["cards"])'
assert "json: free space on the flash drive, the firmware file count, the driver" check_json 'isinstance(d["flash_free_kb"], int) and d["firmware_files"] == len("'"$FW_FILES"'".split()) and d["nvidia_loaded"] is False and d["firmware_missing"] == []'
assert "json: no firmware job" check_json 'd["firmware_job"] is False and d["firmware_job_rc"] == "" and d["firmware_phase"] == ""'
assert "the verified firmware set is remembered for the page" test -s "$ROOT/run/gpu-unlock/firmware.verified"
assert "json: modules list" check_json 'sorted(m["kernel"] for m in d["modules"]) == ["6.18.58-Unraid", "6.18.60-Unraid"] and all(m["ok"] for m in d["modules"])'
ctl status >"$out" 2>&1
assert_rc "status text runs" 0 ctl status
assert_grep "status text lists the card" '0000:01:00.0  device=0x2208  driver=nvidia  supported=yes' "$out"
assert_grep "status text shows the staged kernel" 'staged kernel:  6.18.70-Unraid' "$out"
assert_grep "status text: a missing hook record is explained" 'expected until the next boot' "$out"

echo "ctl: card names, Turing, and a kernel log with control characters"
mkdir -p "$ROOT/usr/share/hwdata" "$ROOT/proc/driver/nvidia/gpus/0000:01:00.0"
printf '10de  NVIDIA Corporation\n\t1e04  TU102 [GeForce RTX 2080 Ti]\n\t2208  GA102 [GeForce RTX 3080 Ti]\n10df  Emulex Corporation\n\t1e04  not this one\n' >"$ROOT/usr/share/hwdata/pci.ids"
fake_card 0000:05:00.0 0x1e04
ctl status --json >"$out"
assert "json: name from the PCI id database" check_json 'any(c["address"] == "0000:01:00.0" and c["name"] == "GeForce RTX 3080 Ti" for c in d["cards"])'
assert "json: Turing is experimental" check_json 'any(c["address"] == "0000:05:00.0" and c["chip"] == "TU102" and c["experimental"] is True and c["supported"] is True and c["name"] == "GeForce RTX 2080 Ti" for c in d["cards"])'
printf 'Model: \t\t NVIDIA GeForce RTX 3080 Ti\nIRQ:   \t\t 131\n' >"$ROOT/proc/driver/nvidia/gpus/0000:01:00.0/information"
ctl status >"$out" 2>&1
assert_grep "status text: chip and the name the driver reports" 'supported=yes  chip=GA102  NVIDIA GeForce RTX 3080 Ti' "$out"
printf '[    5.0] pci 0000:01:00.0: gpu_unlock: unlocked\n[    5.1] gpu_unlock: odd \033[31mbytes\001 here\n' >"$ROOT/var/log/dmesg"
ctl status --json >"$out"
assert_rc "json: still valid with control characters in the log" 0 python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out"
assert "json: the characters are dropped, the line is kept" check_json 'any(l.endswith("gpu_unlock: odd [31mbytes here") for l in d["kernel_log"])'
rm -rf "$ROOT/sys/bus/pci/devices/0000:05:00.0" "$ROOT/proc/driver" "$ROOT/usr/share/hwdata"
printf '[    5.0] pci 0000:01:00.0: gpu_unlock: unlocked\n[    6.0] NVRM: loading NVIDIA UNIX Open Kernel Module\n' >"$ROOT/var/log/dmesg"

echo "ctl: the background firmware job in the status"
printf 'building gpu-unlock/firmware-gen\ngenerating firmware 610.43.03 with gpu-unlock/firmware-gen\nfirmware-gen: both inputs match their pinned SHA-256\n' >"$ROOT/run/gpu-unlock/firmware.log"
echo $$ >"$ROOT/run/gpu-unlock/firmware.pid"
ctl status --json >"$out"
assert "json: a running job and its phase" check_json 'd["firmware_job"] is True and d["firmware_phase"] == "extract" and len(d["firmware_log"]) == 3'
echo 999999999 >"$ROOT/run/gpu-unlock/firmware.pid"
echo 1 >"$ROOT/run/gpu-unlock/firmware.rc"
ctl status --json >"$out"
assert "json: a finished job and its exit status" check_json 'd["firmware_job"] is False and d["firmware_job_rc"] == "1"'
rm -f "$ROOT/run/gpu-unlock/firmware.pid" "$ROOT/run/gpu-unlock/firmware.rc" "$ROOT/run/gpu-unlock/firmware.log"

echo "ctl: enable/disable"
assert_rc "disable" 0 ctl disable
assert "marker written" test -e "$FLASH/disabled"
assert "json: disabled" bash -c "'$ROOT/usr/local/sbin/gpu-unlock-ctl' status --json | grep -q '\"disabled\":true'"
assert_rc "enable" 0 ctl enable
assert "marker gone" test ! -e "$FLASH/disabled"

echo "ctl: firmware import"
fake_firmware "$ROOT/elsewhere"
rm -rf "$FLASH/firmware"
assert_rc "firmware import" 0 ctl firmware import "$ROOT/elsewhere"
assert "imported firmware verifies" bash -c "cd '$FLASH/firmware' && sha256sum -c SHA256SUMS > /dev/null"
rm -f "$ROOT/elsewhere/gpu-unlock/610.43.03/gsp_ga10x.bin"
assert_rc "firmware import refuses an incomplete set" 1 ctl firmware import "$ROOT/elsewhere"
assert "incomplete import left the old firmware alone" test -s "$FLASH/firmware/gpu-unlock/610.43.03/gsp_ga10x.bin"

echo "ctl: firmware generated for an earlier gpu_unlock, and damaged firmware"
fake_firmware "$FLASH/firmware" old
rm -f "$ROOT/run/gpu-unlock/notified-firmware"
: >"$ROOT/notify.log"
ctl check >"$out" 2>&1
assert_grep "check: the five-file set is incomplete" 'firmware 610.43.03: incomplete (generate it again' "$out"
assert_grep "check: notified to generate again" 'generate the firmware again' "$ROOT/notify.log"
ctl status --json >"$out"
assert "json: firmware_state incomplete" check_json 'd["firmware_state"] == "incomplete" and d["firmware_present"] is False'
ctl status >"$out" 2>&1
assert_grep "status text: incomplete firmware" 'INCOMPLETE (generated for an earlier gpu_unlock' "$out"
"$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/post-install" >"$out" 2>&1
assert_grep "post-install summary: incomplete firmware" 'firmware 610.43.03: incomplete, generate it again' "$out"
fake_firmware "$ROOT/elsewhere" old
ctl firmware import "$ROOT/elsewhere" >"$out" 2>&1
assert_rc "firmware import refuses the five-file set" 1 ctl firmware import "$ROOT/elsewhere"
assert_grep "firmware import names a missing file" 'gsp_tu10x.bin' "$out"
fake_firmware "$FLASH/firmware"
head -c 10 /dev/urandom >>"$FLASH/firmware/gpu-unlock/610.43.03/gsp_tu10x.bin"
ctl status --json >"$out"
assert "json: firmware_state damaged" check_json 'd["firmware_state"] == "damaged" and d["firmware_present"] is False'
ctl check >"$out" 2>&1
assert_grep "check: damaged firmware reported" 'firmware 610.43.03: damaged' "$out"
fake_firmware "$FLASH/firmware"
ctl check >"$out" 2>&1
assert_grep "check: the full set is present" 'firmware 610.43.03: present' "$out"

echo "ctl: targets"
set_cmdline
assert "no targets: source none" bash -c "'$ROOT/usr/local/sbin/gpu-unlock-ctl' status --json | grep -q '\"targets_source\":\"none\"'"
assert_rc "targets set: one supported card" 0 ctl targets set 0000:01:00.0
assert "targets file written" test "$(cat "$FLASH/targets")" = 0000:01:00.0
assert_rc "targets set: unsupported card refused" 1 ctl targets set 0000:02:00.0
assert_rc "targets set: absent card refused" 1 ctl targets set 0000:09:00.0
assert_rc "targets set: garbage refused" 1 ctl targets set 'all;reboot'
assert "refusals leave the file alone" test "$(cat "$FLASH/targets")" = 0000:01:00.0
assert_rc "targets set all" 0 ctl targets set all
ctl targets >"$out"
assert_grep "targets show: from the file" '^all (from ' "$out"
ctl status --json >"$out"
assert "json: targets from the file" check_json 'd["targets"] == "all" and d["targets_source"] == "file"'
set_cmdline gpu_unlock.targets=0000:01:00.0
ctl status --json >"$out"
assert "json: command line overrides" check_json 'd["targets"] == "0000:01:00.0" and d["targets_source"] == "cmdline"'
set_cmdline
assert_rc "targets clear" 0 ctl targets clear
assert "targets file gone" test ! -e "$FLASH/targets"

echo "ctl: per-card verdicts and the boot report"
fake_card 0000:03:00.0 0x2204
ctl targets set all >/dev/null
printf 'loaded: gpu_unlock for 6.18.58-Unraid\n' >"$ROOT/run/gpu-unlock/hook.status"
cat >"$ROOT/var/log/dmesg" <<'EOF'
[   41.198220] gpu_unlock: failure kernel/gpu_unlock/unlock_610.c:1309 unlock_transaction_reset error=-5
[   41.198301] pci 0000:03:00.0: firmware did not stop; keeping its DMA buffers until power off
[   41.198305] pci 0000:03:00.0: gpu_unlock: unlock failed (-5)
[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked
[   42.000000] NVRM: loading NVIDIA UNIX Open Kernel Module for x86_64  615.78.08
EOF
ctl status --json >"$out"
assert "json: unlocked verdict" check_json 'any(v["address"] == "0000:01:00.0" and v["state"] == "unlocked" and v["power_off"] is False for v in d["verdicts"])'
# The module kept the card: the NVIDIA driver cannot load it this boot.
assert "json: a kept card is a blocked failure, not a power-off case" check_json 'any(v["address"] == "0000:03:00.0" and v["state"] == "failed" and v["blocked"] is True and v["power_off"] is False and v["reason"] == "unlock failed (-5); the module kept the card, so the NVIDIA driver could not load it this boot" for v in d["verdicts"])'
assert "json: nvidia_blocked, no power off" check_json 'd["nvidia_blocked"] is True and d["power_off_required"] is False'
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report"
assert_rc "report" 0 ctl report
assert_grep "report: alert on the blocked driver" 'unlock failed and the NVIDIA driver could not load' "$ROOT/notify.log"
assert_grep "report: says the card is held back" 'held back from the next boot' "$ROOT/notify.log"
ctl report >/dev/null
assert "report: once per boot" test "$(grep -c 'NVIDIA driver could not load' "$ROOT/notify.log")" = 1
ctl status >"$out"
assert_grep "status text: blocked verdict" '0000:03:00.0: failed (unlock failed (-5); the module kept the card.*NVIDIA DRIVER BLOCKED' "$out"
cat >"$ROOT/var/log/dmesg" <<'EOF'
[   41.199010] pci 0000:03:00.0: card already initialised since power on (WPR2 enabled); power off first
[   41.199020] pci 0000:03:00.0: gpu_unlock: unlock failed (-16)
[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked
EOF
ctl status --json >"$out"
assert "json: WPR2 verdict" check_json 'any(v["address"] == "0000:03:00.0" and v["power_off"] is True and v["blocked"] is False and "WPR2" in v["reason"] for v in d["verdicts"])'
assert "json: power_off_required" check_json 'd["power_off_required"] is True and d["nvidia_blocked"] is False'
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report"
ctl report >/dev/null
assert_grep "report: alert on power off" 'power off required' "$ROOT/notify.log"
ctl report >/dev/null
assert "report: once per boot" test "$(grep -c 'power off required' "$ROOT/notify.log")" = 1

echo "ctl: held-back cards and chips the module is known to fail on"
fake_card 0000:04:00.0 0x1e07 nvidia
ctl status --json >"$out"
assert "json: a Turing card is known bad" check_json 'any(c["address"] == "0000:04:00.0" and c["chip"] == "TU102" and c["supported"] is True and c["known_bad"] is True for c in d["cards"])'
assert "json: the Ampere card is not" check_json 'any(c["address"] == "0000:01:00.0" and c["known_bad"] is False and c["held"] is False for c in d["cards"])'
assert "json: the note names the fix and the issue" check_json 'd["known_bad_chips"] == "TU102 TU104 TU106" and "294" in d["known_bad_note"] and d["known_bad_url"].startswith("https://github.com/Zagitta/gpu-unlock/issues/")'
assert "json: a known-bad card gets no verdict under all" check_json 'not any(v["address"] == "0000:04:00.0" for v in d["verdicts"])'
assert_rc "targets set refuses a known-bad card" 1 ctl targets set 0000:04:00.0
ctl targets set 0000:04:00.0 2>"$out" || true
assert_grep "and says why" "is a TU102 card, and gpu_unlock $MV fails on Turing" "$out"
ctl status >"$out"
assert_grep "status text flags the chip" 'chip=TU102.*KNOWN TO FAIL with gpu_unlock' "$out"
ctl hook-install >/dev/null
assert_grep "hook-install writes the ids for the hook" '^ids=.*1e07' "$FLASH/known-bad"
assert_grep "keyed to the module version" "^module_version=$MV\$" "$FLASH/known-bad"
mkdir -p "$FLASH/held"
printf 'module_version=%s\nkernel=6.18.58-Unraid\nreason=unlock failed (-19); the module kept the card\n' "$MV" >"$FLASH/held/0000:03:00.0"
printf 'module_version=0.1.0\nkernel=old\nreason=old\n' >"$FLASH/held/0000:01:00.0"
ctl status --json >"$out"
assert "json: the held card is listed" check_json 'd["held"] == [{"address": "0000:03:00.0", "kernel": "6.18.58-Unraid", "reason": "unlock failed (-19); the module kept the card"}]'
assert "json: and flagged among the cards" check_json 'any(c["address"] == "0000:03:00.0" and c["held"] is True for c in d["cards"])'
assert "json: a held card gets no verdict" check_json 'not any(v["address"] == "0000:03:00.0" for v in d["verdicts"])'
assert "a marker of another module version is dropped" test ! -e "$FLASH/held/0000:01:00.0"
# The boot in which the hook wrote the marker: the card still gets its verdict.
printf 'loaded: gpu_unlock for 6.18.58-Unraid, targets=0000:01:00.0,0000:03:00.0 (from the settings page); per-card result in the kernel log; the unlock kept 0000:03:00.0, held back from the next boot so the NVIDIA driver loads again\n' >"$ROOT/run/gpu-unlock/hook.status"
cat >"$ROOT/var/log/dmesg" <<'EOF'
[   35.801076] pci 0000:03:00.0: handover refused: incomplete transaction; BME_off=1 command=0x102 config_result=0; BAR ownership and DMA buffers retained until power off
[   35.832772] pci 0000:03:00.0: gpu_unlock: unlock failed (-19)
[   35.900000] pci 0000:01:00.0: gpu_unlock: unlocked
EOF
ctl status --json >"$out"
assert "json: a card held back during this boot keeps this boot's verdict" check_json 'any(v["address"] == "0000:03:00.0" and v["blocked"] is True for v in d["verdicts"]) and d["nvidia_blocked"] is True'
assert "json: the targets of the hook's status line decide the verdicts" check_json 'sorted(v["address"] for v in d["verdicts"]) == ["0000:01:00.0", "0000:03:00.0"]'
printf 'loaded: gpu_unlock for 6.18.58-Unraid\n' >"$ROOT/run/gpu-unlock/hook.status"
ctl status >"$out"
assert_grep "status text: held back section" '=== held back' "$out"
assert_rc "release rejects a malformed address" 1 ctl targets release 'x;y'
assert_rc "release" 0 ctl targets release 0000:03:00.0
assert "the marker is gone" test ! -e "$FLASH/held/0000:03:00.0"
printf 'module_version=%s\nkernel=k\nreason=r\n' "$MV" >"$FLASH/held/0000:03:00.0"
assert_rc "release all" 0 ctl targets release all
assert "every marker is gone" test -z "$(ls -A "$FLASH/held")"
rm -rf "$ROOT/sys/bus/pci/devices/0000:04:00.0"
cat >"$ROOT/var/log/dmesg" <<'EOF'
[   41.199010] pci 0000:03:00.0: card already initialised since power on (WPR2 enabled); power off first
[   41.199020] pci 0000:03:00.0: gpu_unlock: unlock failed (-16)
[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked
EOF
cat >"$ROOT/var/log/dmesg" <<'EOF'
[   41.101000] pci 0000:03:00.0: Direct firmware load for gpu-unlock/610.43.03/gsp_ga10x.bin failed with error -2
[   41.101010] pci 0000:03:00.0: gpu_unlock: firmware load failed (-2)
[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked
EOF
ctl status --json >"$out"
assert "json: firmware failure verdict" check_json 'any(v["address"] == "0000:03:00.0" and v["state"] == "failed" and v["reason"] == "firmware load failed (-2)" and v["power_off"] is False for v in d["verdicts"])'
assert "json: no power off this time" check_json 'd["power_off_required"] is False'
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report"
ctl report >/dev/null
assert_grep "report: warning on failure" '1 card(s) failed to unlock' "$ROOT/notify.log"
printf '[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked\n[   41.201400] pci 0000:03:00.0: gpu_unlock: unlocked\n' >"$ROOT/var/log/dmesg"
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report"
ctl report >/dev/null
assert_grep "report: success notification" '2 card(s) unlocked' "$ROOT/notify.log"
ctl status >"$out"
assert_grep "status text: verdict line" '0000:03:00.0: unlocked' "$out"
printf 'skipped: no cards chosen\n' >"$ROOT/run/gpu-unlock/hook.status"
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report"
ctl report >/dev/null
assert "report: silent when the hook did not load" test ! -s "$ROOT/notify.log"

echo "ctl: a card held by another driver, and verdicts once the ring buffer forgot the boot"
fake_card 0000:04:00.0 0x2206 vfio-pci
ctl targets set all >/dev/null
printf 'loaded: gpu_unlock for 6.18.58-Unraid\n' >"$ROOT/run/gpu-unlock/hook.status"
cat >"$ROOT/var/log/dmesg" <<'EOF2'
[   41.201337] pci 0000:01:00.0: gpu_unlock: unlocked
[   41.201400] pci 0000:03:00.0: gpu_unlock: unlocked
[   41.201500] pci 0000:04:00.0: gpu_unlock: unlock failed (-16)
EOF2
ctl status --json >"$out"
assert "json: a driver-bound card is skipped, not failed" check_json 'any(v["address"] == "0000:04:00.0" and v["state"] == "skipped" and "vfio-pci" in v["reason"] and v["power_off"] is False for v in d["verdicts"])'
: >"$ROOT/notify.log"
rm -f "$ROOT/run/gpu-unlock/notified-report" "$ROOT/run/gpu-unlock/kernel.log"
ctl report >/dev/null
assert_grep "report: the skipped card does not spoil the success notification" '2 card(s) unlocked' "$ROOT/notify.log"
assert_not_grep "report: no failure warning for the skipped card" 'failed to unlock' "$ROOT/notify.log"
assert "report: kernel log lines kept in /run" test -s "$ROOT/run/gpu-unlock/kernel.log"
: >"$ROOT/var/log/dmesg"
ctl status --json >"$out"
assert "json: verdicts survive an empty ring buffer" check_json 'any(v["address"] == "0000:01:00.0" and v["state"] == "unlocked" for v in d["verdicts"])'
assert "json: the kernel log comes from the kept copy" check_json 'any("gpu_unlock: unlocked" in l for l in d["kernel_log"])'
printf '[   41.201500] pci 0000:03:00.0: gpu_unlock: unlock failed (-16)\n' >"$ROOT/var/log/dmesg"
ctl status --json >"$out"
assert "json: -16 on a card without a driver stays a failure" check_json 'any(v["address"] == "0000:03:00.0" and v["state"] == "failed" and v["reason"] == "unlock failed (-16)" for v in d["verdicts"])'
rm -rf "$ROOT/sys/bus/pci/devices/0000:04:00.0" "$ROOT/run/gpu-unlock/kernel.log"
ctl targets set 0000:01:00.0 >/dev/null
printf '[    5.0] pci 0000:01:00.0: gpu_unlock: unlocked\n[    6.0] NVRM: loading NVIDIA UNIX Open Kernel Module\n' >"$ROOT/var/log/dmesg"
set_cmdline gpu_unlock.targets=0000:01:00.0

echo "post-install and remove"
rm -f "$RUN/retry.log"
"$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/post-install" >"$out" 2>&1
assert_rc "post-install exits 0" 0 "$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/post-install"
assert_grep "post-install summary: module" "module $MV for 6.18.58-Unraid: on the flash drive" "$out"
# The staged kernel (6.18.70) has no build: post-install started the retry in
# the background (with no delays in the tests, it gives up at once).
for _ in $(seq 1 50); do
  [ -s "$RUN/retry.log" ] && break
  sleep 0.1
done
assert_grep "post-install started the retry for the staged kernel" 'still no module' "$RUN/retry.log"
fake_release 6.18.70-Unraid
ctl fetch --pending >/dev/null
rm -f "$RUN/retry.log"
"$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/post-install" >/dev/null 2>&1
sleep 0.3
assert "no retry when every module is there" test ! -e "$RUN/retry.log"
rm -rf "$FLASH/modules/6.18.70-Unraid" "$ROOT/releases/6.18.70-Unraid"
assert_grep "post-install summary: firmware" 'firmware 610.43.03: on the flash drive' "$out"
assert_grep "post-install summary: targets" 'targets: 0000:01:00.0' "$out"
"$ROOT/usr/local/emhttp/plugins/gpu-unlock/scripts/remove" >"$out" 2>&1
assert "remove: rule gone" test ! -e "$CONF"
assert "remove: modules gone" test ! -e "$FLASH/modules"
assert "remove: hook copy gone" test ! -e "$FLASH/pre-nvidia.sh"
assert "remove: cron gone" test ! -e "$FLASH/gpu-unlock.cron"
assert "remove: firmware kept" test -s "$FLASH/firmware/gpu-unlock/610.43.03/gsp_ga10x.bin"
assert "remove: settings kept" test -s "$FLASH/gpu-unlock.cfg"
assert "remove: RAM side gone" test ! -e "$ROOT/usr/local/emhttp/plugins/gpu-unlock" -a ! -e "$ROOT/usr/local/sbin/gpu-unlock-ctl"
assert_grep "remove: tells what was kept" 'Kept, because they are yours' "$out"

echo "uninstall --purge"
rm -rf "$ROOT"
setup_root
export GU_KVER=6.18.58-Unraid
FLASH="$ROOT/boot/config/plugins/gpu-unlock"
CONF="$ROOT/boot/config/modprobe.d/gpu-unlock.conf"
ctl hook-install >/dev/null
fake_firmware "$FLASH/firmware"
assert_rc "uninstall --purge" 0 ctl uninstall --purge
assert "purge removed the plugin directory" test ! -e "$FLASH"
assert "purge removed the rule" test ! -e "$CONF"

rm -rf "$ROOT"
finish
