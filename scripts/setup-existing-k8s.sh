#!/usr/bin/env bash
# Install BDP on an existing Kubernetes cluster, top to bottom, in one run.
#
# This is docs/SETUP-EXISTING-KUBERNETES.txt executed rather than read. It
# covers steps 0-6 of that document: the single-node taint, storage, ingress,
# DNS verification, the pull secret, the cert-manager CRD adoption, the helm
# install, the pod-DNS fix, and printing the seeded passwords. Every stage
# inspects the cluster before it acts, so a second run is a no-op (or a helm
# upgrade) rather than a second install.
#
# One thing it does only when asked, because it needs the customer's file:
#   - step 7, activating the license. Set BDP_LICENSE_FILE to the signed
#     license.key and it is loaded during the install; otherwise it is done
#     in the browser afterwards (Dashboard -> License).
#   (step 8b, TLS for provisioned tool UIs, is now automatic -- see the doc.)
#
# Beyond installing, it checks what catalogue tools will need later and fixes
# what it can reach: pod slots (raises this k3s node's limit, opens the
# control-plane node when the workers are too small), free disk, the wildcard
# DNS record, the registry pull secret in the tools namespace, and -- from a
# pod on every node -- that the node can pull from the registry, reach
# Keycloak and reach the hosts tools download from (step 5e).
#
# Run on a bare Linux VM (RHEL 9 / Ubuntu) it first creates the cluster
# itself -- single-node k3s plus the host fixes k3s needs (step -1, see
# BOOTSTRAP below) -- so a fresh VM needs nothing but this repo and:
#     BDP_DOMAIN=<vm-ip> BDP_REGISTRY_PASSWORD='...' ./scripts/setup-existing-k8s.sh
#
# Usage:
#     ./scripts/setup-existing-k8s.sh
#
# Fill in the CONFIGURATION block below first. Every setting can also be
# overridden from the environment, e.g.
#     BDP_DOMAIN=bdp.acme.com REGISTRY_PASSWORD=... ./scripts/setup-existing-k8s.sh
#
# Verified against the reference install described in the doc: single kubeadm
# v1.35 node, 8 CPU / 16 GB, hostPort ingress, local-path storage, Let's
# Encrypt TLS.
set -euo pipefail

# ─────────────────────────── CONFIGURATION ───────────────────────────
# The platform is served at https://$DOMAIN and Keycloak at
# https://keycloak.$DOMAIN -- BOTH names must already resolve to the
# ingress IP before this script is run (it checks, and refuses otherwise).
#
# IP MODE: set this to a bare IPv4 address instead, for a network with no DNS
# at all. Everything then lives on that one address -- the platform at
# http://<ip>, Keycloak at http://<ip>/auth, and provisioned tool UIs on
# NodePorts (http://<ip>:3xxxx) rather than per-tool subdomains, which would
# need wildcard DNS. TLS_MODE must be "none" or "existing": a public CA cannot
# issue for an IP. No DNS check runs, because there is nothing to resolve.
DOMAIN="${BDP_DOMAIN:-mtnbdp.bluechiptech.biz}"

# Used when TLS_MODE=acme: the Let's Encrypt registration address, which is
# where expiry warnings go. That is its ONLY use -- global.adminEmail reaches
# nothing but templates/certificate.yaml; the platform sends no mail of its own.
ADMIN_EMAIL="${BDP_ADMIN_EMAIL:-agbadeyanka@bluechiptech.biz}"

# Required. Vendor registry pull credentials. For bdpmarketplace.azurecr.io:
# portal.azure.com -> container registry "bdpmarketplace" -> Access keys ->
# enable Admin user.
REGISTRY="${BDP_REGISTRY:-bdpmarketplace.azurecr.io}"
REGISTRY_USERNAME="${BDP_REGISTRY_USERNAME:-bdpmarketplace}"
REGISTRY_PASSWORD="${BDP_REGISTRY_PASSWORD:-}"

# acme      - cert-manager requests a certificate from Let's Encrypt.
#             Needs ADMIN_EMAIL and public DNS for both names, and port 80
#             reachable from the internet for the HTTP-01 challenge.
# existing  - you already created the TLS secret named by TLS_SECRET:
#               kubectl create secret tls bdp-tls -n bdp \
#                 --cert=fullchain.pem --key=privkey.pem
#             The certificate must cover BOTH names, full chain, server cert
#             first.
# none      - plain HTTP. Throwaway test clusters only: Keycloak issues every
#             token in the platform over that same connection.
# EMPTY (the default) picks for you: acme for a domain, none for a bare IP --
# acme can never work for an IP, so asking for it there was only a way to fail.
TLS_MODE="${BDP_TLS_MODE:-}"
TLS_SECRET="${BDP_TLS_SECRET:-bdp-tls}"
# TLS_MODE=existing only: a WILDCARD (*.$DOMAIN) TLS secret already created in
# the tools namespace (bdp-services), used for every tool UI subdomain. Empty =
# tool UIs over plain HTTP. With TLS_MODE=acme tool certs are automatic.
TOOLS_TLS_SECRET="${BDP_TOOLS_TLS_SECRET:-}"

# Name of a ReadWriteMany-capable StorageClass (NFS, CephFS, Longhorn, EFS,
# Filestore) for tool-shared storage. LEAVE EMPTY if the cluster has no RWX
# class -- local-path and most single-node setups are RWO-only -- and shared
# storage is disabled instead. Setting a class that is not really RWX leaves
# the shared PVC Pending forever.
SHARED_STORAGE_CLASS="${BDP_SHARED_STORAGE_CLASS:-}"

# auto | true | false. On a ~16 GB node the loki subchart alone requests ~9 GB
# for its chunks/results caches, which deadlocks the install (half the pods
# Pending, node at 99% of its memory-request quota). "true" shrinks those two
# caches to 768 MB total and halves every platform service's memory request
# from 512Mi to 256Mi. "auto" measures the smallest node and decides, so a big
# cluster keeps the full log-query cache and a small one still fits.
SMALL_NODE="${BDP_SMALL_NODE:-auto}"
SMALL_NODE_THRESHOLD_GB="${BDP_SMALL_NODE_THRESHOLD_GB:-24}"

# The chart expects ingress class "nginx". Cloud-provider controllers and
# RKE2's built-in use other names -- put the name from
# `kubectl get ingressclass` here.
INGRESS_CLASS="${BDP_INGRESS_CLASS:-nginx}"

# The public address users reach the platform on, and what DNS must point at.
# Normally discovered: a LoadBalancer's EXTERNAL-IP, or the node's ExternalIP
# in hostPort mode. SET IT HERE when the node is behind NAT -- a cloud node
# whose public address is not on the Node object at all reports only an
# InternalIP (10.x/172.16.x/192.168.x), which is NOT what DNS resolves to and
# cannot be compared against it.
INGRESS_IP="${BDP_INGRESS_IP:-}"

# auto | <ip> | "" (disable). In hostPort mode the ingress has no LoadBalancer
# in front of it, and pods usually CANNOT reach the node's own public address
# from inside the cluster -- NAT does not loop back. The UI then resolves
# keycloak.<domain> to a public IP it cannot open, and login dies with
# error=OAuthSignin. Pointing that one hostname at the ingress controller's
# ClusterIP inside the cluster fixes it. "auto" applies this only when there
# is no LoadBalancer, which is exactly when it is needed.
KEYCLOAK_HOST_ALIAS_IP="${BDP_KEYCLOAK_HOST_ALIAS_IP:-auto}"

# byol blocks provisioning of data tools until a signed license.key is
# uploaded in the UI (step 7). flat/metered are the marketplace plans.
BILLING_MODE="${BDP_BILLING_MODE:-byol}"

# Where the chart comes from. Normally the script runs from inside a clone of
# the marketplace repo and finds charts/bdp next to itself. Copied to a bare
# machine on its own, it clones the repo to REPO_DIR instead, so a brand-new
# cluster needs nothing staged in advance.
REPO_URL="${BDP_REPO_URL:-https://github.com/bluechiptech/bdp-marketplace-k8s.git}"
REPO_DIR="${BDP_REPO_DIR:-$HOME/bdp-marketplace-k8s}"
REPO_REF="${BDP_REPO_REF:-}"   # branch or tag; empty = the default branch

# auto | true | false. kubeadm reserves the control-plane node: no BDP pod or
# tool may run there. "auto" opens it on a single-node cluster, where nothing
# could start otherwise, and leaves it reserved on a larger one. "true" opens it
# there too, which adds that node's pod slots (110 by default) for tools.
UNTAINT_CONTROL_PLANE="${BDP_UNTAINT_CONTROL_PLANE:-auto}"

NAMESPACE="${BDP_NAMESPACE:-bdp}"
RELEASE="${BDP_RELEASE:-bdp}"
PULL_SECRET="${BDP_PULL_SECRET:-bdp-registry-cred}"

# Where catalogue tools are installed from the UI (the chart's
# global.toolsNamespace). Pull secrets are per namespace, so the registry
# secret is created here too (step 4d) -- tools installed before anything had
# copied it across sat in ImagePullBackOff (MTN, 2026-12-22).
TOOLS_NAMESPACE="${BDP_TOOLS_NAMESPACE:-bdp-services}"
# Other names tool charts look for the same credentials under (the chart's
# toolsFixer.pullSecretAliases). Space-separated.
TOOL_PULL_SECRET_ALIASES="${BDP_TOOL_PULL_SECRET_ALIASES:-bdp-airgap-registry}"

# Optional: path to the vendor-signed license.key. Given here, the licence is
# in place before the platform starts and nobody has to upload it in the UI
# before the first tool can be installed (billing.mode=byol blocks that until
# a licence is active). Leave empty to activate it in the UI as before.
LICENSE_FILE="${BDP_LICENSE_FILE:-}"
LICENSE_SECRET="${BDP_LICENSE_SECRET:-bdp-license}"

# A FRESH install is refused when fewer pod slots than this are free on the
# nodes that accept ordinary pods: the platform alone is ~45 pods, and past
# the limit they sit Pending ("Too many pods") until the wait below times out
# half an hour later. 0 turns the refusal off (the warnings stay).
POD_SLOTS_PLATFORM="${BDP_POD_SLOTS_PLATFORM:-50}"

# A FRESH install is refused when no node has this much disk free (GiB). The
# platform claims 60 Gi of volumes and pulls ~25 GB of images; a node that
# runs out evicts pods, which looks like random crashes. 0 turns it off.
MIN_FREE_DISK_GB="${BDP_MIN_FREE_DISK_GB:-40}"

# Hosts that catalogue tools download from when they are installed or first
# run: images that are not in the vendor registry, Maven and PyPI packages,
# chart sources. Step 5e tries each one from a pod on every node and names the
# ones that are blocked, so a firewall rule is found now and not as a tool
# stuck in ImagePullBackOff later. The vendor registry is always tried.
# Space-separated; set to an empty string to skip the public ones.
EGRESS_HOSTS="${BDP_EGRESS_HOSTS-registry-1.docker.io quay.io ghcr.io public.ecr.aws repo1.maven.org pypi.org files.pythonhosted.org github.com}"

# ── Post-install notification (step 6b) ──────────────────────────────
# Who gets the sign-in mail once the install succeeds. EMPTY = the feature
# is off. Configure it once per node with
#     ./setup-existing-k8s.sh --configure-mail
# which writes MAIL_CONFIG_FILE; every later install/upgrade reads it.
# Precedence: BDP_* environment variables > the config file > defaults.
# There is deliberately NO default recipient: an unconfigured node sends
# nothing, instead of mailing live credentials to a baked-in address.
#
# Verified working with Brevo's SMTP relay, which needs no mail server on the
# node -- curl speaks SMTP directly. Sending straight from the node instead is
# NOT viable: it has no PTR record, and an SPF of "-all" that authorises only
# the domain's real mail provider means receivers reject it.
MAIL_CONFIG_FILE="${BDP_MAIL_CONFIG:-$HOME/.bdp-mail.env}"
# shellcheck disable=SC1090
[[ -f "$MAIL_CONFIG_FILE" ]] && . "$MAIL_CONFIG_FILE"
# Comma-separated recipient list; BDP_NOTIFY_EMAIL kept as a legacy alias.
NOTIFY_EMAILS="${BDP_NOTIFY_EMAILS:-${BDP_NOTIFY_EMAIL:-${NOTIFY_EMAILS:-}}}"
MAIL_HOST="${BDP_MAIL_HOST:-${MAIL_HOST:-smtp-relay.brevo.com}}"
MAIL_PORT="${BDP_MAIL_PORT:-${MAIL_PORT:-587}}"
MAIL_USER="${BDP_MAIL_USER:-${MAIL_USER:-}}"
MAIL_PASSWORD="${BDP_MAIL_PASSWORD:-${MAIL_PASSWORD:-}}"
MAIL_FROM="${BDP_MAIL_FROM:-${MAIL_FROM:-Support@bluechiptech.biz}}"

# Whether the message carries the actual passwords. The mail goes out only
# when a FRESH install completes (upgrades keep the existing passwords and
# send nothing), so at most one live credential ever sits in a mailbox per
# node. Off, the message says the platform is ready and names the secret to
# read -- the safer choice when the mailbox is shared.
NOTIFY_INCLUDE_PASSWORDS="${BDP_NOTIFY_INCLUDE_PASSWORDS:-${NOTIFY_INCLUDE_PASSWORDS:-true}}"

# ── Node bootstrap (fresh VM) ────────────────────────────────────────
# auto  - when run ON a Linux VM that has no cluster yet (no kubeconfig, no
#         k3s), install a single-node k3s first; when run on a node that
#         already runs k3s, apply the host fixes below. Run from a workstation
#         against someone else's cluster, it does nothing.
# true  - always bootstrap (installs k3s even if a stale kubeconfig exists).
# false - never touch the host; the cluster must already exist.
#
# The host fixes are what a fresh RHEL 9 VM (BDP-DC-FR, 2026-12-17) needed by
# hand, each of which otherwise surfaces much later and far from its cause:
#   - inotify limits: RHEL's 128 max_user_instances is exhausted by ~45 pods
#     ("Failed to allocate directory watch: Too many open files").
#   - firewalld: drops k3s pod/service traffic (10.42/10.43), so nginx answers
#     502 Bad Gateway and pods cannot reach the node's own IP (login fails).
#   - container-selinux: comes from the RHEL AppStream repo, which an
#     unregistered system cannot reach, and the k3s installer aborts on it.
#   - k3s's bundled traefik/servicelb: traefik creates an ingress class that is
#     not "nginx" (step 2 then refuses), servicelb grabs ports 80/443.
BOOTSTRAP="${BDP_BOOTSTRAP:-auto}"
# true: stop and disable firewalld when it is running on a k3s node. false:
# leave it, and print the firewall-cmd rules that must be opened instead.
DISABLE_FIREWALLD="${BDP_DISABLE_FIREWALLD:-true}"
K3S_MAX_PODS="${BDP_K3S_MAX_PODS:-250}"
K3S_VERSION="${BDP_K3S_VERSION:-}"   # empty = k3s stable channel

# Pinned versions of the two things this script may install itself.
CERT_MANAGER_CRDS="${BDP_CERT_MANAGER_CRDS:-v1.15.3}"
LOCAL_PATH_VERSION="${BDP_LOCAL_PATH_VERSION:-v0.0.31}"

# How long to wait for every pod to reach Running/Completed. A first install
# pulls several GB, so this is generous on purpose.
POD_TIMEOUT_SECS="${BDP_POD_TIMEOUT_SECS:-1800}"

# How long a pod fault (ImagePullBackOff, CrashLoopBackOff) must persist before
# the install is called failed. Services restart once or twice on a cold start
# while PostgreSQL comes up; aborting on the first sighting fails good installs.
FAULT_GRACE_SECS="${BDP_FAULT_GRACE_SECS:-180}"

