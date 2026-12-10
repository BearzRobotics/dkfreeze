#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Tests contrib/dkfreeze-maintenance-run with stub dkfreeze, reboot and who, in a user+mount namespace with a scratch root (no VM, no root).
# shellcheck disable=SC2319,SC2034,SC2013,SC2016
if [ -z "$DKF_INNER" ]; then
    HERE=$(cd "$(dirname "$0")/.." && pwd)
    export DKF_INNER=1 DKF_SRC="$HERE" DKF_SELF="$0"
    nice -n 10 unshare -rmpf --propagation private sh "$0"
    rc=$?
    rmdir /tmp/dkf-rtest.* 2> /dev/null
    exit "$rc"
fi
if [ "$DKF_INNER" = 1 ]; then
    S=$(mktemp -d /tmp/dkf-rtest.XXXXXX) || exit 1
    mount -t tmpfs t "$S" || exit 1
    mkdir -p "$S/proc" "$S/dev" "$S/tmp" "$S/run/dkfreeze" "$S/usr" "$S/t/bin" "$S/etc/dkfreeze" "$S/var/log"
    mount --rbind /usr "$S/usr" || exit 1
    for l in bin sbin lib lib64; do [ -e "/$l" ] && ln -s "usr/$l" "$S/$l"; done
    mount -t proc p "$S/proc" || exit 1
    touch "$S/dev/console" "$S/dev/null"; mount --bind /dev/null "$S/dev/null"
    cp "$DKF_SRC/contrib/dkfreeze-maintenance-run" "$S/t/run"; cp "$DKF_SELF" "$S/t/test.sh"
    printf '#!/bin/sh\necho "dkfreeze $*" >> /t/calls\n' > "$S/t/bin/dkfreeze"
    printf '#!/bin/sh\necho reboot >> /t/calls\n' > "$S/t/bin/reboot"
    printf '#!/bin/sh\nprintf %%s "$WHO"\n' > "$S/t/bin/who"
    chmod +x "$S/t/bin/"*
    export DKF_INNER=2
    exec chroot "$S" /bin/sh /t/test.sh
fi
fails=0 n=0
ok() { n=$((n + 1)); if [ "$1" = 0 ]; then echo "ok $n - $2"; else echo "FAIL $n - $2"; fails=$((fails + 1)); fi; }
PATH=/t/bin:$PATH
setup() { # MODE UPDATE UNATTENDED TIMEOUT
    : > /t/calls; : > /var/log/dkfreeze-maintenance.log
    echo "$1" > /run/dkfreeze/mode
    printf 'mode=on\njob=upgrade\nupdate=%s\nunattended=%s\ntimeout=%s\n' "$2" "$3" "$4" > /etc/dkfreeze/state
}
calls() { grep -c "^$1" /t/calls; }

setup frozen true no 0; sh /t/run; [ ! -s /t/calls ]; ok $? "not a maintenance boot: does nothing"
setup maintenance true no 0; sh /t/run; [ "$(calls reboot)" = 1 ] && [ "$(calls 'dkfreeze finish')" = 1 ]; ok $? "update succeeds: job cleared, reboots into the frozen system"
setup maintenance false no 0; sh /t/run; rc=$?; [ "$rc" = 1 ] && [ "$(calls reboot)" = 0 ] && grep -q "MAINTENANCE UPDATE FAILED" /var/log/dkfreeze-maintenance.log; ok $? "update fails (interactive): no reboot, a clear message in the log"
setup maintenance 'exit 3' no 0; sh /t/run; sleep 1; [ "$(calls reboot)" = 0 ] && grep -q "status 3" /var/log/dkfreeze-maintenance.log; ok $? "the exit status is reported; an interactive boot is never rebooted by a timer"
setup maintenance false yes 2; sh /t/run; [ "$(calls reboot)" = 0 ]; ok $? "unattended, update failed: not rebooted at once"
sleep 3; [ "$(calls reboot)" = 1 ] && grep -q "timeout (2 s) reached" /var/log/dkfreeze-maintenance.log; ok $? "unattended: the timeout reboots into the frozen system, nobody logged in"
setup maintenance false yes 2; WHO="admin tty1" sh /t/run; sleep 3; [ "$(calls reboot)" = 0 ] && grep -q "somebody is logged in" /var/log/dkfreeze-maintenance.log; ok $? "unattended: a logged-in session stops the timeout reboot"
setup maintenance 'sleep 30' yes 2; ( sh /t/run ) & sleep 3; [ "$(calls reboot)" -ge 1 ]; ok $? "unattended: a hanging update is cut by the timeout"
kill %1 2> /dev/null; pkill -f "sleep 30" 2> /dev/null
setup maintenance 'true' yes 0; sh /t/run; [ "$(calls reboot)" = 1 ]; ok $? "unattended, timeout 0: just the normal success path"
setup maintenance '' no 0; sed -i 's/^update=.*/update=/' /etc/dkfreeze/state; sh /t/run; [ "$(calls reboot)" = 0 ] && grep -q "no update command" /var/log/dkfreeze-maintenance.log; ok $? "a job without a command: stays, says so"

echo "$n checks, $fails failed"
[ "$fails" -eq 0 ]
