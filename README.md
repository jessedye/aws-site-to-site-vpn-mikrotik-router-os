# AWS Site-to-Site VPN on MikroTik RouterOS 7

A working, step-by-step configuration for AWS Site-to-Site VPN on MikroTik RouterOS 7.x using **certificate-based authentication** (no public-IP pinning on the Customer Gateway), **active/standby BGP failover**, and **scoped routing** so the VPN handles only your AWS CIDRs and does not hijack the default route.

## Why this guide exists

AWS's "Download Configuration" for the MikroTik vendor targets RouterOS 6.47 and prescribes crypto defaults that modern AWS Site-to-Site VPN connections reject outright (`NO_PROPOSAL_CHOSEN`). RouterOS 7 also changed syntax for BGP and a few IPsec fields. Following the AWS-generated configuration on a v7 router leads you into several dead ends. This guide captures what actually works.

## Quickstart

If you just want to paste-and-go, open [`mikrotik-vpn-config.rsc`](./mikrotik-vpn-config.rsc), find-and-replace the `<PLACEHOLDERS>` with your values, then run each numbered section on your router one at a time. The sections below explain what each block does and why.

## What this configuration does

- Two IPsec tunnels to AWS Virtual Private Gateway, IKEv2, certificate-authenticated.
- Active/standby via BGP: tunnel #1 preferred, tunnel #2 takes over automatically if #1 drops.
- Scoped IPsec policies — only traffic to your AWS VPC CIDRs is tunneled. Everything else (internet, LAN) is untouched.
- NAT exemption rules added above the existing masquerade, never replacing it.
- Separate BGP instance so AWS BGP does not disturb other BGP already running on the router.

## Prerequisites