# Set to 1 for a genuinely read-only pass: every check still runs against the
# real cluster, and every command that would CHANGE it is printed instead of
# executed (see run() / apply_stdin() below). Nothing is created, not even the
# namespace.
DRY_RUN="${HELM_DRY_RUN:-0}"
# ───────────────────────── END CONFIGURATION ─────────────────────────

# ${BASH_SOURCE[0]:-$0}: when the script is piped into bash (curl ... | bash)
# BASH_SOURCE is empty, and under `set -u` the bare form aborts with
# "BASH_SOURCE[0]: unbound variable".
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
CHART_DIR="${BDP_CHART_DIR:-$HERE/../charts/bdp}"
VALUES_FILE="${BDP_VALUES_FILE:-$HOME/pull-secrets.yaml}"
KEYCLOAK_HOST=""            # set once DOMAIN is validated; empty in IP mode
FRESH_INSTALL=true          # step4c flips it on the upgrade path; step6b mails only when fresh
# IP MODE. True when DOMAIN is a bare IPv4 address instead of a hostname, which
# is how you install on a network with no DNS at all. The chart detects the same
# thing from global.externalDomain and moves Keycloak from its own subdomain to
# the /auth path, because "keycloak.10.0.4.83" is not a resolvable name. This
# script's job is to skip every check that assumes names exist, and to pass the
# one value the chart cannot derive on its own (keycloak.httpRelativePath).
IP_MODE=false
# Whether INGRESS_IP is the address DNS is supposed to resolve to. An
# InternalIP guess is not: on a NAT'd node it is a private address behind the
# public one, so a "mismatch" against public DNS means nothing. Step 3 only
# treats a mismatch as fatal when this is true.
INGRESS_IP_AUTHORITATIVE=false
# True when no LoadBalancer fronts the ingress, i.e. traffic arrives on the
# node's own ports. Decided in step 2, consumed by the Keycloak host alias.
INGRESS_HOSTPORT_MODE=false
# Filled in by step 6, read by step 6b. Declared here so `set -u` cannot trip
# on them when step 6 returns early (a missing bdp-credentials secret).
PLATFORM_URL=""
ADMIN_PASSWORD=""
ENGINEER_PASSWORD=""

