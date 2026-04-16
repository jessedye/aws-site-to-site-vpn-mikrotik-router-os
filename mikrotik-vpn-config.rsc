# ============================================================================
# AWS Site-to-Site VPN on MikroTik RouterOS 7 — copy-paste configuration
# ============================================================================
#
# Usage:
#   1. Open this file in a text editor.
#   2. Find-and-replace each <PLACEHOLDER> below with your real value.
#   3. Paste sections into your RouterOS terminal, one section at a time.
#      Do NOT paste the whole file at once — run Section 0 first and verify
#      each section before moving on.
#
# Safety:
#   - Take a backup (Section 0) before running anything else.
#   - The NAT section (Section 7) is the one most likely to lock you out if
#     altered outside of these "add" commands. Do not remove or move rules.
#   - Verify SSH is still responsive after each section before proceeding.
#
# Placeholders to replace:
#   <LOCAL_LAN>       your on-prem LAN CIDR                 e.g.  192.168.0.0/24
#   <WAN_IF>          router's WAN interface name           e.g.  ether1
#   <WAN_IP>          router's public WAN IP                e.g.  203.0.113.10
#   <T1_PEER>         AWS tunnel 1 outside (public) IP      from AWS config
#   <T2_PEER>         AWS tunnel 2 outside (public) IP      from AWS config
#   <T1_LOCAL>        your side of tunnel 1 inside IP       e.g.  169.254.x.2
#   <T1_REMOTE>       AWS side of tunnel 1 inside IP        e.g.  169.254.x.1
#   <T1_MASK>         tunnel 1 inside mask                  typically 30
#   <T2_LOCAL>        your side of tunnel 2 inside IP
#   <T2_REMOTE>       AWS side of tunnel 2 inside IP
#   <T2_MASK>         tunnel 2 inside mask                  typically 30
#   <VPC_CIDR_1>      first VPC CIDR to reach over VPN      e.g.  10.0.0.0/16
#   <VPC_CIDR_2>      second VPC CIDR (delete block if none)
#   <LOCAL_AS>        your BGP AS (matches Customer Gateway config in AWS)
#   <CERT_PASS>       passphrase on the encrypted private key PEM
#
# If you have more than 2 VPC CIDRs, duplicate the relevant policy, NAT,
# and filter-rule lines, incrementing the CIDR placeholder each time.
# If you have only 1 VPC CIDR, delete the CIDR-2 lines entirely.
#
# ============================================================================


# ============================================================================
# SECTION 0 — Backup first. Always.
# ============================================================================
/export file=pre-awsvpn
/system backup save name=pre-awsvpn
# Download both resulting files off the router before proceeding.


# ============================================================================
# SECTION 1 — Import certificates
# ============================================================================
# Prerequisite: upload these three files to the router's Files tab:
#   router-cert.pem    (end-entity device certificate)
#   router-chain.pem   (intermediate + root CAs)
#   router-key.pem     (encrypted PKCS#8 private key)

/certificate import file-name=router-chain.pem passphrase=""
/certificate import file-name=router-cert.pem  passphrase=""
/certificate import file-name=router-key.pem   passphrase="<CERT_PASS>"

# Verify: one cert should have the "K" (private-key) flag. Note the exact
# imported name of the end-entity cert — RouterOS appends _0 (or similar).
# It is referenced below as router-cert.pem_0. If yours is named differently,
# find-and-replace router-cert.pem_0 in this file with your actual name.
/certificate print

# Remove raw PEM files after successful import so the private key does not
# remain on disk.
/file remove [find name~"router-"]


# ============================================================================
# SECTION 2 — IPsec profile and proposal (modern crypto)
# ============================================================================
/ip ipsec profile add name=aws-prof \
  hash-algorithm=sha256 enc-algorithm=aes-256 dh-group=modp2048 \
  lifetime=8h dpd-interval=10s dpd-maximum-failures=3 nat-traversal=yes