- MikroTik router running RouterOS 7.x (tested on 7.22).
- WAN connectivity. Because we use certificate-based auth, the router's public IP does not have to be pinned in AWS.
- An AWS account with permission to create VPC resources.
- A private CA you control — ACM Private CA, a smallstep / PKI offering, or your own.
- A device certificate issued by that CA for the router, with the private key PEM-encrypted (PKCS#8, encrypted).
- `aws` CLI configured (optional — helps with verification).

## AWS side

You do this once, in the AWS Console or via CLI.

1. Import or create a **private CA**. Issue one certificate for the AWS side and import it into **ACM**. Note its ARN.
2. Create a **Customer Gateway**:
   - `BgpAsn` = the BGP AS you want to use on your side (e.g. `65000`).
   - `IpAddress` = `0.0.0.0` when using cert auth (or your router's public IP).
   - `CertificateArn` = the ACM ARN from step 1.
3. Create a **Virtual Private Gateway** (VGW) and attach it to the VPC.
4. Create a **VPN Connection** with:
   - Target gateway: your VGW.
   - Customer gateway: the one from step 2.
   - Routing options: **Dynamic (requires BGP)**.
5. On each **VPC Route Table** attached to subnets that need VPN reachability, enable **Route Propagation** for the VGW. This step is easy to miss; security groups accepting your LAN CIDR are not enough. `AcceptedRouteCount` on the VPN telemetry will be `>= 1` as soon as the VGW receives your advertisement, but that number only reflects the VGW's RIB — it does not mean any VPC subnet can reach you. Without propagation you will see outbound ESP packets but no reply traffic.
6. Download the configuration file for the "Generic" or "MikroTik" vendor. You only need it for the factual bits: tunnel peer IPs, tunnel inside IPs, AWS's BGP AS (always `64512`). The PSKs in the file are not used with certificate auth; ignore them. The crypto parameters in the file are outdated; ignore them.

From the downloaded file, collect:

- Tunnel 1 outside peer IP (AWS's public endpoint).
- Tunnel 2 outside peer IP.
- Tunnel 1 inside CIDR — typically a `169.254.x.x/30`. Your side is one `/32`, AWS's is the other.
- Tunnel 2 inside CIDR — same pattern.

## Placeholders used below

Replace with your values:

| Placeholder | Meaning |
|---|---|
| `<LOCAL_LAN>` | Your on-prem LAN in CIDR form, e.g. `192.168.0.0/24` |
| `<WAN_IF>` | Your WAN interface name, e.g. `ether1` |
| `<WAN_IP>` | Your router's public WAN IP |
| `<T1_PEER>` | AWS tunnel #1 outside IP |
| `<T2_PEER>` | AWS tunnel #2 outside IP |
| `<T1_LOCAL>` | Your side of tunnel #1 inside IP, e.g. `169.254.x.2` |
| `<T1_REMOTE>` | AWS side of tunnel #1 inside IP, e.g. `169.254.x.1` |
| `<T1_MASK>` | Tunnel #1 inside mask, e.g. `30` |
| `<T2_LOCAL>`, `<T2_REMOTE>`, `<T2_MASK>` | Same for tunnel #2 |
| `<VPC_CIDR_1>`, `<VPC_CIDR_2>`, ... | VPC CIDRs reachable via VPN |
| `<LOCAL_AS>` | Your BGP AS (the one you put in the CGW) |
| `<CERT_PASS>` | Passphrase on your encrypted private key |

## Step 1 — Back up first

Before touching anything, snapshot. If the NAT step misfires and you lose management, this is how you get back.

```
/export file=pre-awsvpn
/system backup save name=pre-awsvpn
```

Download both files off the router.

## Step 2 — Import certificates

Upload to the router (via Files or SCP):

- `router-cert.pem` — the end-entity device certificate.
- `router-chain.pem` — CA chain (intermediate and root; self-signed root is fine as the last cert).
- `router-key.pem` — the encrypted PKCS#8 private key.

```
/certificate import file-name=router-chain.pem passphrase=""
/certificate import file-name=router-cert.pem  passphrase=""
/certificate import file-name=router-key.pem   passphrase="<CERT_PASS>"

/certificate print
```

RouterOS auto-appends `_0` (or similar) to imported cert names. Check the exact name with `/certificate print` — you will reference it in Step 4. The end-entity certificate should have the `K` (private-key) flag. CA certificates should be `T` (trusted); if not, set `trusted=yes`.

After import, remove the raw PEM files so the private key does not sit on disk:

```
/file remove [find name~"router-"]
```

## Step 3 — IPsec profile and proposal

Use strong crypto. AWS rejects the SHA1 / AES-128 / MODP1024 defaults in the AWS-generated config.

```
/ip ipsec profile add name=aws-prof \
  hash-algorithm=sha256 enc-algorithm=aes-256 dh-group=modp2048 \
  lifetime=8h dpd-interval=10s dpd-maximum-failures=3 nat-traversal=yes

/ip ipsec proposal add name=aws-prop \
  auth-algorithms=sha256 enc-algorithms=aes-256-cbc \
  lifetime=1h pfs-group=modp2048
```

## Step 4 — IPsec peer and identity (tunnel #1)

```
/ip ipsec peer add name=aws-t1 \
  address=<T1_PEER>/32 profile=aws-prof exchange-mode=ike2 \
  local-address=<WAN_IP>

/ip ipsec identity add peer=aws-t1 \
  auth-method=digital-signature \
  certificate=router-cert.pem_0 \
  remote-id=ignore
```

Two non-obvious points:

- **`auth-method=digital-signature`**, not `rsa-signature`. The latter is IKEv1 only; RouterOS 7 rejects it under IKEv2 with `Unsupported auth method by IKEv2`.
- **`remote-id=ignore`**. AWS sends its IKE ID as an IP address, but the ACM certificate's SAN is a hostname (`vpn-<id>.endpoint-0`). Without `remote-id=ignore` you see `peer's ID does not match certificate` in logs and IKE_AUTH fails. The alternative is `match-by=certificate`, but that requires pinning `remote-certificate` to a specific cert, which is brittle across AWS cert rotations.

## Step 5 — IPsec policies (scoped!)

One policy per VPC CIDR, plus one for the tunnel-inside BGP session. Scoping is what keeps this VPN from hijacking your default route.

```
/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_1> comment="AWS-T1 VPC1"

/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_2> comment="AWS-T1 VPC2"

/ip ipsec policy add peer=aws-t1 tunnel=yes proposal=aws-prop \
  src-address=<T1_LOCAL>/32 dst-address=<T1_REMOTE>/32 comment="AWS-T1 BGP"
```

Add one `<LOCAL_LAN> -> <VPC_CIDR_N>` policy per VPC CIDR.

Why scoped policies instead of the AWS-template `0.0.0.0/0 <-> 0.0.0.0/0`: a wildcard tunnel policy captures every post-routed packet, which effectively turns the VPN into a forced default route. The AWS template papers over this with a LAN-exemption policy, but that is fragile and still captures LAN-to-internet traffic unless you get the exemptions exactly right. Scoped policies just match what you actually want tunneled.

## Step 6 — Tunnel inside IP

```
/ip address add address=<T1_LOCAL>/<T1_MASK> interface=<WAN_IF> \
  comment="AWS tunnel #1 inside"
```

Assigning the tunnel inside IP to the WAN interface is the simplest layout for IPsec policy matching. A side effect: router-originated traffic to VPC addresses (without an explicit `src-address`) will pick the tunnel inside IP as source and fail to match the `<LOCAL_LAN> -> <VPC>` policy. For tests from the router, pass `src-address=<a LAN IP>` to `/ping` or `/tool fetch`. LAN hosts are unaffected because their source is already in `<LOCAL_LAN>`.

## Step 7 — NAT exemption (highest-risk step)

This is the step most likely to take the router off the network. The rules are strictly **add-only**, placed above the existing masquerade. Never `remove` or `move` the existing masquerade rule.

```
/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_1> comment="AWS VPN exempt VPC1"

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<LOCAL_LAN> dst-address=<VPC_CIDR_2> comment="AWS VPN exempt VPC2"

/ip firewall nat add place-before=0 chain=srcnat action=accept \
  src-address=<T1_LOCAL>/32 dst-address=<T1_REMOTE>/32 comment="AWS VPN exempt BGP-T1"
```

Each rule pins both `src-address` and `dst-address`, so it cannot overmatch and accidentally disable your masquerade. After adding, verify placement with an unfiltered print — if you filter by `where comment~"AWS"`, the index column can be misleading:

```
/ip firewall nat print
```

The accept rules must appear above `chain=srcnat action=masquerade out-interface=<WAN_IF>`. If masquerade applies to VPN-bound packets first, the source address is rewritten to your WAN IP, the IPsec policy src-match fails, and the packets leak out the WAN interface unencrypted.

## Step 8 — BGP

RouterOS 7 removed `/routing bgp network`. You now express announcements through `/routing bgp connection` with `output.redistribute` and filter chains. A few quirks that bit us:

- `input.filter=<chain>` on the input side (not `input.filter-chain`).
- `output.filter-chain=<chain>` on the output side (yes, the naming is asymmetric).
- `output.network=<cidr>` by itself does not actually advertise the prefix. You need `output.redistribute=connected` (or `static`, `bgp`, etc.) paired with a filter chain that selects the prefix.
- `instance=` is required on `/routing bgp connection add`. `templates=` alone is not enough.

### 8.1 Dedicated BGP instance

Keep AWS BGP on its own instance so it does not collide with any existing BGP you have running.

```
/routing bgp instance add name=bgp-aws-vpn as=<LOCAL_AS> router-id=<T1_LOCAL>
```

### 8.2 Filter chains

Advertise only your LAN. Accept only the expected VPC CIDRs, and set local-preference so tunnel #1 wins when both are up.

```
# Output — tunnel #1 primary: advertise LAN with no prepend
/routing filter rule add chain=aws-out \
  rule="if (dst==<LOCAL_LAN>) {accept} else {reject}"

# Output — tunnel #2 standby: advertise LAN with AS-path prepend so AWS prefers T1
/routing filter rule add chain=aws-t2-out \
  rule="if (dst==<LOCAL_LAN>) {set bgp-path-prepend 2; accept} else {reject}"

# Input — tunnel #1: accept only expected VPC CIDRs, set high local-pref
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
```

Add a matching pair of input-chain rules for each additional VPC CIDR you expect.

### 8.3 BGP connections

```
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
```

Result: AWS prefers tunnel #1 for return traffic (shorter AS path), you prefer tunnel #1 for outbound (higher `local-pref`). If tunnel #1 drops, its BGP session goes down, its routes are withdrawn, tunnel #2's routes take over automatically.

## Step 9 — Repeat Steps 4, 5, 6, 7 for tunnel #2

Same structure, using `aws-t2`, `<T2_PEER>`, `<T2_LOCAL>/<T2_MASK>`, `<T2_REMOTE>`. Remember to add the NAT exemption for the tunnel #2 BGP inside pair.

## Verification

On the router:

```
/ip ipsec active-peers print
/ip ipsec installed-sa print
/routing bgp session print
/routing bgp advertisements print
/ip route print where dst-address~"10\\."
```

- Two IPsec peers `established` (once both tunnels are configured).
- Multiple installed SAs per tunnel (one pair per IPsec policy).
- BGP sessions `E` (established) for both AWS remotes.
- Advertisements should list `<LOCAL_LAN>` to each AWS peer and nothing else.
- Routes should show your VPC CIDRs via `<T1_REMOTE>` (active) and `<T2_REMOTE>` (backup).

On AWS:

```
aws ec2 describe-vpn-connections \
  --vpn-connection-ids <vpn-id> \
  --query 'VpnConnections[].VgwTelemetry[].[OutsideIpAddress,Status,AcceptedRouteCount,StatusMessage]' \
  --output table
```

Both tunnels should show `Status=UP` and `AcceptedRouteCount >= 1`.

Route Propagation check — **separate from `AcceptedRouteCount`**:

```
aws ec2 describe-route-tables \
  --query 'RouteTables[?PropagatingVgws[?GatewayId==`<vgw-id>`]].[RouteTableId]' \
  --output text
```

If empty, VPC subnets have no routes back to your LAN. Enable Route Propagation on the relevant route tables in the console (VPC -> Route Tables -> select -> Route Propagation -> Edit -> enable VGW) or via CLI.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `Unsupported auth method by IKEv2` | Used `rsa-signature` | Use `auth-method=digital-signature` |
| `NO_PROPOSAL_CHOSEN` from AWS | Old crypto (SHA1 / AES-128 / MODP1024) | Use SHA-256 / AES-256 / MODP2048 (Step 3) |
| `peer's ID does not match certificate` | Cert SAN is a hostname; AWS sends IP as ID | Set `remote-id=ignore` on the identity |
| `remote-certificate not set for match-by` | Tried `match-by=certificate` without pinning | Use `remote-id=ignore` instead |
| BGP session up, `AcceptedRouteCount=0` | `output.network` used without `output.redistribute` | Add `output.redistribute=connected` |
| ESP packets go out, no reply ever arrives | VPC Route Propagation not enabled | Enable VGW propagation on the relevant VPC route tables |
| `/tool fetch` fails with "Host unreachable" from the router | Router picked the tunnel-inside IP as source | Pass `src-address=<LAN IP>` to force a source that matches the IPsec policy |
| Internet broke after NAT changes | Overly broad NAT rule displaced masquerade | Restore from backup. Narrow rules (both `src-address` and `dst-address`) added ABOVE masquerade; never move or remove it |
| `/ip ipsec identity set match-by=...` fails | Field depends on `remote-certificate` | Set `remote-certificate=<name>` too, or stick with `remote-id=ignore` |
| `expected end of command` on `/routing bgp connection add` | Used `input.filter-chain` (wrong) or missing `instance` | Use `input.filter`; include `instance=<name>` |

## Safety checklist before touching a live router

1. `/export file=pre-change` and `/system backup save name=pre-change`. Download both off the router.
2. Have out-of-band access (serial console or a physically different path) ready in case SSH drops.
3. Make all firewall/NAT changes add-only with narrow matches. Never remove or reorder the existing masquerade.
4. Between risky steps, run a trivial command such as `/system resource print` to confirm SSH is still alive.
5. Do not touch `0.0.0.0/0`. This VPN should never become the default route.

## References

- AWS Site-to-Site VPN: https://docs.aws.amazon.com/vpn/latest/s2svpn/VPC_VPN.html
- Certificate-based authentication for Site-to-Site VPN: https://docs.aws.amazon.com/vpn/latest/s2svpn/vpn-tunnel-authentication-options.html
- RouterOS IPsec: https://help.mikrotik.com/docs/display/ROS/IPsec
- RouterOS BGP (v7): https://help.mikrotik.com/docs/display/ROS/BGP

## License

MIT — adjust as you prefer.