# Temporary files to remove on the way out, however we leave. Anything holding
# a credential is shredded at its own call site rather than left to this.
CLEANUP_FILES=()
cleanup() {
  if (( ${#CLEANUP_FILES[@]} > 0 )); then rm -f "${CLEANUP_FILES[@]}"; fi
}
trap cleanup EXIT

log()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '\033[33m   WARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m\nERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# EVERY command that changes the cluster goes through one of these two. Under
# DRY_RUN they print and return success, which is what makes a dry pass safe
# to point at a live cluster -- the inspection still happens for real.
run() {
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ %s\033[0m\n' "$*"
    return 0
  fi
  "$@"
}

# The manifest-on-stdin variant, for the `... -o yaml | kubectl apply -f -`
# idiom the doc uses to make creates idempotent.
apply_stdin() {
  # Drain stdin FIRST, always. Returning early without reading leaves the
  # upstream `kubectl create ... -o yaml` writing into a closed pipe: it dies
  # on EPIPE, pipefail propagates that, and set -e kills the whole script --
  # silently, one line into a dry run.
  local manifest
  manifest="$(cat)"

  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ kubectl apply -f -  (%s)\033[0m\n' "$1"
    return 0
  fi
  printf '%s\n' "$manifest" | kubectl apply -f -
}

# ── Step -1: node bootstrap ──────────────────────────────────────────
# Turns a bare Linux VM into a single-node cluster this script can install
# onto, and fixes the host settings that break k3s on RHEL. See BOOTSTRAP in
# the config block for when it runs. Every change goes through run() or
# write_root_file(), so DRY_RUN stays read-only here too.
SUDO=""

write_root_file() {   # path content
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ write %s\033[0m\n' "$1"
    return 0
  fi
  $SUDO mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" | $SUDO tee "$1" >/dev/null
}

bootstrap_node() {
  [[ "$BOOTSTRAP" == false ]] && return 0
  [[ "$(uname -s)" == Linux ]] || return 0

  local have_cluster=false local_k3s=false has_kubeconfig=false
  if command -v kubectl >/dev/null && kubectl cluster-info >/dev/null 2>&1; then
    have_cluster=true
  fi
  # The unit file, not the binary: a k3s install that died at the SELinux step
  # leaves /usr/local/bin/k3s behind but never creates the service.
  if systemctl cat k3s.service >/dev/null 2>&1; then
    local_k3s=true
  fi
  [[ -n "${KUBECONFIG:-}" || -f "$HOME/.kube/config" ]] && has_kubeconfig=true

  if [[ "$BOOTSTRAP" == auto && "$local_k3s" == false ]]; then
    # A reachable cluster that is not a local k3s is someone else's to run.
    [[ "$have_cluster" == true ]] && return 0
    # A kubeconfig that cannot connect is a wrong context or a down cluster,
    # not an invitation to install k3s on this machine.
    [[ "$has_kubeconfig" == true ]] && return 0
  fi

  log "Step -1 - node bootstrap"
  if (( EUID != 0 )); then
    command -v sudo >/dev/null || die "node bootstrap needs root or sudo"
    SUDO=sudo
  fi

  host_sysctl
  host_firewall          # before k3s starts, so it never has to restart for it
  if [[ "$local_k3s" == false ]]; then
    install_k3s
  fi
  ensure_kubeconfig
  ensure_helm
}

host_sysctl() {
  local cur
  cur="$(sysctl -n fs.inotify.max_user_instances 2>/dev/null || echo 0)"
  if (( cur >= 8192 )); then
    info "inotify limits already raised ($cur instances)"
    return 0
  fi
  info "raising inotify limits (was $cur): k3s with ~45 pods exhausts the default"
  write_root_file /etc/sysctl.d/99-bdp-k8s.conf "# Written by setup-existing-k8s.sh -- k3s + BDP exhaust RHEL's defaults.
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 1048576
fs.file-max = 2097152"
  # -p on this one file, not --system: RHEL's own sysctl.d files report
  # "Invalid argument" for some keys, and that non-zero exit would kill set -e.
  run $SUDO sysctl -q -p /etc/sysctl.d/99-bdp-k8s.conf
}

install_k3s() {
  info "no cluster here -- installing single-node k3s${K3S_VERSION:+ $K3S_VERSION}"
  command -v curl >/dev/null || die "curl is required to install k3s"

  # Written BEFORE the install, so k3s starts with it the first time:
  #   traefik   - its ingress class is not "nginx"; step 2 installs nginx
  #   servicelb - would take ports 80/443 that the ingress needs
  #   max-pods  - 110 is too few for BDP plus a handful of tools (STEP 0)
  #   0644      - so the copy into ~/.kube works without root afterwards
  write_root_file /etc/rancher/k3s/config.yaml "# Written by setup-existing-k8s.sh
disable:
  - traefik
  - servicelb
kubelet-arg:
  - \"max-pods=$K3S_MAX_PODS\"
write-kubeconfig-mode: \"0644\""

  local -a k3s_env=()
  [[ -n "$K3S_VERSION" ]] && k3s_env+=("INSTALL_K3S_VERSION=$K3S_VERSION")

  # RHEL family: the k3s-selinux RPM needs container-selinux from AppStream,
  # which an unregistered RHEL cannot reach ("nothing provides
  # container-selinux >= 3:2.191.0-1"). Try to install it; failing that, skip
  # the policy and run SELinux permissive, which is what k3s needs without it.
  if [[ -f /etc/redhat-release ]] && command -v rpm >/dev/null; then
    if rpm -q container-selinux >/dev/null 2>&1; then
      info "container-selinux present"
    elif [[ "$DRY_RUN" != 1 ]] && $SUDO dnf install -y container-selinux >/dev/null 2>&1; then
      info "installed container-selinux"
    else
      warn "container-selinux is not installable (RHEL not registered with Red Hat?).
   Installing k3s without its SELinux policy and setting SELinux to permissive.
   Register the system and install container-selinux + k3s-selinux to go back
   to enforcing."
      k3s_env+=(INSTALL_K3S_SKIP_SELINUX_RPM=true)
      if [[ "$(getenforce 2>/dev/null || true)" == Enforcing ]]; then
        run $SUDO setenforce 0
      fi
      if [[ -f /etc/selinux/config ]] && grep -q '^SELINUX=enforcing' /etc/selinux/config; then
        run $SUDO sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
      fi
    fi
  fi

  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ curl -sfL https://get.k3s.io | %s sh -\033[0m\n' "${k3s_env[*]:-}"
    return 0
  fi
  curl -sfL https://get.k3s.io | $SUDO env ${k3s_env[@]+"${k3s_env[@]}"} sh - \
    || die "the k3s installer failed -- see its output above"

  # The Node object appears a few seconds after the service starts; `kubectl
  # wait` fails outright on "no matching resources", so poll for it first.
  local i
  for i in $(seq 1 60); do
    $SUDO k3s kubectl get nodes --no-headers 2>/dev/null | grep -q . && break
    sleep 3
  done
  $SUDO k3s kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null \
    || die "k3s installed but the node never became Ready: sudo journalctl -u k3s -n 50"
  info "k3s is up"
}

host_firewall() {
  # ufw (Ubuntu) is reported, never changed: unlike firewalld it does not
  # break pod traffic by default, but it does close the NodePort range that
  # tool UIs are published on in IP mode.
  if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q '^Status: active'; then
    warn "ufw is active on this node. Tool UIs in IP mode are served on NodePorts, and
   the platform on 80/443; open them to the people who need them:
     sudo ufw allow 80,443/tcp
     sudo ufw allow 30000:32767/tcp"
  fi
  systemctl is-active --quiet firewalld 2>/dev/null || { info "firewalld not running"; return 0; }

  if [[ "$DISABLE_FIREWALLD" != true ]]; then
    warn "firewalld is running and DISABLE_FIREWALLD=$DISABLE_FIREWALLD. Without these rules
   nginx answers 502 and pods cannot reach the node IP:
     sudo firewall-cmd --permanent --zone=trusted --add-source=10.42.0.0/16
     sudo firewall-cmd --permanent --zone=trusted --add-source=10.43.0.0/16
     sudo firewall-cmd --permanent --add-port={80,443,6443,10250}/tcp
     sudo firewall-cmd --permanent --add-port=30000-32767/tcp
     sudo firewall-cmd --permanent --add-port=8472/udp
     sudo firewall-cmd --reload"
    return 0
  fi

  info "stopping firewalld: it drops k3s pod traffic (k3s's own guidance is to disable it)"
  run $SUDO systemctl disable --now firewalld
  # Stopping firewalld flushes the nftables rules k3s laid down next to it.
  # A restart lays them down again; running pods keep running through it.
  if systemctl is-active --quiet k3s 2>/dev/null; then
    info "restarting k3s to re-create its network rules"
    run $SUDO systemctl restart k3s
    if [[ "$DRY_RUN" != 1 ]]; then
      sleep 10
      $SUDO k3s kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null || true
    fi
  fi
}

ensure_kubeconfig() {
  [[ -f /etc/rancher/k3s/k3s.yaml ]] || return 0
  # helm reads only the kubeconfig (k3s's kubectl also falls back to
  # /etc/rancher/k3s/k3s.yaml, so kubectl working proves nothing for helm).
  if [[ -f "$HOME/.kube/config" ]] \
       && kubectl --kubeconfig "$HOME/.kube/config" cluster-info >/dev/null 2>&1; then
    export KUBECONFIG="$HOME/.kube/config"
    return 0
  fi
  info "pointing kubectl and helm at the local k3s (~/.kube/config)"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ cp /etc/rancher/k3s/k3s.yaml ~/.kube/config\033[0m\n'
  else
    mkdir -p "$HOME/.kube"
    [[ -f "$HOME/.kube/config" ]] && cp "$HOME/.kube/config" "$HOME/.kube/config.bak.$(date +%s)"
    $SUDO cat /etc/rancher/k3s/k3s.yaml > "$HOME/.kube/config"
    chmod 600 "$HOME/.kube/config"
  fi
  export KUBECONFIG="$HOME/.kube/config"
}

ensure_helm() {
  if command -v helm >/dev/null; then
    return 0
  fi
  info "helm not found -- installing it"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash\033[0m\n'
    return 0
  fi
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash \
    || die "helm install failed"
  hash -r
}

# ── Preflight ────────────────────────────────────────────────────────
# Everything that can be known before touching the cluster is checked here,
# so a missing password fails in two seconds rather than twenty minutes into
# an ImagePullBackOff.
preflight() {
  log "Preflight"

  for bin in kubectl helm; do
    command -v "$bin" >/dev/null || die "$bin not found on PATH"
  done

  # The chart uses features that landed in helm 3.14.
  local hv
  hv="$(helm version --template '{{.Version}}' | sed 's/^v//')"
  local major minor
  major="${hv%%.*}"; minor="${hv#*.}"; minor="${minor%%.*}"
  if (( major < 3 || (major == 3 && minor < 14) )); then
    die "helm >= 3.14 required, found $hv"
  fi
  info "helm $hv, kubectl $(kubectl version --client 2>/dev/null | awk '/^Client Version/ { print $NF }')"

  kubectl cluster-info >/dev/null 2>&1 \
    || die "kubectl cannot reach a cluster -- check your kubeconfig/context"
  info "cluster: $(kubectl config current-context)"

  [[ -n "$DOMAIN" ]]            || die "DOMAIN is empty -- set it in the CONFIGURATION block"
  [[ -n "$REGISTRY_USERNAME" ]] || die "REGISTRY_USERNAME is empty"
  [[ -n "$REGISTRY_PASSWORD" ]] || die "REGISTRY_PASSWORD is empty"

  if [[ "$DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IP_MODE=true
    KEYCLOAK_HOST=""          # there is no separate Keycloak hostname
    info "IP MODE: the platform is addressed as $DOMAIN, with Keycloak at $DOMAIN/auth"
    info "no DNS is required or consulted -- nothing here resolves a name"
  else
    KEYCLOAK_HOST="keycloak.$DOMAIN"
  fi

  if [[ -z "$TLS_MODE" ]]; then
    if [[ "$IP_MODE" == true ]]; then TLS_MODE=none; else TLS_MODE=acme; fi
    info "TLS_MODE not set -- using $TLS_MODE"
  fi

  case "$TLS_MODE" in
    acme)
      if [[ "$IP_MODE" == true ]]; then
        die "TLS_MODE=acme cannot work with a bare IP ($DOMAIN).
       Let's Encrypt does not issue certificates for IP addresses, and the
       HTTP-01 challenge would have to reach this address from the public
       internet. Use TLS_MODE=none for plain HTTP, or TLS_MODE=existing with a
       certificate you created yourself (it must carry the IP as a SAN)."
      fi
      [[ -n "$ADMIN_EMAIL" ]] || die "TLS_MODE=acme requires ADMIN_EMAIL"
      ;;
    existing)
      [[ -n "$TLS_SECRET" ]] || die "TLS_MODE=existing requires TLS_SECRET"
      kubectl get secret "$TLS_SECRET" -n "$NAMESPACE" >/dev/null 2>&1 \
        || die "TLS_MODE=existing but secret $TLS_SECRET does not exist in namespace $NAMESPACE.
       Create it first:
         kubectl create namespace $NAMESPACE --dry-run=client -o yaml | kubectl apply -f -
         kubectl create secret tls $TLS_SECRET -n $NAMESPACE \\
           --cert=/path/to/fullchain.pem --key=/path/to/privkey.pem"
      ;;
    none)
      warn "TLS_MODE=none -- the platform AND Keycloak will be served over plain HTTP."
      ;;
    *) die "TLS_MODE must be acme, existing or none (got: $TLS_MODE)" ;;
  esac

  case "$UNTAINT_CONTROL_PLANE" in auto|true|false) ;;
    *) die "BDP_UNTAINT_CONTROL_PLANE must be auto, true or false (got: $UNTAINT_CONTROL_PLANE)" ;;
  esac

  if [[ -n "$LICENSE_FILE" ]]; then
    [[ -s "$LICENSE_FILE" ]] || die "BDP_LICENSE_FILE=$LICENSE_FILE does not exist or is empty"
    [[ "$BILLING_MODE" == byol ]] \
      || warn "BDP_LICENSE_FILE is set but billing.mode=$BILLING_MODE does not use a licence file -- ignoring it"
  fi
  [[ "$POD_SLOTS_PLATFORM" =~ ^[0-9]+$ ]] || die "BDP_POD_SLOTS_PLATFORM must be a number (got: $POD_SLOTS_PLATFORM)"
  [[ "$MIN_FREE_DISK_GB" =~ ^[0-9]+$ ]]   || die "BDP_MIN_FREE_DISK_GB must be a number (got: $MIN_FREE_DISK_GB)"

  ensure_chart
}

# Pod-count headroom. Each node runs at most status.capacity.pods pods (the
# kubelet's max-pods: 110 by default on k3s/kubeadm/RKE2), whatever its CPU or
# memory. The platform itself is ~45 pods and every catalogue tool adds more:
# bdp47 (2026-11-29) reached 107/110 with 66 tool pods, and new pods then sat
# Pending with "0/1 nodes are available: 1 Too many pods" while the node had
# 86% of its CPU free. Warn only -- raising max-pods is a node setting this
# script does not own (see docs/SETUP-EXISTING-KUBERNETES.txt, STEP 0).
#
# Only nodes that accept ordinary pods count. MTN (2026-12-22) had two nodes and
# "220 slots", but one was the tainted control plane: the other filled up at 110
# and nothing had said so. Runs after step 0, which may open that node.
POD_SLOTS_WANTED="${POD_SLOTS_WANTED:-200}"

# Filled by count_pod_slots. POD_SLOTS_USABLE is "name<TAB>slots" per node
# that accepts ordinary pods; later steps reuse it as the list of nodes tools
# can land on.
POD_SLOTS_USABLE=""
POD_SLOTS_RESERVED=""
POD_SLOTS_CAP=0
POD_SLOTS_USED=0
count_pod_slots() {
  local nodes
  nodes="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.pods}{"\t"}{.spec.unschedulable}{"\t"}{.spec.taints[*].effect}{"\n"}{end}' 2>/dev/null || true)"
  # The leading "(^| )" keeps PreferNoSchedule, which is only a preference.
  POD_SLOTS_USABLE="$(awk -F'\t' '$1 != "" && $3 != "true" && $4 !~ /(^| )No(Schedule|Execute)( |$)/ {print $1 "\t" $2}' <<<"$nodes")"
  POD_SLOTS_RESERVED="$(awk -F'\t' '$1 != "" && ($3 == "true" || $4 ~ /(^| )No(Schedule|Execute)( |$)/) {printf "%s%s", s, $1; s=" "}' <<<"$nodes")"
  POD_SLOTS_CAP="$(awk -F'\t' '{s+=$2} END {print s+0}' <<<"$POD_SLOTS_USABLE")"
  POD_SLOTS_USED="$(kubectl get pods -A --no-headers -o custom-columns=NODE:.spec.nodeName \
      --field-selector=spec.nodeName!=,status.phase!=Succeeded,status.phase!=Failed 2>/dev/null \
    | awk 'NR==FNR {split($0, f, "\t"); ok[f[1]]=1; next} ($1 in ok) {n++} END {print n+0}' <(echo "$POD_SLOTS_USABLE") - || true)"
  POD_SLOTS_USED="${POD_SLOTS_USED:-0}"
}

# Raises the kubelet's pod limit on THIS node, when it is a k3s node this
# script is allowed to administer (the same test as the host fixes in step -1).
# Written as a drop-in so the operator's own config.yaml is never edited; the
# "+" appends to any kubelet-arg list already there instead of replacing it.
# Other nodes of a multi-node cluster keep their own limit -- those are named
# in the warning below, because nothing run from here can change them.
# Returns 0 only when the limit was changed.
raise_local_max_pods() {
  [[ "$BOOTSTRAP" != false && "$(uname -s)" == Linux ]] || return 1
  local unit=""
  if systemctl cat k3s.service >/dev/null 2>&1; then unit=k3s
  elif systemctl cat k3s-agent.service >/dev/null 2>&1; then unit=k3s-agent
  else return 1
  fi

  local me row cur
  me="$(hostname 2>/dev/null || true)"
  row="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.allocatable.pods}{"\n"}{end}' 2>/dev/null \
    | awk -F'\t' -v h="$me" 'BEGIN {h = tolower(h); s = h; sub(/[.].*/, "", s)}
        {n = tolower($1); m = n; sub(/[.].*/, "", m)}
        n == h || m == s {print $1 "\t" $2; exit}' || true)"
  [[ -n "$row" ]] || return 1
  cur="${row#*$'\t'}"
  [[ "$cur" =~ ^[0-9]+$ ]] || return 1
  (( cur < K3S_MAX_PODS )) || return 1

  local sudo_cmd="$SUDO"
  if (( EUID != 0 )) && [[ -z "$sudo_cmd" ]]; then
    command -v sudo >/dev/null || return 1
    sudo_cmd=sudo
  fi
  if $sudo_cmd grep -rqs 'max-pods' /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d 2>/dev/null; then
    warn "this node allows $cur pods and its k3s configuration already sets max-pods --
   leaving it as it is. Raise that value to $K3S_MAX_PODS and restart $unit to add pod slots."
    return 1
  fi

  info "raising this node's pod limit from $cur to $K3S_MAX_PODS (kubelet max-pods) and restarting $unit"
  info "running pods keep running through the restart; the API is away for a few seconds"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ write /etc/rancher/k3s/config.yaml.d/90-bdp-max-pods.yaml; systemctl restart %s\033[0m\n' "$unit"
    return 1
  fi
  $sudo_cmd mkdir -p /etc/rancher/k3s/config.yaml.d
  printf '%s\n' "# Written by setup-existing-k8s.sh: BDP plus a handful of tools needs more" \
                "# than the default 110 pods per node." \
                "kubelet-arg+:" \
                "  - \"max-pods=$K3S_MAX_PODS\"" \
    | $sudo_cmd tee /etc/rancher/k3s/config.yaml.d/90-bdp-max-pods.yaml >/dev/null
  if ! $sudo_cmd systemctl restart "$unit"; then
    # Put it back exactly as it was: a node that will not start is far worse
    # than one with too few pod slots.
    warn "$unit did not restart with the new pod limit -- removing it again and restarting"
    $sudo_cmd rm -f /etc/rancher/k3s/config.yaml.d/90-bdp-max-pods.yaml
    $sudo_cmd systemctl restart "$unit" || true
    return 1
  fi

  local i now
  for i in $(seq 1 60); do
    now="$(kubectl get node "${row%%$'\t'*}" -o jsonpath='{.status.allocatable.pods}' 2>/dev/null || true)"
    if [[ "$now" =~ ^[0-9]+$ ]] && (( now >= K3S_MAX_PODS )); then break; fi
    sleep 3
  done
  kubectl wait --for=condition=Ready "node/${row%%$'\t'*}" --timeout=180s >/dev/null 2>&1 || true
  if [[ "$now" =~ ^[0-9]+$ ]] && (( now >= K3S_MAX_PODS )); then
    info "this node now allows $now pods"
    return 0
  fi
  warn "restarted $unit but the node still reports ${now:-?} pods -- check: sudo journalctl -u $unit -n 50"
  return 1
}

check_pod_slots() {
  local free
  count_pod_slots
  if [[ "$POD_SLOTS_CAP" == 0 ]]; then
    warn "no node that accepts ordinary pods was found${POD_SLOTS_RESERVED:+ (reserved: $POD_SLOTS_RESERVED)} -- skipping the pod-slot check"
    return
  fi

  # Too few slots is fixed here where it can be, instead of only described:
  # first this node's own limit, then the control-plane node kubeadm reserves.
  if (( POD_SLOTS_CAP < POD_SLOTS_WANTED )); then
    if raise_local_max_pods; then count_pod_slots; fi
  fi
  if (( POD_SLOTS_CAP < POD_SLOTS_WANTED )) && [[ "$UNTAINT_CONTROL_PLANE" == auto ]] \
       && kubectl get nodes -o jsonpath='{.items[*].spec.taints[*].key}' 2>/dev/null \
            | grep -q 'node-role.kubernetes.io/control-plane'; then
    info "only $POD_SLOTS_CAP pod slots on the worker nodes, and BDP with a handful of tools needs ~$POD_SLOTS_WANTED"
    info "opening the control-plane node to ordinary pods as well (BDP_UNTAINT_CONTROL_PLANE=false keeps it reserved)"
    run kubectl taint nodes --all node-role.kubernetes.io/control-plane- || true
    count_pod_slots
  fi

  free=$(( POD_SLOTS_CAP - POD_SLOTS_USED ))
  info "pod slots: $POD_SLOTS_USED used of $POD_SLOTS_CAP on nodes that accept tools, $free free"
  if [[ -n "$POD_SLOTS_RESERVED" ]] && (( POD_SLOTS_CAP < POD_SLOTS_WANTED )); then
    warn "reserved, so not available to BDP or its tools: $POD_SLOTS_RESERVED
       To use the control-plane node as well, re-run with BDP_UNTAINT_CONTROL_PLANE=true, or:
         kubectl taint nodes <node> node-role.kubernetes.io/control-plane:NoSchedule-"
  fi
  if (( POD_SLOTS_CAP < POD_SLOTS_WANTED )); then
    warn "the cluster allows only $POD_SLOTS_CAP pods in total (max-pods per node). BDP plus a
       handful of catalogue tools needs ~${POD_SLOTS_WANTED}; past the limit new pods stay
       Pending with \"Too many pods\". Raise the kubelet's max-pods (k3s: add
         kubelet-arg:
           - \"max-pods=250\"
       to /etc/rancher/k3s/config.yaml, then: sudo systemctl restart k3s;
       kubeadm: set
         maxPods: 250
       in /var/lib/kubelet/config.yaml on each node, then: sudo systemctl restart kubelet.
       With a /24 pod range per node, the default, do not go above 250), or add a node
       -- see docs/SETUP-EXISTING-KUBERNETES.txt, STEP 0."
  fi

  # A first install into a cluster that cannot hold the platform is stopped
  # here, in seconds, rather than left to time out with half its pods Pending.
  # An upgrade is let through: its pods are already among the ones counted.
  if (( POD_SLOTS_PLATFORM > 0 && free < POD_SLOTS_PLATFORM )) \
       && ! helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
    if [[ "$DRY_RUN" == 1 ]]; then
      warn "only $free pod slots are free and the platform needs ~$POD_SLOTS_PLATFORM -- a real run stops here"
    else
      die "only $free pod slots are free on the nodes that accept pods, and the platform
       itself needs ~$POD_SLOTS_PLATFORM. Its pods would sit Pending (\"Too many pods\").
       Raise max-pods or add a node as described above, then re-run.
       (BDP_POD_SLOTS_PLATFORM=0 skips this check.)"
    fi
  fi
  if (( free < 30 )); then
    warn "only $free free pod slots -- installing tools or upgrading may leave pods Pending (\"Too many pods\")"
  fi
}

# Free disk on the nodes that accept pods, read from each kubelet's own
# summary -- the Node object only carries the size of the disk, not what is
# left of it. Fail-soft: a cluster that will not answer (no nodes/proxy
# permission, a managed control plane) is skipped, not refused.
check_disk() {
  (( MIN_FREE_DISK_GB > 0 )) || return 0
  [[ -n "$POD_SLOTS_USABLE" ]] || return 0

  local node raw avail gb best=-1 low="" pressure
  while IFS=$'\t' read -r node _; do
    [[ -n "$node" ]] || continue
    raw="$(kubectl get --raw "/api/v1/nodes/$node/proxy/stats/summary" 2>/dev/null </dev/null | tr -d ' \n\t' || true)"
    # The first "fs" object is the node's own filesystem (the per-container
    # ones are called rootfs/logs, the image store imageFs).
    avail="$(grep -o '"fs":{[^}]*}' <<<"$raw" | head -1 | grep -o '"availableBytes":[0-9]*' | cut -d: -f2 || true)"
    [[ "$avail" =~ ^[0-9]+$ ]] || continue
    gb=$(( avail / 1073741824 ))
    info "node $node: $gb GiB of disk free"
    if (( gb > best )); then best=$gb; fi
    if (( gb < 100 )); then low+=" $node(${gb}Gi)"; fi
  done <<<"$POD_SLOTS_USABLE"

  pressure="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .status.conditions[?(@.type=="DiskPressure")]}{.status}{end}{"\n"}{end}' 2>/dev/null \
    | awk -F'\t' '$2 == "True" {printf "%s%s", s, $1; s=" "}' || true)"
  if [[ -n "$pressure" ]]; then
    warn "these nodes report DiskPressure, and evict pods until space is freed: $pressure"
  fi

  if (( best < 0 )); then
    info "free disk could not be read from the kubelets -- skipping the disk check"
    return 0
  fi
  if (( best < MIN_FREE_DISK_GB )) && ! helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
    if [[ "$DRY_RUN" == 1 ]]; then
      warn "no node has $MIN_FREE_DISK_GB GiB of disk free (the most is $best) -- a real run stops here"
    else
      die "no node has $MIN_FREE_DISK_GB GiB of disk free (the most is $best GiB). The platform
       claims 60 Gi of volumes and pulls ~25 GB of images before any tool is added;
       a node that fills up evicts pods. Free or add disk, then re-run.
       (BDP_MIN_FREE_DISK_GB=0 skips this check.)"
    fi
  fi
  if [[ -n "$low" ]]; then
    warn "less than 100 GiB of disk free on:$low
       Enough for the platform; each data tool adds its images and volumes (10-50 Gi
       apiece). Watch it, or tools will fail later with evicted pods."
  fi
}

# The chart is the ONE thing this script cannot fetch on demand from a public
# URL, so it is the only real prerequisite. Running from inside a clone, it is
# already next door; running from a script copied onto a bare machine, clone it.
ensure_chart() {
  if [[ ! -d "$CHART_DIR" ]]; then
    command -v git >/dev/null \
      || die "chart not found at $CHART_DIR and git is not installed to fetch it.
       Either install git, or clone the repo yourself and re-run from inside it:
         git clone $REPO_URL"

    if [[ -d "$REPO_DIR/.git" ]]; then
      info "chart not beside the script; refreshing existing clone $REPO_DIR"
      git -C "$REPO_DIR" pull --ff-only >/dev/null 2>&1 \
        || warn "could not fast-forward $REPO_DIR -- using it as it stands"
    else
      info "chart not beside the script; cloning $REPO_URL -> $REPO_DIR"
      local -a ref=()
      [[ -n "$REPO_REF" ]] && ref=(--branch "$REPO_REF")
      git clone --depth 1 "${ref[@]}" "$REPO_URL" "$REPO_DIR" \
        || die "clone failed. A private repo needs credentials; clone it by hand and
       point BDP_CHART_DIR at its charts/bdp."
    fi
    CHART_DIR="$REPO_DIR/charts/bdp"
    [[ -d "$CHART_DIR" ]] || die "cloned $REPO_URL but $CHART_DIR is still missing"
  fi

  # The repo ships PATCHED vendored subcharts in charts/bdp/charts/. NEVER run
  # `helm dependency build` to recreate them: it fetches unpatched upstream
  # copies and breaks the registry wiring. A stale clone from before 2026-08-07
  # has no charts/ dir at all, and helm would otherwise fail deep inside the
  # install with "found in Chart.yaml, but missing in charts/".
  if [[ -f "$CHART_DIR/Chart.yaml" ]] && grep -q '^dependencies:' "$CHART_DIR/Chart.yaml"; then
    [[ -d "$CHART_DIR/charts" ]] \
      || die "$CHART_DIR/charts/ is missing -- this clone predates the vendored subcharts.
       Run 'git pull'. Do NOT run 'helm dependency build': it would fetch
       unpatched upstream subcharts and break the registry wiring."
  fi
  info "chart: $CHART_DIR"
}

# ── Step 0: single-node taint ────────────────────────────────────────
# kubeadm taints the control plane NoSchedule. On a single-node cluster that
# means nothing ever starts.
step0_untaint() {
  log "Step 0 - control-plane taint"

  local nodes
  nodes="$(kubectl get nodes --no-headers | wc -l | tr -d ' ')"
  info "$nodes node(s)"

  if ! kubectl get nodes -o jsonpath='{.items[*].spec.taints[*].key}' \
       | grep -q 'node-role.kubernetes.io/control-plane'; then
    info "no control-plane taint, nothing to do"
    return
  fi

  if [[ "$UNTAINT_CONTROL_PLANE" == false ]]; then
    info "BDP_UNTAINT_CONTROL_PLANE=false: leaving the control-plane taint in place"
    return
  fi
  if (( nodes > 1 )) && [[ "$UNTAINT_CONTROL_PLANE" != true ]]; then
    info "multi-node cluster: leaving the control-plane taint in place"
    return
  fi

  info "removing the control-plane NoSchedule taint so pods can run there"
  run kubectl taint nodes --all node-role.kubernetes.io/control-plane- || true
}

# ── Step 1: storage ──────────────────────────────────────────────────
# postgres, redis, keycloak, prometheus and loki all create PVCs from the
# default class. Without one they sit Pending forever.
step1_storage() {
  log "Step 1 - storage"

  # kubectl marks the default class "<name> (default)" in the NAME column --
  # the same thing the doc tells you to look for by eye.
  local default_sc
  default_sc="$(kubectl get storageclass --no-headers 2>/dev/null \
    | awk '$0 ~ /\(default\)/ { print $1; exit }' || true)"

  if [[ -n "$default_sc" ]]; then
    info "default StorageClass: $default_sc"
  else
    info "no default StorageClass -- installing the local-path provisioner"
    run kubectl apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/$LOCAL_PATH_VERSION/deploy/local-path-storage.yaml"
    run kubectl patch storageclass local-path \
      -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
    run kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=120s
    default_sc=local-path
    info "default StorageClass: local-path (ReadWriteOnce only)"
  fi

  # An RWX class that is not actually RWX leaves the shared PVC Pending, which
  # is a confusing failure much later. Say what was chosen, loudly.
  if [[ -n "$SHARED_STORAGE_CLASS" ]]; then
    kubectl get storageclass "$SHARED_STORAGE_CLASS" >/dev/null 2>&1 \
      || die "SHARED_STORAGE_CLASS=$SHARED_STORAGE_CLASS does not exist on this cluster"
    info "shared tool storage: $SHARED_STORAGE_CLASS (must be ReadWriteMany-capable)"
  else
    info "shared tool storage: DISABLED (no RWX class configured)"
  fi
}

# ── Step 2: ingress ──────────────────────────────────────────────────
# Reuses whatever is already installed. Only a cluster with no ingress
# controller at all gets one installed here.
step2_ingress() {
  log "Step 2 - ingress controller"

  if kubectl get ingressclass "$INGRESS_CLASS" >/dev/null 2>&1; then
    info "ingressclass $INGRESS_CLASS already exists -- reusing it"
    ensure_ingress_header_limits
  elif [[ -n "$(kubectl get ingressclass --no-headers 2>/dev/null)" ]]; then
    die "an ingress controller exists but not with class '$INGRESS_CLASS'.
       Classes found: $(kubectl get ingressclass --no-headers | awk '{print $1}' | tr '\n' ' ')
       Set INGRESS_CLASS to the one you want to use."
  else
    install_ingress_nginx
  fi

  discover_ingress_ip
}

# nginx's default header limit (4 x 8k) is too small for this platform: every
# tool is served on the SAME host (IP mode: <ip>:<nodeport>), browsers do not
# separate cookies by port, so the oauth2-proxy / Superset / NiFi / Keycloak /
# UI cookies all ride on every request to <ip>/auth. On 10.0.4.47 (2026-12-01)
# Superset's "Sign in with Keycloak" died with nginx "400 Request Header Or
# Cookie Too Large". These are controller-wide ConfigMap keys; nginx has no
# per-Ingress annotation for them.
INGRESS_HEADER_FLAGS=(
  --set-string 'controller.config.large-client-header-buffers=4 32k'
  --set-string controller.config.client-header-buffer-size=16k
  --set-string controller.config.proxy-buffer-size=16k
)

# Single node: the controller listens on the node's own 80/443 directly.
# hostPort (what this used to install) depends on DNAT rules that the CNI
# writes once, when the pod starts -- stopping firewalld or restarting k3s
# wipes them while the pod keeps running, and port 80 then answers nothing,
# from outside AND from pods (BDP-DC-FR, 2026-12-17: browser 502, then
# connection refused; IP-mode login cannot work). hostNetwork has no such
# rules to lose. Recreate, because old and new pod cannot both hold port 80
# on one node, so a rolling update would wait forever.
INGRESS_HOSTNET_FLAGS=(
  --set controller.hostNetwork=true
  --set controller.hostPort.enabled=false
  --set controller.dnsPolicy=ClusterFirstWithHostNet
  --set controller.updateStrategy.type=Recreate
)

# A reused controller keeps whatever it was installed with. If it is the
# ingress-nginx release this script (or the chart NOTES) creates, add the
# header limits in place: same chart version, every other value kept.
# A controller someone else owns is only warned about -- not ours to change.
ensure_ingress_header_limits() {
  local ver current
  ver="$(helm list -n ingress-nginx -f '^ingress-nginx$' -o json 2>/dev/null \
    | sed -n 's/.*"chart":"ingress-nginx-\([^"]*\)".*/\1/p' || true)"
  if [[ -z "$ver" ]]; then
    warn "ingress controller is not the Helm release ingress-nginx/ingress-nginx;
       make sure its config has large-client-header-buffers=\"4 32k\",
       client-header-buffer-size=16k and proxy-buffer-size=16k, or tool sign-in
       can fail with '400 Request Header Or Cookie Too Large'"
    return 0
  fi
  current="$(kubectl get cm -n ingress-nginx ingress-nginx-controller \
    -o jsonpath='{.data.large-client-header-buffers}' 2>/dev/null || true)"
  if [[ "$current" == "4 32k" ]]; then
    info "ingress-nginx header limits already set"
  else
    info "raising ingress-nginx header limits (chart $ver, other values kept)"
    helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null 2>&1 || true
    helm repo update ingress-nginx >/dev/null
    run helm upgrade ingress-nginx ingress-nginx/ingress-nginx \
      -n ingress-nginx --version "$ver" --reuse-values \
      "${INGRESS_HEADER_FLAGS[@]}"
  fi

  ensure_ingress_hostnet "$ver"
}

# A single-node controller installed in hostPort mode by an earlier version
# of this script loses its port-80 forwarding the first time firewalld stops
# or k3s restarts (see INGRESS_HOSTNET_FLAGS). Switch it to the host network,
# but ONLY when that has demonstrably happened: run on the node itself, the
# controller Running, and the node IP still answering nothing on port 80. A
# working hostPort install (kubeadm, no firewalld) is left exactly as it is.
ensure_ingress_hostnet() {
  local ver="$1" nodes hostnet node_ip code
  nodes="$(kubectl get nodes --no-headers | wc -l | tr -d ' ')"
  (( nodes == 1 )) || return 0

  hostnet="$(kubectl get deploy -n ingress-nginx ingress-nginx-controller \
    -o jsonpath='{.spec.template.spec.hostNetwork}' 2>/dev/null || true)"
  [[ "$hostnet" == true ]] && { info "ingress-nginx is on the host network"; return 0; }

  node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
  [[ -n "$node_ip" ]] || return 0
  # Only judgeable from the node itself: from a workstation, a refused port
  # 80 says more about the network in between than about the controller.
  [[ " $(hostname -I 2>/dev/null || true) " == *" $node_ip "* ]] || return 0
  command -v curl >/dev/null || return 0

  kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=120s >/dev/null 2>&1 || true
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$node_ip/" 2>/dev/null || true)"
  if [[ -n "$code" && "$code" != 000 ]]; then
    info "ingress answers on $node_ip:80 (HTTP $code) -- hostPort mode left as it is"
    return 0
  fi

  info "ingress-nginx is Running but $node_ip:80 answers nothing -- its hostPort"
  info "forwarding is gone. Moving it to the host network (chart $ver, values kept)"
  helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null 2>&1 || true
  helm repo update ingress-nginx >/dev/null
  run helm upgrade ingress-nginx ingress-nginx/ingress-nginx \
    -n ingress-nginx --version "$ver" --reuse-values \
    "${INGRESS_HOSTNET_FLAGS[@]}"
  run kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=300s
}

install_ingress_nginx() {
  local nodes
  nodes="$(kubectl get nodes --no-headers | wc -l | tr -d ' ')"

  helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null
  helm repo update ingress-nginx >/dev/null

  if (( nodes == 1 )); then
    # No load balancer to hand out an EXTERNAL-IP on a single node, so bind
    # the controller to the node's own 80/443 instead. A plain ClusterIP
    # install with no hostPort is unreachable from outside -- the failure mode
    # the doc warns about.
    info "single node -- installing ingress-nginx on the host network (80/443 on the node)"
    run helm install ingress-nginx ingress-nginx/ingress-nginx \
      -n ingress-nginx --create-namespace \
      "${INGRESS_HOSTNET_FLAGS[@]}" \
      --set controller.service.type=ClusterIP \
      "${INGRESS_HEADER_FLAGS[@]}"
  else
    # Bare metal needs MetalLB (or another allocator) already present for this
    # to get an address; on a cloud provider the service type does it.
    info "installing ingress-nginx with a LoadBalancer service"
    run helm install ingress-nginx ingress-nginx/ingress-nginx \
      -n ingress-nginx --create-namespace \
      "${INGRESS_HEADER_FLAGS[@]}"
  fi

  run kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=300s
}

# Works out the address users will hit, for the DNS check in step 3.
discover_ingress_ip() {
  # IP mode already knows the answer -- DOMAIN *is* the entry point. Discovering
  # a different address (the node's public egress, say) and then talking about
  # DNS records is noise at best and misleading at worst.
  if [[ "$IP_MODE" == true ]]; then
    INGRESS_IP="$DOMAIN"
    INGRESS_IP_AUTHORITATIVE=true
    info "ingress entry point: $INGRESS_IP (the configured address)"
    # Still record whether a LoadBalancer fronts things; unrelated to naming.
    kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
      | grep -q . || INGRESS_HOSTPORT_MODE=true
    return
  fi

  # AWS hands out a hostname rather than an ip, so take whichever is set.
  # Computed before the override below, because whether a LoadBalancer exists
  # is a separate question from what address the operator told us to use.
  local svc_ip
  svc_ip="$(kubectl get svc -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}{"\n"}{end}' \
    2>/dev/null | grep -v '^$' | head -1 || true)"
  [[ -n "$svc_ip" ]] || INGRESS_HOSTPORT_MODE=true

  # An operator-supplied address always wins: on a NAT'd node it is the only
  # source that can be right, because the public address appears nowhere in
  # the cluster's own API.
  if [[ -n "$INGRESS_IP" ]]; then
    INGRESS_IP_AUTHORITATIVE=true
    info "ingress entry point: $INGRESS_IP (configured)"
    return
  fi

  if [[ -n "$svc_ip" ]]; then
    INGRESS_IP="$svc_ip"
    INGRESS_IP_AUTHORITATIVE=true
    info "ingress entry point: $INGRESS_IP (LoadBalancer EXTERNAL-IP)"
    return
  fi

  # hostPort mode: the entry point is the node itself.
  local ext_ip
  ext_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true)"
  if [[ -n "$ext_ip" ]]; then
    INGRESS_IP="$ext_ip"
    INGRESS_IP_AUTHORITATIVE=true
    info "ingress entry point: $INGRESS_IP (node ExternalIP, hostPort)"
    return
  fi

  # No ExternalIP means the node is typically behind NAT, and its public address
  # exists nowhere in the cluster API. Ask the internet what address this node
  # comes from. On the usual cloud NAT the egress and ingress addresses are the
  # same one, which makes this a real answer rather than a guess -- but they CAN
  # differ (separate SNAT pool, or inbound DNAT from another address), so it is
  # only trusted when the platform's own DNS agrees with it.
  local echoed
  for svc in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
    echoed="$(curl -s --max-time 10 "$svc" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ "$echoed" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
    echoed=""
  done

  if [[ -n "$echoed" ]]; then
    # Corroborate against DNS before trusting it. Agreement means two
    # independent sources say the same thing, which is what an operator-supplied
    # value would have told us anyway.
    local resolved=""
    if command -v dig >/dev/null; then
      resolved="$(dig +short "$DOMAIN" 2>/dev/null | tail -1)"
    elif command -v getent >/dev/null; then
      # `|| true`: getent exits non-zero for a name with no record, and under
      # `set -e -o pipefail` that ended the script right here, without a word.
      resolved="$(getent hosts "$DOMAIN" 2>/dev/null | awk '{print $1}' | head -1 || true)"
    fi

    INGRESS_IP="$echoed"
    if [[ -n "$resolved" && "$resolved" == "$echoed" ]]; then
      INGRESS_IP_AUTHORITATIVE=true
      info "ingress entry point: $INGRESS_IP (node's public address, confirmed by DNS)"
    else
      INGRESS_IP_AUTHORITATIVE=false
      info "ingress entry point: $INGRESS_IP (node's public egress address)"
      info "DNS for $DOMAIN says '${resolved:-nothing}' -- not treating these as"
      info "comparable; set INGRESS_IP if inbound traffic arrives on another address"
    fi
    return
  fi

  # Nothing external answered either. Fall back to the private address purely
  # for orientation -- it is never what public DNS resolves to.
  INGRESS_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
  INGRESS_IP_AUTHORITATIVE=false
  if [[ -n "$INGRESS_IP" ]]; then
    info "ingress entry point: node InternalIP $INGRESS_IP (hostPort)"
    info "no ExternalIP and no internet egress to discover the public one --"
    info "set INGRESS_IP if this node is behind NAT"
  else
    warn "could not determine the ingress IP -- the DNS check below is best-effort"
  fi
}

# ── Step 3: DNS ──────────────────────────────────────────────────────
# Both names must resolve publicly. Without keycloak.<domain>, login fails;
# with acme, an unresolvable name means the challenge can never be reached and
# the install finishes with a certificate stuck READY:False.
step3_dns() {
  log "Step 3 - DNS"

  # Nothing to check: an IP is not resolved, it is dialled. The one thing that
  # WOULD matter -- can traffic actually reach this address -- is verified in
  # step 5b against the running platform, which is a real answer rather than a
  # guess about a name.
  if [[ "$IP_MODE" == true ]]; then
    info "IP mode: no names to resolve, skipping"
    return
  fi

  local resolver=""
  command -v dig     >/dev/null && resolver=dig
  [[ -n "$resolver" ]] || { command -v getent >/dev/null && resolver=getent; }
  [[ -n "$resolver" ]] || { warn "neither dig nor getent available -- skipping the DNS check"; return; }

  # Only worth comparing against a literal address we actually trust. A cloud
  # LoadBalancer hostname is a CNAME target, so the resolved address
  # legitimately differs; a guessed InternalIP is a private address behind NAT.
  # In both cases "does it resolve at all" is the whole check.
  local expect=""
  if [[ "$INGRESS_IP_AUTHORITATIVE" == true && "$INGRESS_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    expect="$INGRESS_IP"
  fi

  local host failed=0
  for host in "$DOMAIN" "$KEYCLOAK_HOST"; do
    local got
    if [[ "$resolver" == dig ]]; then
      got="$(dig +short "$host" | tail -1)"
    else
      got="$(getent hosts "$host" | awk '{print $1}' | head -1 || true)"
    fi

    if [[ -z "$got" ]]; then
      warn "$host does not resolve"
      failed=1
    elif [[ -n "$expect" && "$got" != "$expect" ]]; then
      warn "$host resolves to $got, expected the ingress IP $expect"
      failed=1
    else
      info "$host -> $got"
    fi
  done

  # Tool UIs are published as <tool>.$DOMAIN (spark.$DOMAIN, nifi.$DOMAIN...).
  # Only a wildcard record covers names that do not exist yet, so ask for one
  # that cannot have a record of its own.
  local wild_name="bdp-dns-check-$RANDOM$RANDOM.$DOMAIN" wild
  if [[ "$resolver" == dig ]]; then
    wild="$(dig +short "$wild_name" | tail -1)"
  else
    wild="$(getent hosts "$wild_name" | awk '{print $1}' | head -1 || true)"
  fi
  if [[ -n "$wild" ]]; then
    info "*.$DOMAIN -> $wild (tool UIs will resolve)"
    if [[ -n "$expect" && "$wild" != "$expect" ]]; then
      warn "*.$DOMAIN resolves to $wild, not the ingress IP $expect -- tool UIs will not open"
    fi
  else
    warn "there is no wildcard DNS record for *.$DOMAIN. Every tool installed from the
   catalogue gets a UI at <tool>.$DOMAIN; without the wildcard each of those needs its
   own record before its UI opens (and, with TLS_MODE=acme, before its certificate can
   be issued). Add:   *.$DOMAIN   A   ${INGRESS_IP:-<ingress IP>}"
  fi

  if (( failed )); then
    if [[ "$TLS_MODE" == acme ]]; then
      die "DNS is not ready and TLS_MODE=acme -- the HTTP-01 challenge would never
       complete. Point these at ${INGRESS_IP:-the ingress IP} and re-run:
         *.$DOMAIN            (wildcard, covers provisioned tool subdomains too)
       or, without wildcard support, two A records:
         $DOMAIN
         $KEYCLOAK_HOST
       For a quick test without DNS, set DOMAIN=${INGRESS_IP:-<ip>}.sslip.io"
    fi
    warn "continuing with unresolved DNS because TLS_MODE=$TLS_MODE -- login will fail until it resolves"
  fi
}

# ── Step 4a: registry credentials ────────────────────────────────────
# The pull secret MUST exist before the install. The kube-prometheus-stack
# admission job is a PRE-INSTALL HOOK: it runs before the chart's own
# manifests are applied, so a chart-created secret does not exist yet when
# that hook pod tries to pull, and the install wedges in ImagePullBackOff
# until the timeout. Hence kubectl here, and registryCredentials.create=false
# in the values file below.
step4a_registry() {
  log "Step 4a - registry pull secret"

  kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml \
    | apply_stdin "namespace/$NAMESPACE"

  kubectl create secret docker-registry "$PULL_SECRET" -n "$NAMESPACE" \
    --docker-server="$REGISTRY" \
    --docker-username="$REGISTRY_USERNAME" \
    --docker-password="$REGISTRY_PASSWORD" \
    --dry-run=client -o yaml \
    | apply_stdin "secret/$PULL_SECRET"
  info "secret $PULL_SECRET -> $REGISTRY"

  # A dry pass still needs a real file for the helm render below, but must not
  # clobber a hand-edited one -- so it writes a throwaway copy instead.
  if [[ "$DRY_RUN" == 1 ]]; then
    VALUES_FILE="$(mktemp)"
    CLEANUP_FILES+=("$VALUES_FILE")
    info "dry run: writing values to $VALUES_FILE instead of ${BDP_VALUES_FILE:-$HOME/pull-secrets.yaml}"
  fi

  # loki and alloy take their pull secrets under different keys than the
  # platform chart, so all three have to be named explicitly.
  cat > "$VALUES_FILE" <<EOF
# GENERATED by scripts/setup-existing-k8s.sh -- safe to delete and regenerate.
# Contains no credentials: it only names the secret created with kubectl.
global:
  registryCredentials:
    create: false
  imagePullSecrets: [{name: $PULL_SECRET}]
loki:
  imagePullSecrets: [{name: $PULL_SECRET}]
alloy:
  global:
    image:
      pullSecrets: [{name: $PULL_SECRET}]
EOF
  info "values: $VALUES_FILE"
}

# ── Step 4a: licence ─────────────────────────────────────────────────
# Optional. The licence manager reads the secret when it starts, so on a first
# install it only has to exist before the chart goes in; on a later run a
# changed licence needs that one deployment restarted to be picked up.
step4a_license() {
  [[ -n "$LICENSE_FILE" && "$BILLING_MODE" == byol ]] || return 0
  log "Step 4a - licence"

  local out
  out="$(kubectl create secret generic "$LICENSE_SECRET" -n "$NAMESPACE" \
           --from-file=license.key="$LICENSE_FILE" --dry-run=client -o yaml \
         | apply_stdin "secret/$LICENSE_SECRET")"
  if [[ -n "$out" ]]; then info "$out"; fi
  if [[ "$out" == *configured* ]] \
       && kubectl get deploy/bdp-license-manager -n "$NAMESPACE" >/dev/null 2>&1; then
    info "the licence changed -- restarting the licence manager to load it"
    run kubectl -n "$NAMESPACE" rollout restart deploy/bdp-license-manager
  fi
}

# ── Step 4b: cert-manager CRDs ───────────────────────────────────────
# The chart renders Certificate/Issuer resources, so the CRDs must exist
# before the install -- and helm must be told it owns them, or it refuses
# with "invalid ownership metadata".
step4b_crds() {
  [[ "$TLS_MODE" == acme ]] || return 0
  log "Step 4b - cert-manager CRDs"

  run kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_CRDS/cert-manager.crds.yaml"

  local crd
  # grep finds nothing on a dry pass against a cluster without the CRDs, which
  # is not an error here -- the apply above is what would have created them.
  for crd in $(kubectl get crd -o name 2>/dev/null | grep cert-manager.io || true); do
    run kubectl label    "$crd" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
    run kubectl annotate "$crd" "meta.helm.sh/release-name=$RELEASE" \
                                "meta.helm.sh/release-namespace=$NAMESPACE" --overwrite >/dev/null
  done
  info "CRDs applied and adopted into release $RELEASE"
}

# ── Step 4b: KServe CRDs ─────────────────────────────────────────────
# The chart ships the KServe CRDs (vendored kserve-crd subchart, as ordinary
# templates) AND a ServingRuntime that uses them (templates/kserve-serving.yaml).
# helm maps every object to an API type before creating anything, so on a
# cluster without the CRDs a FIRST install fails outright: "no matches for
# kind ServingRuntime in version serving.kserve.io/v1alpha1 -- ensure CRDs are
# installed first" (BDP-DC-FR, 2026-12-17). Upgrades never hit it, because
# the CRDs are there by then. Create them up front and hand them to the
# release, exactly as step 4b does for cert-manager.
step4b_kserve_crds() {
  local sub="$CHART_DIR/charts/kserve-crd"
  [[ -d "$sub" ]] || return 0
  log "Step 4b - KServe CRDs"

  if kubectl get crd servingruntimes.serving.kserve.io >/dev/null 2>&1; then
    info "KServe CRDs already present"
  elif [[ "$DRY_RUN" == 1 ]]; then
    printf '   \033[2m+ helm template kserve-crd %s | kubectl apply --server-side -f -\033[0m\n' "$sub"
  else
    # --server-side: the InferenceService CRD is too large for client-side
    # apply's last-applied annotation ("metadata.annotations: Too long").
    helm template kserve-crd "$sub" | kubectl apply --server-side -f - >/dev/null \
      || die "could not create the KServe CRDs from $sub"
    info "KServe CRDs created"
  fi

  local crd owner
  for crd in $(kubectl get crd -o name 2>/dev/null | grep '\.serving\.kserve\.io$' || true); do
    owner="$(kubectl get "$crd" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null || true)"
    if [[ -n "$owner" && "$owner" != "$RELEASE" ]]; then
      # Owned by another release (a catalogue kserve-crd install): taking it
      # over would make that release's next upgrade or uninstall fight ours.
      warn "$crd belongs to helm release '$owner' -- leaving it; the install will
   refuse it. Either uninstall that release or set kserve-crd.enabled=false."
      continue
    fi
    run kubectl label    "$crd" app.kubernetes.io/managed-by=Helm --overwrite >/dev/null
    run kubectl annotate "$crd" "meta.helm.sh/release-name=$RELEASE" \
                                "meta.helm.sh/release-namespace=$NAMESPACE" --overwrite >/dev/null
  done
  info "KServe CRDs adopted into release $RELEASE"
}

# ── Step 4c: install ─────────────────────────────────────────────────
step4c_install() {
  log "Step 4c - helm install"

  local -a args=(
    "$RELEASE" "$CHART_DIR"
    -n "$NAMESPACE" --create-namespace
    -f "$VALUES_FILE"
    --set "global.externalDomain=$DOMAIN"
    --set "global.ingressClassName=$INGRESS_CLASS"
    --set "billing.mode=$BILLING_MODE"
    # Even without --wait, helm blocks on the post-install seed Job, and that
    # Job cannot finish until Keycloak and PostgreSQL are up -- ~11 minutes on
    # a cold first install. helm's default 5m gave up while the seed was still
    # running fine in the background.
    --timeout "${POD_TIMEOUT_SECS}s"
  )

  # Tool charts pinned to the private registry (nifi, api-gateway,
  # observability) are pulled by the provisioner's own helm OCI client, which
  # the image pull secret above does not cover: without these it pulls
  # anonymously and every such install 401s. Commas are escaped for --set.
  args+=(--set "global.airgapRegistryUsername=${REGISTRY_USERNAME//,/\\,}"
         --set "global.airgapRegistryPassword=${REGISTRY_PASSWORD//,/\\,}")

  # Only when they differ from the chart's defaults, so an install that sets
  # neither renders exactly what it rendered before.
  [[ "$TOOLS_NAMESPACE" == bdp-services ]] || args+=(--set "global.toolsNamespace=$TOOLS_NAMESPACE")
  [[ "$LICENSE_SECRET" == bdp-license ]]   || args+=(--set "billing.licenseSecretName=$LICENSE_SECRET")

  # IP mode: Keycloak serves under /auth rather than /. The chart cannot set this
  # itself -- the Keycloak subchart consumes httpRelativePath directly, with no
  # tpl, so a conditional in values.yaml would be taken literally -- and it is
  # load-bearing beyond the URL: the subchart's readiness probe is built from
  # the same value, so a mismatch leaves the pod permanently NotReady.
  # templates/ingress.yaml refuses to render if this disagrees with the domain.
  if [[ "$IP_MODE" == true ]]; then
    args+=(--set keycloak.httpRelativePath=/auth)
  fi

  if [[ -n "$SHARED_STORAGE_CLASS" ]]; then
    args+=(--set "sharedStorage.storageClass=$SHARED_STORAGE_CLASS")
  else
    args+=(--set sharedStorage.enabled=false)
  fi

  case "$TLS_MODE" in
    acme)
      args+=(--set global.tls.mode=acme
             --set "global.tlsSecretName=$TLS_SECRET"
             --set "global.adminEmail=$ADMIN_EMAIL")
      ;;
    existing)
      args+=(--set "global.tlsSecretName=$TLS_SECRET")
      [[ -n "$TOOLS_TLS_SECRET" ]]         && args+=(--set "global.tls.toolsSecretName=$TOOLS_TLS_SECRET")
      ;;
    none)
      args+=(--set global.insecureSkipTlsVerify=true)
      ;;
  esac

  # Keycloak host alias -- see the config block. Only meaningful without a
  # LoadBalancer, so "auto" resolves to the controller's ClusterIP there and to
  # nothing otherwise.
  local alias_ip="$KEYCLOAK_HOST_ALIAS_IP"
  # Meaningless in IP mode: hostAliases rewrites NAMES to addresses, and there is
  # no name here -- Keycloak is a path on the very address the pod would dial.
  # The chart ignores the value in IP mode too; this keeps the log honest.
  if [[ "$IP_MODE" == true ]]; then
    alias_ip=""
  elif [[ "$alias_ip" == auto ]]; then
    if [[ "$INGRESS_HOSTPORT_MODE" == true ]]; then
      # Identify the controller Service by the port it publishes, not by
      # `component=controller` alone: that label is generic (the chart's own
      # bdp-cert-manager carries it too) and a namespace-wide items[0] then
      # returns whichever sorts first -- silently pinning Keycloak at the wrong
      # service. The ingress controller is the one serving port 80; its
      # admission webhook Service serves only 443.
      alias_ip="$(kubectl get svc -A -l app.kubernetes.io/name=ingress-nginx --no-headers \
        -o custom-columns=IP:.spec.clusterIP,PORTS:.spec.ports[*].port 2>/dev/null \
        | awk '$2 ~ /(^|,)80(,|$)/ { print $1; exit }' || true)"
      [[ -n "$alias_ip" ]] || alias_ip="$(kubectl get svc -n ingress-nginx ingress-nginx-controller \
        -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
      if [[ -n "$alias_ip" ]]; then
        info "hostPort ingress: pinning $KEYCLOAK_HOST to controller ClusterIP $alias_ip inside the cluster"
      else
        warn "hostPort ingress but the controller ClusterIP could not be found -- if login
   fails with error=OAuthSignin, set KEYCLOAK_HOST_ALIAS_IP by hand"
      fi
    else
      alias_ip=""
    fi
  fi
  if [[ -n "$alias_ip" ]]; then
    args+=(--set "global.keycloakHostAliasIp=$alias_ip")
  fi

  if [[ "$SMALL_NODE" == auto ]]; then
    # Allocatable, not capacity: what is actually schedulable is what the
    # requests have to fit inside. Smallest node decides, since the stack has
    # to land somewhere.
    local smallest_kb
    smallest_kb="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.memory}{"\n"}{end}' 2>/dev/null \
      | sed 's/Ki$//' | sort -n | head -1)"
    if [[ -n "$smallest_kb" ]]; then
      local gb=$(( smallest_kb / 1024 / 1024 ))
      if (( gb < SMALL_NODE_THRESHOLD_GB )); then SMALL_NODE=true; else SMALL_NODE=false; fi
      info "smallest node has ${gb}Gi allocatable -> SMALL_NODE=$SMALL_NODE (threshold ${SMALL_NODE_THRESHOLD_GB}Gi)"
    else
      SMALL_NODE=true
      warn "could not read node allocatable memory -- assuming a small node"
    fi
  fi

  if [[ "$SMALL_NODE" == true ]]; then
    args+=(--set loki.chunksCache.allocatedMemory=512
           --set loki.resultsCache.allocatedMemory=256
           --set serviceDefaults.resources.requests.memory=256Mi)
    info "small-node sizing: loki caches 768Mi total, service requests 256Mi"
  fi

  if [[ "$DRY_RUN" == 1 ]]; then
    # client-side only: step 4b did not really apply the cert-manager CRDs on a
    # dry pass, so a server-side render would fail with "no matches for kind
    # Certificate" for reasons that say nothing about the values.
    info "DRY RUN -- rendering instead of installing"
    helm install "${args[@]}" --dry-run=client >/dev/null
    printf '   helm install %s\n' "${args[*]}" \
      | sed -E 's/(airgapRegistryPassword=)[^ ]*/\1*****/'
    return
  fi

  # Deliberately NO --wait: helm applies everything and returns, then the
  # cluster pulls several GB of images on its own -- routinely longer than any
  # sane --wait timeout on a first install. wait_for_pods below does the
  # waiting, and can report WHAT is stuck.
  #
  # The post-install/post-upgrade seed hook is the one thing helm blocks on
  # regardless of --wait, and a slow first boot can outlive even the
  # ${POD_TIMEOUT_SECS}s budget. When that happens every resource is applied
  # and the seed Job is still running in the cluster -- a slow install, not a
  # failed one. Catch exactly that error and hand the waiting to
  # wait_for_pods, which tracks the Job and fails loudly with the Job's own
  # log if the Job itself fails. Any other helm error still dies here.
  local helm_err rc=0
  helm_err="$(mktemp)"
  CLEANUP_FILES+=("$helm_err")

  if helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
    # A release none of whose revisions ever reached "deployed" (a first
    # install that died mid-flight) cannot be upgraded: helm refuses with
    # "has no deployed releases". The live resources all carry this release's
    # ownership metadata, so the non-destructive repair is to drop helm's
    # bookkeeping Secrets and install again -- helm adopts the resources in
    # place, re-runs the hooks and records a clean deployed revision.
    if helm history "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null \
         | grep -Eq '"status":[[:space:]]*"(deployed|superseded)"'; then
      info "release $RELEASE exists -- upgrading"
      info "the seed re-runs but keeps the existing passwords (delete the bdp-credentials secret first to force a rotation)"
      FRESH_INSTALL=false
      helm upgrade "${args[@]}" 2>"$helm_err" || rc=$?
    else
      warn "release $RELEASE exists but no revision of it ever deployed (a previous
   run died mid-install). helm cannot upgrade from that state, so its release
   records are dropped and the chart reinstalled over the live resources --
   helm adopts them in place; nothing is deleted from the cluster."
      run kubectl delete secret -n "$NAMESPACE" -l "owner=helm,name=$RELEASE" --ignore-not-found
      helm install "${args[@]}" 2>"$helm_err" || rc=$?
    fi
  else
    helm install "${args[@]}" 2>"$helm_err" || rc=$?
  fi

  # helm's stderr was captured for the check below -- replay it either way.
  if [[ -s "$helm_err" ]]; then cat "$helm_err" >&2; fi

  if (( rc != 0 )); then
    if grep -Eq 'post-(install|upgrade)' "$helm_err" && grep -q 'timed out' "$helm_err"; then
      warn "helm gave up waiting on the seed hook. The chart is fully applied and
   the seed Job is still in the cluster -- the workload wait below keeps
   watching it and reports the Job's own error if it fails. helm has recorded
   this revision as 'failed'; the next run of this script repairs that
   automatically."
    else
      die "helm failed -- see the error above"
    fi
  fi
}

# ── Step 4d: pull secret for catalogue tools ─────────────────────────
# The secret from step 4a lives in the platform namespace. Tools are installed
# into another one, and a pull secret does not cross namespaces. Two things
# carry it over on their own -- the bdp-tools-fixer CronJob, and service-manager
# at install time -- but both act AFTER this script has finished; creating it
# here means the namespace is ready the moment the UI is.
step4d_tool_pull_secrets() {
  log "Step 4d - registry pull secret for catalogue tools"

  local ns="$TOOLS_NAMESPACE" name owner
  if [[ "$DRY_RUN" != 1 ]] && ! kubectl get namespace "$ns" >/dev/null 2>&1; then
    warn "namespace $ns does not exist (the chart creates it) -- the pull secret for tools
   was not created; the bdp-tools-fixer job does it once the namespace is there"
    return 0
  fi

  for name in "$PULL_SECRET" $TOOL_PULL_SECRET_ALIASES; do
    if [[ "$name" != "$PULL_SECRET" ]]; then
      # A secret somebody else made under an alias is theirs: leave it alone.
      # (Same rule as the CronJob, which keeps the ones labelled below current.)
      owner="$(kubectl get secret "$name" -n "$ns" \
        -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || echo __absent__)"
      case "$owner" in
        __absent__|bdp-tools-fixer|bdp-service-manager) ;;
        *) info "secret $name in $ns is not ours -- left as it is"; continue ;;
      esac
    fi
    # Fail-soft: the platform is already installed at this point, and the
    # repair job creates the same secret within two minutes.
    if kubectl create secret docker-registry "$name" -n "$ns" \
         --docker-server="$REGISTRY" \
         --docker-username="$REGISTRY_USERNAME" \
         --docker-password="$REGISTRY_PASSWORD" \
         --dry-run=client -o yaml \
       | kubectl label --local -f - app.kubernetes.io/managed-by=bdp-tools-fixer -o yaml \
       | apply_stdin "secret/$name in $ns" >/dev/null; then
      info "secret $name -> $REGISTRY (namespace $ns)"
    else
      warn "could not create secret $name in $ns -- the bdp-tools-fixer job will retry"
    fi
  done

  # Tool pods that name no ServiceAccount of their own run as "default".
  if [[ "$DRY_RUN" == 1 ]]; then return 0; fi
  local have
  have="$(kubectl get serviceaccount default -n "$ns" -o jsonpath='{.imagePullSecrets[*].name}' 2>/dev/null || true)"
  if grep -qw -- "$PULL_SECRET" <<<"$have"; then
    return 0
  fi
  if [[ -z "$have" ]]; then
    kubectl patch serviceaccount default -n "$ns" --type=merge \
      -p "{\"imagePullSecrets\":[{\"name\":\"$PULL_SECRET\"}]}" >/dev/null 2>&1 \
      || warn "could not add $PULL_SECRET to serviceaccount default in $ns"
  else
    kubectl patch serviceaccount default -n "$ns" --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/imagePullSecrets/-\",\"value\":{\"name\":\"$PULL_SECRET\"}}]" >/dev/null 2>&1 \
      || warn "could not add $PULL_SECRET to serviceaccount default in $ns"
  fi
}

# ── Step 5e: is every node ready for catalogue tools? ────────────────
# The platform coming up proves the nodes ITS pods landed on. Tools are
# installed later, from the UI, onto any node -- and the three things that
# stopped them on a new platform were all per node and all invisible from
# here: a node that cannot pull from the registry, a node whose pods cannot
# reach Keycloak (logins into tool UIs then fail), and outbound hosts a
# firewall drops (images, Maven, PyPI). One short-lived pod per node tries
# them all and says which node and which host.
tool_network_probe() {
  local image nodes node pod i=0 scheme=https url hosts
  image="$(kubectl -n "$NAMESPACE" get cronjob bdp-tools-fixer \
    -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  if [[ -z "$image" ]]; then
    warn "no image to test with (cronjob/bdp-tools-fixer not found) -- skipping the per-node check"
    return 0
  fi
  nodes="$(cut -f1 <<<"$POD_SLOTS_USABLE" | head -20 || true)"
  [[ -n "$nodes" ]] || return 0

  if [[ "$TLS_MODE" == none ]]; then scheme=http; fi
  if [[ "$IP_MODE" == true ]]; then
    url="$scheme://$DOMAIN/auth/realms/bdp/.well-known/openid-configuration"
  else
    url="$scheme://$KEYCLOAK_HOST/realms/bdp/.well-known/openid-configuration"
  fi
  hosts="$REGISTRY $EGRESS_HOSTS"

  kubectl -n "$NAMESPACE" delete pods -l app.kubernetes.io/name=bdp-net-check \
    --ignore-not-found --wait=true >/dev/null 2>&1 </dev/null || true
  local -a pods=() pod_nodes=()
  while read -r node; do
    [[ -n "$node" ]] || continue
    pod="bdp-net-check-$i"; i=$(( i + 1 ))
    pods+=("$pod"); pod_nodes+=("$node")
    # nodeName pins the pod to this node. Default DNS settings on purpose:
    # that is what a catalogue tool gets.
    kubectl -n "$NAMESPACE" apply -f - >/dev/null 2>&1 <<EOF || true
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  labels: { app.kubernetes.io/name: bdp-net-check }
spec:
  nodeName: $node
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  imagePullSecrets: [{ name: $PULL_SECRET }]
  containers:
    - name: check
      image: $image
      command: ["/bin/sh", "-c"]
      args:
        - |
          probe() {
            curl -sk -m 10 -o /dev/null "\$1"; rc=\$?
            case "\$rc" in
              0|22) echo "OK \$2" ;;
              6)    echo "NODNS \$2" ;;
              *)    echo "BLOCKED \$2" ;;
            esac
          }
          probe "$url" keycloak
          for h in $hosts; do probe "https://\$h/" "\$h"; done
          echo DONE