/ip ipsec proposal add name=aws-prop \
  auth-algorithms=sha256 enc-algorithms=aes-256-cbc \
  lifetime=1h pfs-group=modp2048


# ============================================================================
# SECTION 3 — Tunnel inside IPs on WAN
# ============================================================================
/ip address add address=<T1_LOCAL>/<T1_MASK> interface=<WAN_IF> \
  comment="AWS tunnel #1 inside"

/ip address add address=<T2_LOCAL>/<T2_MASK> interface=<WAN_IF> \
  comment="AWS tunnel #2 inside"


# ============================================================================
# SECTION 4 — IPsec peers and identities
# ============================================================================
/ip ipsec peer add name=aws-t1 \
  address=<T1_PEER>/32 profile=aws-prof exchange-mode=ike2 \
  local-address=<WAN_IP>

/ip ipsec peer add name=aws-t2 \
  address=<T2_PEER>/32 profile=aws-prof exchange-mode=ike2 \
  local-address=<WAN_IP>

/ip ipsec identity add peer=aws-t1 \
  auth-method=digital-signature certificate=router-cert.pem_0 \
  remote-id=ignore

/ip ipsec identity add peer=aws-t2 \
  auth-method=digital-signature certificate=router-cert.pem_0 \
  remote-id=ignore


# ============================================================================
# SECTION 5 — IPsec policies (scoped; NOT 0.0.0.0/0)
# ============================================================================
# Tunnel #1 VPC traffic
/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_1> comment="AWS-T1 VPC1"

/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_2> comment="AWS-T1 VPC2"

# Tunnel #1 BGP (inside IP <-> inside IP)
/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<T1_LOCAL>/32 dst-address=<T1_REMOTE>/32 comment="AWS-T1 BGP"

# Tunnel #2 VPC traffic
/ip ipsec policy add peer=aws-t2 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_1> comment="AWS-T2 VPC1"

/ip ipsec policy add peer=aws-t2 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_2> comment="AWS-T2 VPC2"

# Tunnel #2 BGP
/ip ipsec policy add peer=aws-t2 tunnel=yes proposal=aws-prop \
  src-address=<T2_LOCAL>/32 dst-address=<T2_REMOTE>/32 comment="AWS-T2 BGP"


# ============================================================================
# SECTION 6 — Firewall input (allow IKE + NAT-T from AWS peers)
# ============================================================================
# Only required if your input chain has a default drop. Harmless if not.
/ip firewall filter add place-before=0 chain=input action=accept \
  protocol=udp dst-port=500,4500 src-address=<T1_PEER> \
  comment="AWS IKE/NAT-T T1"

/ip firewall filter add place-before=0 chain=input action=accept \
  protocol=udp dst-port=500,4500 src-address=<T2_PEER> \
  comment="AWS IKE/NAT-T T2"

/ip firewall filter add place-before=0 chain=input action=accept \
  protocol=ipsec-esp src-address=<T1_PEER> \
  comment="AWS ESP T1"

/ip firewall filter add place-before=0 chain=input action=accept \
  protocol=ipsec-esp src-address=<T2_PEER> \
  comment="AWS ESP T2"


# ============================================================================
# SECTION 7 — NAT exemption (HIGHEST RISK — add-only)
# ============================================================================
# Each rule has BOTH src-address and dst-address pinned so it cannot
# overmatch. They go above any existing masquerade (place-before=0).
# After running these, verify position with:  /ip firewall nat print

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_1> \
  comment="AWS VPN exempt VPC1"

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_2> \
  comment="AWS VPN exempt VPC2"

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<T1_LOCAL>/32 dst-address=<T1_REMOTE>/32 \
  comment="AWS VPN exempt BGP-T1"

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<T2_LOCAL>/32 dst-address=<T2_REMOTE>/32 \
  comment="AWS VPN exempt BGP-T2"


# ============================================================================
# SECTION 8 — BGP instance + filter chains + connections
# ============================================================================

# 8.1 Dedicated instance
/routing bgp instance add name=bgp-aws-vpn as=<LOCAL_AS> router-id=<T1_LOCAL>

