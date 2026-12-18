{
  writeShellApplication,
  symlinkJoin,
  coreutils,
  iproute2,
  jq,
  socat,
}:
# Stands in for Cloudflare WARP in VM tests: warp-cli records the requested state in the
# instance's daemon directory, and warp-svc serves its socket and a proxy port that answers "stub".
let
  policy = ''
    # Like warp-svc, request no priority and let the kernel choose it. Include reply destinations
    # that expose conflicts with Waywarp's return policy.
    for family in -4 -6; do
      while ip "$family" rule del not fwmark 0x100cf lookup 65743 2>/dev/null; do :; done
      ip "$family" rule add not fwmark 0x100cf lookup 65743
    done
    ip -4 route replace 100.96.0.0/12 dev CloudflareWARP table 65743
    ip -6 route replace 2606:4700:cf1:1000::/64 dev CloudflareWARP table 65743
  '';
  warp-svc = writeShellApplication {
    name = "warp-svc";
    runtimeInputs = [
      coreutils
      iproute2
      socat
    ];
    text = ''
      # Behaves like one process: stopping it stops every listener it started.
      restore_resolv_conf() {
        if [ -e /etc/resolv.conf.warp-backup ] || [ -L /etc/resolv.conf.warp-backup ]; then
          rm -f /etc/resolv.conf
          mv /etc/resolv.conf.warp-backup /etc/resolv.conf
        fi
      }
      trap 'restore_resolv_conf; kill 0' EXIT
      # Like warp-svc, take over name resolution by renaming the current resolv.conf aside and
      # restoring it on exit. Both renames replace the directory entry, not just the file's content.
      if [ -e /etc/resolv.conf ] || [ -L /etc/resolv.conf ]; then
        mv /etc/resolv.conf /etc/resolv.conf.warp-backup 2>/dev/null || true
      fi
      printf 'nameserver 127.0.2.2\nnameserver 127.0.2.3\n' > /etc/resolv.conf
      # Bridge access routes into the link warp-svc creates in warp mode, whose MTU is smaller
      # than the host link's.
      if ip link add CloudflareWARP mtu 1280 type dummy 2>/dev/null; then
        ip link set CloudflareWARP up
        ${policy}
      fi
      echo Disconnected > /run/cloudflare-warp/state
      socat TCP-LISTEN:40000,bind=127.0.0.1,fork,reuseaddr SYSTEM:'echo stub' &
      socat UNIX-LISTEN:/run/cloudflare-warp/warp_service,fork,unlink-early EXEC:true &
      wait
    '';
  };
  warp-cli = writeShellApplication {
    name = "warp-cli";
    runtimeInputs = [
      coreutils
      iproute2
      jq
    ];
    text = ''
      state=/run/cloudflare-warp/state
      arguments=" $* "
      case "$arguments" in
        *" --listen status "*)
          previous=""
          while true; do
            current=$(cat "$state" 2>/dev/null || echo Disconnected)
            if [ "$current" != "$previous" ]; then
              case "$current" in
                Connected) echo '{"status":"Connected","reason":"NetworkHealthy"}' ;;
                Unable) echo '{"status":"Unable","reason":"HappyEyeballsFailed"}' ;;
                *) echo '{"status":"Disconnected","reason":"Manual"}' ;;
              esac
              previous=$current
            fi
            sleep 0.1
          done
          ;;
        *" registration new "*)
          case "$arguments" in
            *" --accept-tos "*) ;;
            *) echo "registration requires --accept-tos" >&2; exit 2 ;;
          esac
          echo '{}' > /var/lib/cloudflare-warp/reg.json
          echo '{"account":{"account_type":"free"},"endpoints":[],"interface":{"v4":"172.16.0.2","v6":"2001:db8::2"}}' > /var/lib/cloudflare-warp/conf.json
          ;;
        *" settings "*) echo '{"settings":{"operation_mode":"warp","warp_tunnel_protocol":"MASQUE"}}' ;;
        *" tunnel stats "*) echo '{"warp_is_on":true,"protocol":"MASQUE","edge":{"colo":"TST"}}' ;;
        *" disconnect "*)
          if [ "$(cat "$state" 2>/dev/null || true)" != "Unable" ]; then
            echo Disconnected > "$state"
          fi
          ;;
        *" connect "*)
          fail=/run/cloudflare-warp/fail_connects
          if [ -f "$fail" ]; then
            remaining=$(cat "$fail" 2>/dev/null || echo 0)
            if [ "$remaining" -gt 0 ] 2>/dev/null; then
              echo $((remaining - 1)) > "$fail"
              echo Disconnected > "$state"
              sleep 0.2
              echo Unable > "$state"
              exit 0
            fi
          fi
          # Like warp-svc, recreate the link on every connect, dropping the routes through it.
          ip link del CloudflareWARP 2>/dev/null || true
          ip link add CloudflareWARP mtu 1280 type dummy && ip link set CloudflareWARP up
          conf=/var/lib/cloudflare-warp/conf.json
          v4=$(jq -r '.interface.v4 // "172.16.0.2"' "$conf" 2>/dev/null || echo 172.16.0.2)
          v6=$(jq -r '.interface.v6 // "2001:db8::2"' "$conf" 2>/dev/null || echo 2001:db8::2)
          ip address add "$v4/32" dev CloudflareWARP
          ip -6 address add "$v6/128" dev CloudflareWARP nodad
          # A shared connector address must never be used as the SNAT target.
          ip -6 address add 2001:db8::1/128 dev CloudflareWARP preferred_lft 0 nodad
          ${policy}
          echo Connected > "$state"
          ;;
        *) ;;
      esac
    '';
  };
in
symlinkJoin {
  name = "cloudflare-warp-stub";
  paths = [
    warp-svc
    warp-cli
  ];
}