EOF
  done <<<"$nodes"

  # Up to four minutes: a node that has never run the platform pulls the
  # image first.
  local deadline=$(( SECONDS + 240 )) waiting
  while (( SECONDS < deadline )); do
    waiting="$(kubectl -n "$NAMESPACE" get pods -l app.kubernetes.io/name=bdp-net-check \
        -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' 2>/dev/null \
      | grep -cvE '^(Succeeded|Failed)$' || true)"
    [[ "${waiting:-0}" == 0 ]] && break
    sleep 4
  done

  local out why bad=0 n
  local blocked_all=""
  for (( n = 0; n < ${#pods[@]}; n++ )); do
    pod="${pods[$n]}"; node="${pod_nodes[$n]}"
    out="$(kubectl -n "$NAMESPACE" logs "$pod" 2>/dev/null || true)"
    if ! grep -q '^DONE' <<<"$out"; then
      why="$(kubectl -n "$NAMESPACE" get pod "$pod" \
        -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}{" "}{.status.containerStatuses[0].state.waiting.message}{.status.reason}{" "}{.status.message}' 2>/dev/null || true)"
      bad=1
      if grep -qE 'ImagePull|ErrImage' <<<"$why"; then
        warn "node $node CANNOT PULL from $REGISTRY: $(tr -s ' ' <<<"$why" | cut -c1-300)
   Every tool whose pods land on this node will sit in ImagePullBackOff. Check the
   node's route and DNS to $REGISTRY, and any proxy or registry mirror configured
   for its container runtime."
      else
        warn "the test pod on node $node did not run (${why:-no reason reported}), so that node is unverified"
      fi
      continue
    fi
    if grep -q '^NODNS keycloak' <<<"$out"; then
      bad=1
      warn "pods on node $node cannot RESOLVE Keycloak ($url).
   Signing in to tool UIs (and tools that check tokens) will fail there. This is the
   nodes' DNS search domain or an internal resolver that does not know the name; see
   step 5b above."
    elif grep -q '^BLOCKED keycloak' <<<"$out"; then
      bad=1
      warn "pods on node $node resolve Keycloak but cannot REACH it ($url).
   Signing in to tool UIs will fail there. Usually the address is NAT'd and does not
   loop back into the cluster: set BDP_KEYCLOAK_HOST_ALIAS_IP to the ingress
   controller's ClusterIP, or BDP_INGRESS_IP to an address the nodes can open."
    fi
    if grep -qE "^(NODNS|BLOCKED) $REGISTRY\$" <<<"$out"; then
      bad=1
      warn "pods on node $node cannot reach the registry $REGISTRY -- tools that pull their
   charts or files from it at run time will fail on that node"
    fi
    while read -r why; do
      [[ -n "$why" && "$why" != keycloak && "$why" != "$REGISTRY" ]] || continue
      grep -qw -- "$why" <<<"$blocked_all" || blocked_all+=" $why"
    done < <(awk '$1 == "NODNS" || $1 == "BLOCKED" {print $2}' <<<"$out")
  done
  kubectl -n "$NAMESPACE" delete pods -l app.kubernetes.io/name=bdp-net-check \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true

  if [[ -n "$blocked_all" ]]; then
    warn "not reachable from pods on at least one node:$blocked_all
   Tools that download from these at install or first start will fail unless the
   firewall allows them or the artefacts are mirrored into $REGISTRY:
     registry-1.docker.io quay.io ghcr.io public.ecr.aws   container images
     repo1.maven.org                                       Spark/NiFi/Kafka Connect packages
     pypi.org files.pythonhosted.org                       Airflow/JupyterHub pip packages
     github.com                                            chart and plugin downloads
   (On a deliberately air-gapped site this list is expected; BDP_EGRESS_HOSTS=\"\" skips it.)"
  elif (( bad == 0 )); then
    info "every node can pull from $REGISTRY, reach Keycloak and reach the download hosts"
  fi
}

step5e_tool_readiness() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Step 5e - readiness for catalogue tools"

  local name missing=""
  for name in "$PULL_SECRET" $TOOL_PULL_SECRET_ALIASES; do
    kubectl get secret "$name" -n "$TOOLS_NAMESPACE" >/dev/null 2>&1 || missing+=" $name"
  done
  if [[ -n "$missing" ]]; then
    warn "missing in namespace $TOOLS_NAMESPACE:$missing
   Tool images from $REGISTRY will fail to pull until they exist. Re-run this script,
   or check the repair job: kubectl -n $NAMESPACE get cronjob bdp-tools-fixer"
  else
    info "registry pull secrets are in place in $TOOLS_NAMESPACE"
  fi

  # The repair job is what keeps that true afterwards. It runs every two
  # minutes, so by now it has run at least once -- unless it cannot.
  if kubectl get cronjob bdp-tools-fixer -n "$NAMESPACE" >/dev/null 2>&1; then
    local last
    last="$(kubectl get cronjob bdp-tools-fixer -n "$NAMESPACE" -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null || true)"
    if [[ -n "$last" ]]; then
      info "repair job bdp-tools-fixer last completed at $last"
    else
      warn "the repair job bdp-tools-fixer has not completed a run yet. If that is still so
   in a few minutes it cannot start (no free pod slot, image not pullable):
     kubectl -n $NAMESPACE get pods -l app.kubernetes.io/name=bdp-tools-fixer"
    fi
  fi

  count_pod_slots
  tool_network_probe

  if [[ "$IP_MODE" == true ]]; then
    info "IP mode: tool UIs are published on NodePorts 30000-32767 of $DOMAIN. That range must"
    info "be open from the users' network to the nodes (cloud security group / firewall)."
  fi
}

# ── Wait ─────────────────────────────────────────────────────────────
# ContainerCreating for a long while just means it is still downloading; only
# ImagePullBackOff and Pending are real failures, so those are named.
wait_for_pods() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Waiting for workloads (up to $((POD_TIMEOUT_SECS / 60)) minutes)"

  local deadline=$(( SECONDS + POD_TIMEOUT_SECS ))
  local broken_since=0

  while (( SECONDS < deadline )); do
    # Readiness is judged on Deployments/StatefulSets, not on the pod list.
    # helm returns before the controllers have created every pod, so an
    # almost-empty pod list momentarily satisfies "every pod is Running" and
    # the wait exits seconds after the install with nothing actually up.
    # Desired-vs-ready replica counts cannot be fooled that way.
    # custom-columns, never positional fields: kubectl's default table layout
    # is not stable across versions (v1.35 inserted a STATUS column into
    # `get job`, which turns a naive $2 into "Complete" and makes a finished
    # job look permanently unfinished). Asking for the fields by path pins it.
    local pending total
    pending="$(kubectl get deploy,statefulset -n "$NAMESPACE" --no-headers \
      -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,WANT:.spec.replicas 2>/dev/null \
      | awk '{ r = ($2 == "<none>" ? 0 : $2); w = ($3 == "<none>" ? 0 : $3); if (r != w) print $1 }' || true)"
    total="$(kubectl get deploy,statefulset -n "$NAMESPACE" --no-headers 2>/dev/null | wc -l | tr -d ' ')"

    # Jobs (the Keycloak realm seed) are not replica-shaped: done means the
    # requested number of completions succeeded. completions defaults to 1 when
    # unset, and succeeded is absent until the first pod finishes.
    #
    # Jobs spawned by a CronJob (bdp-tools-fixer, every 2 minutes) are skipped
    # here and in the failed-job check below. They are routine maintenance,
    # not part of the install, and the CronJob keeps its last FAILED run
    # (failedJobsHistoryLimit). Counting that run kept this wait open forever,
    # and on MTN the failed-job check aborted a healthy install because of it.
    # The next scheduled run retries by itself.
    local jobs_pending
    jobs_pending="$(kubectl get job -n "$NAMESPACE" --no-headers \
      -o custom-columns='NAME:.metadata.name,OK:.status.succeeded,WANT:.spec.completions,OWNER:.metadata.ownerReferences[0].kind' 2>/dev/null \
      | awk '$4 == "CronJob" { next } { s = ($2 == "<none>" ? 0 : $2); w = ($3 == "<none>" ? 1 : $3); if (s < w) print $1 }' || true)"

    if [[ -z "$pending" && -z "$jobs_pending" && "$total" -gt 0 ]]; then
      info "all $total workloads ready"
      return 0
    fi

    # A pod that cannot pull its image will never recover on its own, but one
    # CrashLoopBackOff sighting means little -- services legitimately restart
    # a couple of times while they wait for PostgreSQL to accept connections.
    # So a fault has to PERSIST before it is treated as terminal.
    local broken
    broken="$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null \
      | grep -E 'ImagePullBackOff|ErrImagePull|CrashLoopBackOff|InvalidImageName' || true)"

    # A Job that exhausted its backoff limit is terminal RIGHT NOW -- the loop
    # would otherwise burn the whole deadline on it in silence. This is also
    # the only reliable moment to read its logs: the pod janitor sweeps dead
    # pods later, and on one live cluster that erased the seed failure's only
    # evidence.
    local failed_jobs
    failed_jobs="$(kubectl get job -n "$NAMESPACE" \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Failed")].status}{"\t"}{.metadata.ownerReferences[0].kind}{"\n"}{end}' 2>/dev/null \
      | awk -F'\t' '$2 ~ /True/ && $3 != "CronJob" { print $1 }' || true)"
    if [[ -n "$failed_jobs" ]]; then
      printf '\n'
      local j
      for j in $failed_jobs; do
        warn "job $j failed -- its last log lines:"
        kubectl logs -n "$NAMESPACE" "job/$j" --tail=25 || true
      done
      die "a Job failed permanently (backoff limit exceeded) -- the log above is the
       real error. Once the cause is fixed, re-run the seed without a full
       reinstall:
         helm get hooks $RELEASE -n $NAMESPACE \\
           | awk 'BEGIN{RS=\"---\"} /name: bdp-seed/{printf \"---%s\", \$0}' \\
           | kubectl apply -n $NAMESPACE -f -"
    fi

    if [[ -n "$broken" ]]; then
      if (( broken_since == 0 )); then
        broken_since=$SECONDS
      elif (( SECONDS - broken_since > FAULT_GRACE_SECS )); then
        printf '\n'
        printf '%s\n' "$broken" >&2
        die "pods have been failing for over $FAULT_GRACE_SECS seconds. ImagePullBackOff here
       usually means the registry credentials are wrong (401) or the nodes cannot
       reach $REGISTRY; a persistent CrashLoopBackOff needs
       'kubectl logs -n $NAMESPACE <pod> --previous'.
       See TROUBLESHOOTING in docs/SETUP-EXISTING-KUBERNETES.txt."
      fi
    else
      broken_since=0
    fi

    local n
    n="$(printf '%s\n' "$pending" "$jobs_pending" | grep -cv '^$' || true)"
    printf '\r   %s workload(s) not ready yet (%ss elapsed)...   ' \
      "${n:-0}" "$(( SECONDS ))"
    sleep 15
  done

  printf '\n'
  kubectl get deploy,statefulset -n "$NAMESPACE" 2>&1 \
    | awk 'NR==1 { print; next } { split($2, a, "/"); if (a[1] != a[2]) print }' >&2
  kubectl get pods -n "$NAMESPACE" 2>&1 | awk 'NR==1 || ($3 != "Running" && $3 != "Completed")' >&2
  die "timed out after $POD_TIMEOUT_SECS seconds. Pending pods on a small node mean the
       node is out of CPU/memory requests -- see SMALL_NODE in the config block."
}