# 8.2 Filter chains
# Output — tunnel #1 primary: advertise LAN only, no prepend
/routing filter rule add chain=aws-out \
  rule="if (dst==<LOCAL_LAN>) {accept} else {reject}"

# Output — tunnel #2 standby: prepend own AS twice so AWS prefers T1
/routing filter rule add chain=aws-t2-out \
  rule="if (dst==<LOCAL_LAN>) {set bgp-path-prepend 2; accept} else {reject}"

# Input — tunnel #1: accept only expected VPC CIDRs, high local-pref
/routing filter rule add chain=aws-t1-in \
  rule="if (dst==<VPC_CIDR_1>) {set bgp-local-pref 200; accept}"
/routing filter rule add chain=aws-t1-in \
  rule="if (dst==<VPC_CIDR_2>) {set bgp-local-pref 200; accept}"
/routing filter rule add chain=aws-t1-in rule="reject"

# Input — tunnel #2: same CIDRs, lower local-pref
/routing filter rule add chain=aws-t2-in \
  rule="if (dst==<VPC_CIDR_1>) {set bgp-local-pref 50; accept}"
/routing filter rule add chain=aws-t2-in \
  rule="if (dst==<VPC_CIDR_2>) {set bgp-local-pref 50; accept}"
/routing filter rule add chain=aws-t2-in rule="reject"

# 8.3 BGP connections
/routing bgp connection add name=aws-t1-bgp instance=bgp-aws-vpn as=<LOCAL_AS> \
  remote.address=<T1_REMOTE> .as=64512 \
  local.address=<T1_LOCAL> .role=ebgp \
  routing-table=main hold-time=30s keepalive-time=10s \
  output.redistribute=connected output.filter-chain=aws-out \
  input.filter=aws-t1-in

/routing bgp connection add name=aws-t2-bgp instance=bgp-aws-vpn as=<LOCAL_AS> \
  remote.address=<T2_REMOTE> .as=64512 \
  local.address=<T2_LOCAL> .role=ebgp \
  routing-table=main hold-time=30s keepalive-time=10s \
  output.redistribute=connected output.filter-chain=aws-t2-out \
  input.filter=aws-t2-in


# ============================================================================
# SECTION 9 — Verification
# ============================================================================
# Run these one at a time to check the result.

/ip ipsec active-peers print
# Expect: two peers "established" (may show NAT-T flag).

/ip ipsec installed-sa print
# Expect: multiple mature SAs per tunnel (one pair per policy).

/routing bgp session print
# Expect: two sessions flagged E (established) with remote AS 64512.

/routing bgp advertisements print
# Expect: <LOCAL_LAN> advertised to each AWS peer; nothing else from our side.

/ip route print where dst-address~"10\\."
# Expect: one "A" (active) route per VPC CIDR via <T1_REMOTE>,
#         plus a non-active duplicate via <T2_REMOTE> (standby).

# Test from a LAN host (NOT from the router — router-originated traffic
# picks the tunnel-inside IP as source and will not match the IPsec policy
# unless you pass src-address=<a LAN IP> explicitly).

# From AWS side:
#   aws ec2 describe-vpn-connections --vpn-connection-ids <vpn-id> \
#     --query 'VpnConnections[].VgwTelemetry[].[OutsideIpAddress,Status,AcceptedRouteCount]'
#   Expect AcceptedRouteCount >= 1 on both tunnels.
#
# Route Propagation (separate from AcceptedRouteCount!):
#   aws ec2 describe-route-tables \
#     --query 'RouteTables[?PropagatingVgws[?GatewayId==`<vgw-id>`]].[RouteTableId]' \
#     --output text
#   If empty, enable Route Propagation for the VGW on the VPC route tables
#   attached to any subnet that should reply over the VPN.


# ============================================================================
# SECTION 10 — Final snapshot
# ============================================================================
/export file=post-awsvpn
/system backup save name=post-awsvpn
