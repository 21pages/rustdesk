set -euo pipefail
base=$(dirname "$0")
sed "s/REBOOTS/$REBOOTS/g" "$base/probe.ps1" >tools/probe.ps1
genisoimage -quiet -J -r -V DIAGNOSTICS -o tools.iso tools
mformat -C -i answer.img -f 1440 ::
sed "s/LOGONS/$((REBOOTS+3))/g;s/GUESTPASSWORD/Aa9$(openssl rand -hex 16)/g" "$base/answer.xml" | mcopy -i answer.img - ::/Autounattend.xml
qemu-img create -q -f qcow2 guest.qcow2 48G
touch serial.txt
qemu-system-x86_64 -machine pc,accel=kvm -cpu host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time \
  -smp 4 -m 6G -rtc base=utc -boot order=c,once=d -display none -vga std \
  -drive file=guest.qcow2,format=qcow2,if=ide,index=0,cache=writeback \
  -drive file=windows.iso,media=cdrom,if=ide,index=2,readonly=on \
  -drive file=tools.iso,media=cdrom,if=ide,index=3,readonly=on \
  -drive file=answer.img,format=raw,if=floppy \
  -nic "user,model=e1000e,ipv6=off${GUEST_MAC:+,mac=$GUEST_MAC}" -serial file:serial.txt \
  -monitor unix:qmon,server=on,wait=off &
vm=$!
trap 'kill "$vm" 2>/dev/null || true' EXIT
for attempt in $(seq 1 $((300+REBOOTS*18))); do
  sleep 5
  if grep -q '^RD ' serial.txt; then
    # QEMU may still be writing the last line. Only advance the cursor past its newline.
    perl -ne 'print "$1\n" if /\A(RD [a-zA-Z0-9 =_-]+)\r?\n\z/' serial.txt >metrics.txt
    tail -n "+$((${lines:-0}+1))" metrics.txt
    lines=$(wc -l <metrics.txt)
    if grep -q '^RD FAIL' metrics.txt; then exit 1; fi
    if grep -q '^RD COMPLETE' metrics.txt; then
      test "$(grep -c '^RD boot=' metrics.txt)" = "$((REBOOTS+1))"
      exit 0
    fi
  fi
  kill -0 "$vm"
  if (( attempt % 12 == 0 )); then
    echo "VM elapsed $((attempt*5))s, disk usage $(du -h guest.qcow2 | cut -f1), CPU time $(ps -p "$vm" -o time=)"
    if (( attempt >= 60 && $(stat -c %b guest.qcow2) < 2048 )); then
      echo 'Windows setup did not begin writing to the guest disk'
      exit 1
    fi
    if [[ -n ${lines:-} && "$lines" == "${last_lines:-0}" ]]; then
      idle=$((${idle:-0}+1))
      if (( idle >= 4 )); then
        echo 'No new guest observations for four minutes'
        exit 1
      fi
    else
      idle=0
    fi
    if ! grep -q '^RD ' serial.txt || [[ ${last_lines:-0} == "${lines:-0}" ]]; then
      python3 - <<'PY'
import socket, time
with socket.socket(socket.AF_UNIX) as s:
    s.connect("qmon")
    s.sendall(b"screendump screen.ppm\n")
    time.sleep(1)
PY
      tesseract screen.ppm stdout 2>/dev/null | grep -ioE 'Getting [a-z ]+|[0-9]{1,3}%|Windows Setup|Install now|Just a moment|Restarting|Select the operating system|Next|Please wait|could not|error|Press any key|Choose your|Welcome|Preparing|Region|license terms|Sign in|account|Windows Boot Manager|language to install|installing Windows|answer file|Working on updates|Restart anyway|Automatic Repair|Shutting down|Lock screen|Password|Recycle Bin' | sort -u || true
    fi
    if (( attempt >= 144 )) && ! grep -q '^RD ' serial.txt; then
      echo 'Windows did not reach the first logon probe in 12 minutes'
      tesseract screen.ppm stdout --psm 6 2>/dev/null | grep -ioE 'setup|boot|windows|install|operating system|restart|recovery|problem|failed|stopped|error|exception|device|update|wait|moment|account|password|region|network|connect|0x[[:xdigit:]]{8}' | sort -u || true
      exit 1
    fi
    last_lines=${lines:-0}
  fi
done
echo 'VM test timed out'
exit 1