# ── Step 5: certificate ──────────────────────────────────────────────
step5_certificate() {
  [[ "$TLS_MODE" == acme ]] || return 0
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Step 5 - TLS certificate"

  # templates/certificate.yaml names the resource {{ .Release.Name }}-tls and
  # only its secretName comes from global.tlsSecretName. The two match at the
  # defaults (release bdp -> bdp-tls) but diverge the moment either is changed,
  # so the resource name has to be derived from the release, not the secret.
  local cert="$RELEASE-tls"

  local deadline=$(( SECONDS + 600 ))
  while (( SECONDS < deadline )); do
    local ready
    ready="$(kubectl get certificate "$cert" -n "$NAMESPACE" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    if [[ "$ready" == True ]]; then
      info "certificate $cert issued into secret $TLS_SECRET -- HTTPS is live"
      return 0
    fi
    printf '\r   waiting for the ACME challenge...'
    sleep 15
  done

  printf '\n'
  # Not fatal: everything else works, and the usual cause (DNS, or solver pods
  # in ImagePullBackOff on older charts) is fixable after the fact.
  warn "certificate $cert is not Ready after 10 minutes. Almost always DNS --
   BOTH $DOMAIN and $KEYCLOAK_HOST must resolve publicly to $INGRESS_IP.
   Inspect with: kubectl get order,challenge -n $NAMESPACE
   If cm-acme-http-solver-* pods are in ImagePullBackOff, attach the pull secret:
     kubectl patch serviceaccount default -n $NAMESPACE \\
       -p '{\"imagePullSecrets\":[{\"name\":\"$PULL_SECRET\"}]}'
     kubectl delete pods -n $NAMESPACE -l acme.cert-manager.io/http01-solver=true"
}

