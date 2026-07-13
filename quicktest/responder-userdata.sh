#!/bin/bash
# EC2 user-data: strongSwan IKEv2/PSK responder for the lab->cloud port reachability test.
# __PSK__ is substituted at launch time. Test-only; instance is terminated after the test.
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y strongswan-swanctl charon-systemd tcpdump

# Dummy target the initiator will ping through the tunnel (proves the ESP data path).
ip link add dummy0 type dummy || true
ip addr replace 10.99.99.1/32 dev dummy0
ip link set dummy0 up

cat >/etc/swanctl/swanctl.conf <<'EOF'
connections {
  labtest {
    version = 2
    local_addrs = 0.0.0.0
    proposals = aes256gcm16-prfsha256-ecp256,aes256-sha256-modp2048
    pools = labpool
    local {
      auth = psk
      id = cloud-responder
    }
    remote {
      auth = psk
      id = netops-lab
    }
    children {
      labtest {
        local_ts = 10.99.99.1/32
        esp_proposals = aes256gcm16-ecp256,aes256-sha256-modp2048
        dpd_action = clear
      }
    }
  }
}
pools {
  labpool {
    addrs = 10.99.98.0/28
  }
}
secrets {
  ike-labtest {
    id-1 = cloud-responder
    id-2 = netops-lab
    secret = "__PSK__"
  }
}
EOF
chmod 600 /etc/swanctl/swanctl.conf

systemctl enable --now strongswan
sleep 2
swanctl --load-all
# Marker for readiness polling via EC2 console output
echo "STRONGSWAN_RESPONDER_READY"
