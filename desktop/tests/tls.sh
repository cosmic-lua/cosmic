# glance (real app) and evil2 over https on the test tailnet
cd /home/user/tools; export AUTH=$(cat /tmp/w/n/hs/auth)
for n in glance evil2; do rm -rf /tmp/w/n/g-$n; NAME=$n DIR=/tmp/w/n/g-$n setsid bin/cosmic cmd/glancetest/main.tl > /tmp/w/n/log/$n 2>&1 & echo $! >> /tmp/w/n/pids; done
for n in glance evil2; do i=0; until grep -q "^up" /tmp/w/n/log/$n; do i=$((i+1)); [ $i -gt 60 ] && { tail -5 /tmp/w/n/log/$n; exit 1; }; sleep .5; done; done
ip=$(sed -n 's/^up //p' /tmp/w/n/log/glance); echo "[{\"name\":\"wiki.tailtest.ts.net\",\"type\":\"A\",\"value\":\"$ip\"}]" > /tmp/w/n/extra.json; echo glance $ip