# ── Step 5b: pod DNS ─────────────────────────────────────────────────
# Pods inherit the node's DHCP search domain, and some ISP/cloud resolvers
# answer <anything>.<that-domain> with NOERROR (empty) instead of NXDOMAIN.
# musl-based images (Alpine/Node -- the UI) treat that as final and never try
# the bare public name, so login bounces forever with error=OAuthSignin while
# the name resolves fine from the node. Catch it here, not in the browser.
# Adds a CoreDNS server block answering one search domain with NXDOMAIN.
coredns_block_domain() {
  local domain="$1" tmp
  # Blocking a domain the platform itself lives under would take it down.
  if [[ "$DOMAIN" == "$domain" || "$DOMAIN" == *".$domain" ]]; then
    warn "not blocking $domain in CoreDNS: $DOMAIN is part of it. Remove $domain from the
   'search' line of the nodes' /etc/resolv.conf instead, then restart the kubelet."
    return 1
  fi
  info "patching CoreDNS to answer $domain authoritatively with NXDOMAIN"
  tmp="$(mktemp)"
  kubectl -n kube-system get configmap coredns -o yaml > "$tmp" || { rm -f "$tmp"; return 1; }
  if grep -qF "$domain:53" "$tmp"; then
    info "CoreDNS already has a server block for $domain"
    rm -f "$tmp"
    return 0
  fi
  if ! grep -q '^    \.:53 {' "$tmp"; then
    warn "the CoreDNS configuration has an unexpected layout; not changing it"
    rm -f "$tmp"
    return 1
  fi
  sed -i "s|^    \\.:53 {|    $domain:53 {\\n        errors\\n        template ANY ANY {\\n            rcode NXDOMAIN\\n        }\\n    }\\n    .:53 {|" "$tmp"
  run kubectl apply -f "$tmp"
  rm -f "$tmp"
  run kubectl -n kube-system rollout restart deploy/coredns
  run kubectl -n kube-system rollout status deploy/coredns --timeout=120s
}

# Runs a throwaway pod with Kubernetes' DEFAULT DNS settings and prints:
#   BROKEN <name>   resolves as "<name>." but not as "<name>": a search domain
#                   gets in the way
#   WILDCARD        a name that cannot exist resolves through a search domain
#   SEARCH <domain> each search domain that came from the node
#   DONE            the test ran
tool_dns_probe() {
  local image="$1" pod="bdp-dns-check" phase="" i
  kubectl -n "$NAMESPACE" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" apply -f - >/dev/null 2>&1 <<EOF || return 0
apiVersion: v1
kind: Pod
metadata: { name: $pod }
spec:
  restartPolicy: Never
  imagePullSecrets: [{ name: $PULL_SECRET }]
  containers:
    - name: check
      image: $image
      command: ["/bin/sh", "-c"]
      args:
        - |
          ok() { getent hosts "\$1" >/dev/null 2>&1; }
          for n in $KEYCLOAK_HOST repo1.maven.org; do
            if ok "\$n." && ! ok "\$n"; then echo "BROKEN \$n"; fi
          done
          if ok bdp-check.invalid && ! ok bdp-check.invalid.; then echo WILDCARD; fi
          awk '/^search/ {
            for (i = 2; i <= NF; i++) if (\$i ~ /^svc[.]/) base = substr(\$i, 5)
            for (i = 2; i <= NF; i++)
              if (\$i != base && substr(\$i, length(\$i) - length(base)) != "." base) print "SEARCH " \$i
          }' /etc/resolv.conf
          echo DONE
EOF
  for (( i = 0; i < 60; i++ )); do
    phase="$(kubectl -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    sleep 2
  done
  kubectl -n "$NAMESPACE" logs "$pod" 2>/dev/null || true
  kubectl -n "$NAMESPACE" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# The platform's own pods carry a DNS setting that hides a bad search domain;
# tools installed later from the catalogue do not. On MTN (2026-12-22) the UI
# resolved everything while NiFi's downloads and tool logins failed, because the
# nodes' search domain got in the way of names that are not in it.
check_tool_pod_dns() {
  local image out domain changed=0
  image="$(kubectl -n "$NAMESPACE" get cronjob bdp-tools-fixer \
    -o jsonpath='{.spec.jobTemplate.spec.template.spec.initContainers[0].image}' 2>/dev/null || true)"
  if [[ -z "$image" ]]; then
    warn "no image to test DNS with (cronjob/bdp-tools-fixer not found) -- skipping the tool DNS check"
    return 0
  fi
  info "checking DNS the way catalogue tools will see it"
  out="$(tool_dns_probe "$image")"
  if ! grep -q '^DONE' <<<"$out"; then
    warn "the DNS test pod did not finish, so DNS for catalogue tools is unverified"
    return 0
  fi
  if ! grep -qE '^(BROKEN|WILDCARD)' <<<"$out"; then
    info "catalogue tools resolve names correctly"
    return 0
  fi
  while read -r domain; do
    [[ -n "$domain" ]] || continue
    if coredns_block_domain "$domain"; then changed=1; fi
  done < <(awk '$1 == "SEARCH" {print $2}' <<<"$out")
  if (( changed )); then
    sleep 15
    out="$(tool_dns_probe "$image")"
    if grep -q '^DONE' <<<"$out" && ! grep -qE '^(BROKEN|WILDCARD)' <<<"$out"; then
      info "catalogue tools now resolve names correctly"
      return 0
    fi
  fi
  warn "catalogue tools cannot resolve names correctly:
$(sed 's/^/     /' <<<"$out")
   Remove the search domain above from /etc/resolv.conf on every node and restart the
   kubelet, or installs that download files and tool logins will fail."
}

step5b_pod_dns() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Step 5b - pod DNS"

  if ! kubectl get deploy/bdp-ui -n "$NAMESPACE" >/dev/null 2>&1; then
    warn "deploy/bdp-ui not found -- skipping the pod DNS check"
    return
  fi

  # IP MODE: there is no name to resolve, so the DNS check below is meaningless.
  # The equivalent risk is REACHABILITY. NextAuth performs its token exchange
  # server-side, from inside this pod, against the same address the browser
  # uses -- so the pod must be able to open http://<ip>/auth itself. That
  # normally works, because the address is bound on a node and the ingress
  # listens there; it does NOT work when <ip> is a NAT'd address that lives
  # nowhere in the cluster, and the hostAliases trick used in domain mode cannot
  # help (it rewrites names, and there is no name). Catch it here rather than at
  # the login screen, where it appears only as error=OAuthSignin.
  if [[ "$IP_MODE" == true ]]; then
    local scheme=https probe
    [[ "$TLS_MODE" == none ]] && scheme=http
    probe="$scheme://$DOMAIN/auth/realms/bdp/.well-known/openid-configuration"
    info "IP mode: checking the UI pod can reach $probe"

    # Whichever client the image ships. A distroless UI image has neither, in
    # which case the probe is inconclusive rather than failed.
    if kubectl exec -n "$NAMESPACE" deploy/bdp-ui -- \
         sh -c "wget -q -T 10 -O- '$probe' || curl -sfk --max-time 10 '$probe'" >/dev/null 2>&1; then
      info "pods can reach Keycloak at $DOMAIN/auth"
    elif ! kubectl exec -n "$NAMESPACE" deploy/bdp-ui -- \
           sh -c 'command -v wget >/dev/null || command -v curl >/dev/null' >/dev/null 2>&1; then
      warn "the UI image has neither wget nor curl, so pod-to-ingress reachability
   could not be verified. If login fails with error=OAuthSignin, this is the
   first thing to check:
     kubectl exec -n $NAMESPACE deploy/bdp-ui -- wget -O- $probe"
    else
      warn "the UI pod CANNOT reach $probe.
   Login will fail with error=OAuthSignin: NextAuth exchanges the token
   server-side, from inside that pod, against this exact URL.
   $DOMAIN must be reachable FROM the pod network, not just from your desk.
   Usually this means the address is NAT'd and does not exist on any node --
   re-run with BDP_DOMAIN set to an address the nodes themselves carry."
    fi
    check_tool_pod_dns
    return
  fi

  if kubectl exec -n "$NAMESPACE" deploy/bdp-ui -- getent hosts "$KEYCLOAK_HOST" >/dev/null 2>&1; then
    info "pods resolve $KEYCLOAK_HOST"
    check_tool_pod_dns
    return
  fi

  info "pods cannot resolve $KEYCLOAK_HOST -- looking for the offending search domain"
  # `|| true`: a bare assignment here would abort the whole script under
  # `set -e -o pipefail` if the exec fails (a restarting pod, or an image with
  # no `cat`) -- in a function that is otherwise deliberately fail-soft.
  local search_domain
  search_domain="$(kubectl exec -n "$NAMESPACE" deploy/bdp-ui -- cat /etc/resolv.conf 2>/dev/null \
    | awk '/^search/ { for (i = 2; i <= NF; i++) if ($i !~ /cluster\.local$/ && $i != "") { print $i; exit } }' || true)"

  if [[ -z "$search_domain" ]]; then
    warn "no non-cluster search domain found; the DNS failure is something else.
   Check egress from the pod network and the cluster's upstream resolvers."
    return
  fi

  coredns_block_domain "$search_domain" || return 0

  sleep 15
  if kubectl exec -n "$NAMESPACE" deploy/bdp-ui -- getent hosts "$KEYCLOAK_HOST" >/dev/null 2>&1; then
    info "pods now resolve $KEYCLOAK_HOST"
  else
    warn "pods still cannot resolve $KEYCLOAK_HOST. This edit lives in the coredns
   ConfigMap in kube-system, outside the bdp release -- verify it applied:
     kubectl -n kube-system get configmap coredns -o yaml"
  fi
  check_tool_pod_dns
}

# ── Step 5c: realm ───────────────────────────────────────────────────
# The seed job is what creates the Keycloak bdp realm, and it runs as a helm
# hook that a slow first boot can kill. Every workload can be green while the
# realm is missing -- the only symptom is the login page reloading forever
# with error=OAuthSignin. One request tells the truth, so ask before claiming
# success. (IP mode already fetches this exact URL in step 5b.)
step5c_realm() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  [[ "$IP_MODE" == true ]] && return 0
  log "Step 5c - Keycloak realm"

  command -v curl >/dev/null || { warn "curl not found -- skipping the realm check."; return 0; }

  local scheme=https
  [[ "$TLS_MODE" == none ]] && scheme=http
  local realm_url="$scheme://$KEYCLOAK_HOST/realms/bdp/.well-known/openid-configuration"
  local code
  code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 "$realm_url" 2>/dev/null || true)"

  case "$code" in
    200)
      info "realm bdp answers at $KEYCLOAK_HOST"
      ;;
    404)
      die "Keycloak is up but the bdp realm does not exist -- the seed job never
       completed, and login will loop with error=OAuthSignin. Re-run the seed
       (it regenerates the passwords and stores them in bdp-credentials):
         helm get hooks $RELEASE -n $NAMESPACE \\
           | awk 'BEGIN{RS=\"---\"} /name: bdp-seed/{printf \"---%s\", \$0}' \\
           | kubectl apply -n $NAMESPACE -f -
         kubectl logs -n $NAMESPACE -f -l app.kubernetes.io/name=bdp-seed"
      ;;
    *)
      warn "could not fetch $realm_url from this machine (HTTP ${code:-no response})
   -- inconclusive, not fatal. If login loops with error=OAuthSignin, that URL
   returning 404 means the seed job never created the realm."
      ;;
  esac
}

# ── Step 5d: Keycloak authorization + admin service account ─────────
# The chart's bdp-keycloak-authz hook Job imports bdp-client's authorization
# catalog and creates bdp-admin-svc. If it did not succeed, every /api call
# is 403 ("No service is up") and the Users/Roles pages 500 -- exactly the
# MTN install of 2026-11-25. Check it here rather than in the browser.
step5d_authz() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Step 5d - Keycloak authorization"

  local job ok
  job="$(kubectl get jobs -n "$NAMESPACE" -o name --sort-by=.metadata.creationTimestamp 2>/dev/null \
        | grep '/bdp-keycloak-authz-' | tail -1 || true)"
  job="${job#*/}"
  [[ -n "$job" ]] || job="bdp-keycloak-authz-<revision>"
  ok="$(kubectl get job "$job" -n "$NAMESPACE" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
  if [[ "$ok" == 1 ]]; then
    info "job $job succeeded: bdp-client authorization and bdp-admin-svc are in place"
  else
    warn "job $job has not succeeded (yet). Without it every /api call returns 403.
   Logs:    kubectl logs -n $NAMESPACE job/$job
   Re-run:  helm get hooks $RELEASE -n $NAMESPACE \\
              | awk 'BEGIN{RS=\"---\"} /name: bdp-keycloak-authz/{printf \"---%s\", \$0}' \\
              | kubectl apply -n $NAMESPACE -f -"
  fi
  info "data-tool repairs (pull secret, MinIO images/user, Iceberg warehouse) run every
   2 minutes from CronJob bdp-tools-fixer:  kubectl logs -n $NAMESPACE -l app.kubernetes.io/name=bdp-tools-fixer"
}

# ── Step 6: credentials ──────────────────────────────────────────────
# There is no default password: the post-install seed job generates random
# ones, sets them in Keycloak and stores them in bdp-credentials.
step6_credentials() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  log "Step 6 - sign-in credentials"

  if ! kubectl get secret bdp-credentials -n "$NAMESPACE" >/dev/null 2>&1; then
    warn "secret bdp-credentials is missing -- the seed job failed after resetting the
   Keycloak passwords, so the generated ones are lost. Find the cause:
     kubectl logs -n $NAMESPACE job/\$(kubectl get job -n $NAMESPACE -o name | grep seed | head -1 | cut -d/ -f2)
   then re-run the seed, which regenerates and stores fresh passwords:
     helm get hooks $RELEASE -n $NAMESPACE \\
       | awk 'BEGIN{RS=\"---\"} /name: bdp-seed/{printf \"---%s\", \$0}' \\
       | kubectl apply -n $NAMESPACE -f -
   (a plain 'helm upgrade --reuse-values' also re-runs it, but is refused with
   'has no deployed releases' when the install itself failed -- re-running this
   script repairs that state automatically)"
    return
  fi

  local scheme=https
  [[ "$TLS_MODE" == none ]] && scheme=http
  PLATFORM_URL="$scheme://$DOMAIN"

  # Kept in globals so step 6b can mail them without re-reading the secret.
  ADMIN_PASSWORD="$(kubectl get secret bdp-credentials -n "$NAMESPACE" -o jsonpath='{.data.admin-password}' | base64 -d)"
  ENGINEER_PASSWORD="$(kubectl get secret bdp-credentials -n "$NAMESPACE" -o jsonpath='{.data.engineer-password}' | base64 -d)"

  printf '\n'
  printf '   URL       %s\n' "$PLATFORM_URL"
  printf '   admin     %s\n' "$ADMIN_PASSWORD"
  printf '   engineer  %s\n' "$ENGINEER_PASSWORD"
  printf '\n'
  info "The Keycloak admin-console superuser is separate: user admin, password in"
  info "secret bdp-keycloak, key admin-password."
  info "These two passwords are kept across upgrades and re-runs of this script. To"
  info "rotate them, delete the bdp-credentials secret and run the script again."
}

# ── Step 6b: email the sign-in details ───────────────────────────────
# Entirely optional and ALWAYS fail-soft: the platform is already up and
# verified by the time this runs, so a mail problem must never turn a good
# install into a failed one. Every failure path here warns and returns 0.
step6b_notify() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  if [[ "$FRESH_INSTALL" != true ]]; then
    info "upgrade -- passwords unchanged, no mail sent"
    return 0
  fi
  if [[ -z "$NOTIFY_EMAILS" ]]; then
    info "no mail recipients configured -- skipping step 6b (set them with: $0 --configure-mail)"
    return 0
  fi
  log "Step 6b - emailing the sign-in details"

  # NOTIFY_EMAILS is a comma-separated list; build one --mail-rcpt per address.
  local -a rcpt_args=()
  local addr to_header=""
  local IFS=','
  for addr in $NOTIFY_EMAILS; do
    addr="${addr//[[:space:]]/}"
    [[ -n "$addr" ]] || continue
    rcpt_args+=(--mail-rcpt "$addr")
    to_header+="${to_header:+, }<$addr>"
  done
  unset IFS
  [[ ${#rcpt_args[@]} -gt 0 ]] || return 0

  if [[ -z "$MAIL_USER" || -z "$MAIL_PASSWORD" ]]; then
    warn "recipients are set but MAIL_USER/MAIL_PASSWORD are not -- skipping the email."
    return 0
  fi
  if [[ -z "${ADMIN_PASSWORD:-}" ]]; then
    warn "no credentials to send (bdp-credentials was missing) -- skipping the email."
    return 0
  fi
  command -v curl >/dev/null || { warn "curl not found -- skipping the email."; return 0; }

  # umask BEFORE mktemp: the config file holds the relay password, and passing
  # it via --user would expose it in the node's process list to every user.
  umask 077
  local cfg msg
  cfg="$(mktemp)" || { warn "mktemp failed -- skipping the email."; return 0; }
  msg="$(mktemp)" || { rm -f "$cfg"; warn "mktemp failed -- skipping the email."; return 0; }

  printf 'user = "%s:%s"\n' "$MAIL_USER" "$MAIL_PASSWORD" > "$cfg"

  local body
  if [[ "$NOTIFY_INCLUDE_PASSWORDS" == true ]]; then
    body="Sign in at $PLATFORM_URL

  admin     $ADMIN_PASSWORD
  engineer  $ENGINEER_PASSWORD

Change both passwords after your first sign-in. They stay valid across
platform upgrades."
  else
    body="Your BDP platform is ready at $PLATFORM_URL

The sign-in passwords were generated during installation and stored in the
cluster. An operator with cluster access can read them with:

  kubectl get secret bdp-credentials -n $NAMESPACE -o jsonpath='{.data.admin-password}' | base64 -d"
  fi

  cat > "$msg" <<EOM
From: BDP Platform <$MAIL_FROM>
To: $to_header
Subject: Your BDP platform is ready - $DOMAIN
Date: $(date -R)
Message-ID: <bdp-install-$(date +%s)@${DOMAIN}>
Content-Type: text/plain; charset=utf-8

$body

--
Installed $(date -u '+%Y-%m-%d %H:%M UTC') on $(hostname).
EOM

  if curl -sS -K "$cfg" --url "smtp://$MAIL_HOST:$MAIL_PORT" --ssl-reqd \
       --mail-from "$MAIL_FROM" "${rcpt_args[@]}" \
       --upload-file "$msg" --max-time 60 >/dev/null 2>&1; then
    info "sent to $NOTIFY_EMAILS via $MAIL_HOST"
    # A bare `[[ ]] && info` here would return 1 when false, and under set -e
    # that aborts the function before the relay password is shredded below.
    if [[ "$NOTIFY_INCLUDE_PASSWORDS" == true ]]; then
      info "the message contains live passwords -- it is as sensitive as the secret"
    fi
  else
    warn "could not send to $NOTIFY_EMAILS via $MAIL_HOST:$MAIL_PORT.
   The install itself is fine -- the credentials are above and in the
   bdp-credentials secret. Re-check MAIL_USER/MAIL_PASSWORD and that the
   node can reach the relay on port $MAIL_PORT."
  fi

  # The relay password must not outlive the send.
  shred -u "$cfg" 2>/dev/null || rm -f "$cfg"
  rm -f "$msg"
  return 0
}

# ── Done ─────────────────────────────────────────────────────────────
next_steps() {
  [[ "$DRY_RUN" == 1 ]] && { log "Dry run complete -- nothing was installed"; return; }
  log "Setup complete"

  if [[ -n "$LICENSE_FILE" && "$BILLING_MODE" == byol ]]; then
    cat <<EOF
   LICENSE: loaded from $LICENSE_FILE (secret $LICENSE_SECRET). Check it under
   Dashboard -> License; if it is not shown as active, upload the file there.
EOF
  else
    cat <<EOF
   ACTIVATE THE LICENSE (step 7). Dashboard -> License -> Activate
   License: upload or paste your signed license.key, click Activate.
   Until then billing.mode=$BILLING_MODE blocks provisioning of data tools.
   (Next time: BDP_LICENSE_FILE=/path/to/license.key does this during the install.)
EOF
  fi

  if [[ "$IP_MODE" == true ]]; then
    cat <<EOF

   TOOL UIs ARE ON NODEPORTS. Because there is no DNS, each tool you install
   is published as http://$DOMAIN:<nodeport> rather than a subdomain; the
   Dashboard shows the exact port per tool. Those ports must be open on the
   node for anyone who needs to reach them, and they are plain HTTP.
EOF
  else
    cat <<EOF

   TLS FOR PROVISIONED TOOL UIs. With TLS_MODE=acme each tool ingress
   (spark.$DOMAIN, ranger.$DOMAIN, ...) gets its own Let's Encrypt
   certificate automatically (issuer $RELEASE-tools-acme in the tools
   namespace) -- the wildcard DNS record *.$DOMAIN must point at the
   ingress. With TLS_MODE=existing set BDP_TOOLS_TLS_SECRET to a wildcard
   secret in the tools namespace. Check: kubectl get certificate -n bdp-services
EOF
  fi

  cat <<EOF

   Health check:  kubectl get pods -n $NAMESPACE
   Troubleshooting: docs/SETUP-EXISTING-KUBERNETES.txt
EOF
}

# ── --configure-mail: interactive setup of who gets install mail ─────
# Writes MAIL_CONFIG_FILE (mode 600) and exits; installs never prompt.
# Current values (file or env) are offered as defaults, so re-running it
# edits the existing configuration rather than starting over.
configure_mail() {
  echo "BDP install-mail setup -- writes $MAIL_CONFIG_FILE"
  echo "Recipients get the sign-in mail once, when a fresh install completes."
  echo "Upgrades keep the existing passwords and send nothing."
  echo

  [[ -t 0 ]] || die "--configure-mail is interactive; run it from a terminal"

  local in_rcpt in_host in_port in_user in_pass in_from in_incl
  printf 'Recipients, comma-separated, "none" to disable [%s]: ' "${NOTIFY_EMAILS:-none}"
  read -r in_rcpt
  if [[ -z "$in_rcpt" ]]; then
    in_rcpt="$NOTIFY_EMAILS"          # Enter keeps the current list
  elif [[ "$in_rcpt" == none ]]; then
    in_rcpt=""                        # "none" turns install mail off
  fi
  printf 'SMTP relay host [%s]: ' "$MAIL_HOST";            read -r in_host
  printf 'SMTP relay port [%s]: ' "$MAIL_PORT";            read -r in_port
  printf 'SMTP relay user [%s]: ' "${MAIL_USER:-unset}";   read -r in_user
  printf 'SMTP relay password [kept if empty]: ';          read -rs in_pass; echo
  printf 'From address [%s]: ' "$MAIL_FROM";               read -r in_from
  printf 'Include passwords in the mail, true/false [%s]: ' "$NOTIFY_INCLUDE_PASSWORDS"
  read -r in_incl

  NOTIFY_EMAILS="${in_rcpt}"
  MAIL_HOST="${in_host:-$MAIL_HOST}"
  MAIL_PORT="${in_port:-$MAIL_PORT}"
  MAIL_USER="${in_user:-$MAIL_USER}"
  MAIL_PASSWORD="${in_pass:-$MAIL_PASSWORD}"
  MAIL_FROM="${in_from:-$MAIL_FROM}"
  NOTIFY_INCLUDE_PASSWORDS="${in_incl:-$NOTIFY_INCLUDE_PASSWORDS}"

  # %q keeps the file sourcable whatever characters the password holds.
  umask 077
  {
    echo "# BDP install-mail settings -- read by setup-existing-k8s.sh on every run."
    echo "# Change with: ./setup-existing-k8s.sh --configure-mail"
    printf '%s=%q\n' \
      NOTIFY_EMAILS            "$NOTIFY_EMAILS" \
      MAIL_HOST                "$MAIL_HOST" \
      MAIL_PORT                "$MAIL_PORT" \
      MAIL_USER                "$MAIL_USER" \
      MAIL_PASSWORD            "$MAIL_PASSWORD" \
      MAIL_FROM                "$MAIL_FROM" \
      NOTIFY_INCLUDE_PASSWORDS "$NOTIFY_INCLUDE_PASSWORDS"
  } > "$MAIL_CONFIG_FILE"
  chmod 600 "$MAIL_CONFIG_FILE"

  echo
  echo "Saved $MAIL_CONFIG_FILE"
  echo "Recipients: ${NOTIFY_EMAILS:-<none -- install mail is off on this node>}"
}

main() {
  bootstrap_node
  preflight
  step0_untaint
  check_pod_slots
  step1_storage
  check_disk
  step2_ingress
  step3_dns
  step4a_registry
  step4a_license
  step4b_crds
  step4b_kserve_crds
  step4c_install
  step4d_tool_pull_secrets
  wait_for_pods
  step5_certificate
  step5b_pod_dns
  step5c_realm
  step5d_authz
  step5e_tool_readiness
  step6_credentials
  step6b_notify
  next_steps
}

case "${1:-}" in
  --configure-mail) configure_mail ;;
  "")               main ;;
  *) die "unknown argument: $1 (the only option is --configure-mail)" ;;
esac
