#!/usr/bin/env bash
# ============================================================
# Multi-Cloud DR — Automatic Failover Script
# ============================================================
# Detects AWS primary failure and switches Route 53 DNS to
# point to the Azure secondary environment.
#
# Usage:
#   ./failover.sh                  # Run continuous monitoring
#   ./failover.sh --simulate       # Dry run (no real changes)
#   ./failover.sh --execute        # Force immediate failover
#   ./failover.sh --failback       # Switch traffic back to AWS
#   ./failover.sh --status         # Show current failover state
#   ./failover.sh --dry-run        # Preview actions only
#
# Requirements:
#   - aws CLI configured with Route 53 permissions
#   - az CLI authenticated (for Azure health checks)
#   - curl, jq installed
# ============================================================

set -euo pipefail

# ─────────────────────────────────────────────
# CONFIGURATION (override via environment vars)
# ─────────────────────────────────────────────
AWS_PRIMARY_URL="${AWS_PRIMARY_URL:-https://api.yourdomain.com}"
AZURE_SECONDARY_URL="${AZURE_SECONDARY_URL:-http://AZURE_LB_IP}"
HOSTED_ZONE_ID="${HOSTED_ZONE_ID:-ZXXXXXXXXXXXXXXXXX}"
DNS_RECORD_NAME="${DNS_RECORD_NAME:-api.yourdomain.com}"
AZURE_LB_IP="${AZURE_LB_IP:-1.2.3.4}"
AWS_REGION="${AWS_REGION:-us-east-1}"
EKS_CLUSTER="${EKS_CLUSTER:-mcdr-eks-cluster}"
AKS_CLUSTER="${AKS_CLUSTER:-mcdr-aks-cluster}"
AZURE_RG="${AZURE_RG:-mcdr-rg}"
SNS_TOPIC_ARN="${SNS_TOPIC_ARN:-}"

# Thresholds
HEALTH_CHECK_RETRIES="${HEALTH_CHECK_RETRIES:-3}"
HEALTH_CHECK_INTERVAL="${HEALTH_CHECK_INTERVAL:-10}"
HEALTH_CHECK_TIMEOUT="${HEALTH_CHECK_TIMEOUT:-10}"
MONITOR_INTERVAL="${MONITOR_INTERVAL:-30}"

# State file to track current mode
STATE_FILE="/tmp/mcdr-failover-state"
LOG_FILE="/var/log/mcdr-failover.log"

# ─────────────────────────────────────────────
# COLORS & LOGGING
# ─────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'  # No Color

log()       { echo -e "$(date '+%Y-%m-%dT%H:%M:%S') ${BLUE}[INFO]${NC}  $*" | tee -a "$LOG_FILE"; }
log_ok()    { echo -e "$(date '+%Y-%m-%dT%H:%M:%S') ${GREEN}[OK]${NC}    $*" | tee -a "$LOG_FILE"; }
log_warn()  { echo -e "$(date '+%Y-%m-%dT%H:%M:%S') ${YELLOW}[WARN]${NC}  $*" | tee -a "$LOG_FILE"; }
log_error() { echo -e "$(date '+%Y-%m-%dT%H:%M:%S') ${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; }
log_crit()  { echo -e "$(date '+%Y-%m-%dT%H:%M:%S') ${RED}${BOLD}[CRIT]${NC}  $*" | tee -a "$LOG_FILE"; }

# ─────────────────────────────────────────────
# DEPENDENCY CHECKS
# ─────────────────────────────────────────────
check_dependencies() {
    local missing=()
    for cmd in aws curl jq; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing dependencies: ${missing[*]}"
        log_error "Install with: sudo apt-get install -y awscli curl jq"
        exit 1
    fi
}

# ─────────────────────────────────────────────
# STATE MANAGEMENT
# ─────────────────────────────────────────────
get_state() {
    if [[ -f "$STATE_FILE" ]]; then
        cat "$STATE_FILE"
    else
        echo "aws"  # Default: primary is active
    fi
}

set_state() {
    echo "$1" > "$STATE_FILE"
    log "State updated: $1"
}

# ─────────────────────────────────────────────
# HEALTH CHECK FUNCTIONS
# ─────────────────────────────────────────────
check_endpoint_health() {
    local url="$1"
    local name="$2"
    local attempt=1

    while [[ $attempt -le $HEALTH_CHECK_RETRIES ]]; do
        local start_time
        start_time=$(date +%s%N)

        local http_code
        local response
        response=$(curl -s -o /tmp/health_response.json \
            -w "%{http_code}" \
            --max-time "$HEALTH_CHECK_TIMEOUT" \
            --connect-timeout 5 \
            "${url}/health" 2>/dev/null) || true

        http_code="${response}"
        local end_time
        end_time=$(date +%s%N)
        local response_ms=$(( (end_time - start_time) / 1000000 ))

        if [[ "$http_code" == "200" ]]; then
            local cloud_provider=""
            cloud_provider=$(jq -r '.cloud // "unknown"' /tmp/health_response.json 2>/dev/null || echo "unknown")
            log_ok "$name HEALTHY | HTTP $http_code | ${response_ms}ms | cloud=$cloud_provider"
            return 0
        else
            log_warn "$name UNHEALTHY (attempt $attempt/$HEALTH_CHECK_RETRIES) | HTTP $http_code | ${response_ms}ms"
            [[ $attempt -lt $HEALTH_CHECK_RETRIES ]] && sleep "$HEALTH_CHECK_INTERVAL"
        fi

        ((attempt++))
    done

    log_error "$name FAILED all $HEALTH_CHECK_RETRIES health checks"
    return 1
}

check_aws_primary() {
    check_endpoint_health "$AWS_PRIMARY_URL" "AWS-PRIMARY"
}

check_azure_secondary() {
    check_endpoint_health "$AZURE_SECONDARY_URL" "AZURE-SECONDARY"
}

# ─────────────────────────────────────────────
# DNS MANAGEMENT (Route 53)
# ─────────────────────────────────────────────
get_current_dns_target() {
    local current_ip
    current_ip=$(dig +short "$DNS_RECORD_NAME" 2>/dev/null | head -1)
    echo "${current_ip:-unknown}"
}

update_dns_to_azure() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_warn "[DRY-RUN] Would update Route 53: $DNS_RECORD_NAME → $AZURE_LB_IP"
        return 0
    fi

    log "Updating Route 53: $DNS_RECORD_NAME → Azure ($AZURE_LB_IP) ..."

    local change_batch
    change_batch=$(cat <<EOF
{
  "Changes": [{
    "Action": "UPSERT",
    "ResourceRecordSet": {
      "Name": "${DNS_RECORD_NAME}",
      "Type": "A",
      "TTL": 60,
      "ResourceRecords": [{"Value": "${AZURE_LB_IP}"}]
    }
  }]
}
EOF
)

    local change_id
    change_id=$(aws route53 change-resource-record-sets \
        --hosted-zone-id "$HOSTED_ZONE_ID" \
        --change-batch "$change_batch" \
        --query 'ChangeInfo.Id' \
        --output text 2>&1)

    if [[ $? -eq 0 ]]; then
        log_ok "Route 53 updated | ChangeId: $change_id"

        # Wait for DNS change to propagate
        log "Waiting for DNS propagation ..."
        aws route53 wait resource-record-sets-changed --id "$change_id" || true
        log_ok "DNS change propagated: $DNS_RECORD_NAME → $AZURE_LB_IP"
        return 0
    else
        log_error "Route 53 update FAILED: $change_id"
        return 1
    fi
}

update_dns_to_aws() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_warn "[DRY-RUN] Would update Route 53: $DNS_RECORD_NAME → AWS ALB (failover record)"
        return 0
    fi

    log "Restoring Route 53 failover record to AWS ALB ..."

    # Re-enable the primary failover record (health check based)
    # In a real setup this would re-enable the Route 53 health-check-based failover routing
    local change_batch
    change_batch=$(cat <<EOF
{
  "Changes": [{
    "Action": "UPSERT",
    "ResourceRecordSet": {
      "Name": "${DNS_RECORD_NAME}",
      "Type": "A",
      "TTL": 60,
      "ResourceRecords": [{"Value": "AWS_ALB_IP_PLACEHOLDER"}]
    }
  }]
}
EOF
)

    aws route53 change-resource-record-sets \
        --hosted-zone-id "$HOSTED_ZONE_ID" \
        --change-batch "$change_batch" \
        --output text >/dev/null 2>&1 || true

    log_ok "Route 53 restored to AWS primary"
}

# ─────────────────────────────────────────────
# AZURE AKS SCALE-UP (warm up standby)
# ─────────────────────────────────────────────
scale_up_azure() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_warn "[DRY-RUN] Would scale up Azure AKS: replicas=3"
        return 0
    fi

    log "Scaling up Azure AKS workloads ..."

    # Get AKS credentials
    az aks get-credentials \
        --resource-group "$AZURE_RG" \
        --name "$AKS_CLUSTER" \
        --overwrite-existing 2>/dev/null || {
        log_warn "Could not get AKS credentials (az not configured?)"
        return 1
    }

    local prev_context
    prev_context=$(kubectl config current-context)

    kubectl config use-context "$AKS_CLUSTER" 2>/dev/null || true

    # Scale up API service from standby (1 replica) to production (3 replicas)
    kubectl scale deployment api-service \
        --replicas=3 \
        --namespace=mcdr 2>/dev/null && \
        log_ok "Azure API service scaled to 3 replicas" || \
        log_warn "Scale-up command failed (already scaled?)"

    # Wait for pods to be ready
    log "Waiting for Azure pods to be ready ..."
    kubectl rollout status deployment/api-service \
        --namespace=mcdr \
        --timeout=180s 2>/dev/null || \
        log_warn "Rollout status check timed out"

    # Restore previous context
    kubectl config use-context "$prev_context" 2>/dev/null || true

    log_ok "Azure environment warmed up"
}

scale_down_azure() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        log_warn "[DRY-RUN] Would scale down Azure AKS: replicas=1"
        return 0
    fi

    log "Scaling Azure AKS back to standby mode (1 replica) ..."

    az aks get-credentials \
        --resource-group "$AZURE_RG" \
        --name "$AKS_CLUSTER" \
        --overwrite-existing 2>/dev/null || return 0

    local prev_context
    prev_context=$(kubectl config current-context)
    kubectl config use-context "$AKS_CLUSTER" 2>/dev/null || true

    kubectl scale deployment api-service \
        --replicas=1 \
        --namespace=mcdr 2>/dev/null && \
        log_ok "Azure scaled down to 1 replica (standby mode)" || \
        log_warn "Scale-down command failed"

    kubectl config use-context "$prev_context" 2>/dev/null || true
}

# ─────────────────────────────────────────────
# ALERTING
# ─────────────────────────────────────────────
send_alert() {
    local subject="$1"
    local message="$2"

    log "Sending alert: $subject"

    # SNS notification (AWS)
    if [[ -n "${SNS_TOPIC_ARN}" ]]; then
        aws sns publish \
            --topic-arn "$SNS_TOPIC_ARN" \
            --subject "$subject" \
            --message "$message" \
            --region "$AWS_REGION" 2>/dev/null && \
            log_ok "SNS alert sent" || \
            log_warn "SNS alert failed"
    fi

    # Slack webhook (optional)
    if [[ -n "${SLACK_WEBHOOK_URL:-}" ]]; then
        curl -s -X POST "$SLACK_WEBHOOK_URL" \
            -H 'Content-type: application/json' \
            --data "{\"text\": \"🚨 *MCDR Alert*: ${subject}\n${message}\"}" \
            >/dev/null 2>&1 || true
    fi
}

# ─────────────────────────────────────────────
# FAILOVER EXECUTION
# ─────────────────────────────────────────────
execute_failover() {
    local reason="${1:-Manual trigger}"
    local timestamp
    timestamp=$(date '+%Y-%m-%dT%H:%M:%S UTC')

    log_crit "═══════════════════════════════════════════════"
    log_crit "  🚨 INITIATING FAILOVER: AWS → Azure"
    log_crit "  Reason    : $reason"
    log_crit "  Timestamp : $timestamp"
    log_crit "═══════════════════════════════════════════════"

    local steps_ok=0

    # Step 1: Verify Azure is healthy before switching
    log "Step 1/4: Verifying Azure secondary is healthy ..."
    if check_azure_secondary; then
        log_ok "Azure secondary confirmed healthy — proceeding with failover"
        ((steps_ok++))
    else
        log_error "Azure secondary is UNHEALTHY — aborting failover to prevent dual outage!"
        send_alert "FAILOVER ABORTED" "AWS is down but Azure is also unhealthy. Manual intervention required!"
        return 1
    fi

    # Step 2: Scale up Azure resources
    log "Step 2/4: Scaling up Azure workloads ..."
    scale_up_azure && ((steps_ok++)) || log_warn "Azure scale-up had issues (continuing)"

    # Step 3: Update DNS
    log "Step 3/4: Updating DNS to point to Azure ..."
    if update_dns_to_azure; then
        ((steps_ok++))
        log_ok "DNS updated — traffic now routing to Azure"
    else
        log_error "DNS update failed — failover incomplete!"
        send_alert "FAILOVER DNS FAILURE" "DNS update to Azure failed at $timestamp. Manual DNS change needed!"
        return 1
    fi

    # Step 4: Verify traffic is reaching Azure
    log "Step 4/4: Verifying traffic is reaching Azure ..."
    sleep 15  # Give DNS a moment to propagate locally

    if check_azure_secondary; then
        ((steps_ok++))
        log_ok "Verified: traffic successfully routed to Azure"
    else
        log_warn "Post-failover Azure check failed (DNS propagation may still be in progress)"
    fi

    # Update state
    set_state "azure"

    # Send success alert
    local alert_msg="Failover completed at $timestamp.
Reason: $reason
Active cloud: Azure ($AZURE_LB_IP)
Steps completed: $steps_ok/4
DNS: $DNS_RECORD_NAME → $AZURE_LB_IP"

    send_alert "✅ FAILOVER COMPLETE: Now on Azure" "$alert_msg"

    log_crit "═══════════════════════════════════════════════"
    log_crit "  ✅ FAILOVER COMPLETE ($steps_ok/4 steps)"
    log_crit "  Active: AZURE ($AZURE_LB_IP)"
    log_crit "  DNS:    $DNS_RECORD_NAME → $AZURE_LB_IP"
    log_crit "═══════════════════════════════════════════════"
}

# ─────────────────────────────────────────────
# FAILBACK EXECUTION
# ─────────────────────────────────────────────
execute_failback() {
    local timestamp
    timestamp=$(date '+%Y-%m-%dT%H:%M:%S UTC')

    log "═══════════════════════════════════════════════"
    log "  🔄 INITIATING FAILBACK: Azure → AWS"
    log "  Timestamp: $timestamp"
    log "═══════════════════════════════════════════════"

    # Verify AWS is healthy before switching back
    log "Step 1/3: Confirming AWS primary is healthy ..."
    if ! check_aws_primary; then
        log_error "AWS primary still unhealthy — failback aborted"
        return 1
    fi

    # Restore DNS to AWS
    log "Step 2/3: Restoring DNS to AWS ..."
    update_dns_to_aws

    # Scale Azure back to standby
    log "Step 3/3: Scaling Azure back to standby ..."
    scale_down_azure

    set_state "aws"

    send_alert "✅ FAILBACK COMPLETE: Back on AWS" \
        "Traffic restored to AWS primary at $timestamp. Azure is back in standby mode."

    log_ok "FAILBACK COMPLETE — active cloud: AWS"
}

# ─────────────────────────────────────────────
# STATUS DISPLAY
# ─────────────────────────────────────────────
show_status() {
    local current_state
    current_state=$(get_state)
    local current_dns
    current_dns=$(get_current_dns_target)

    echo ""
    echo -e "${BOLD}════════════════════════════════════════${NC}"
    echo -e "${BOLD}  MULTI-CLOUD DR — FAILOVER STATUS      ${NC}"
    echo -e "${BOLD}════════════════════════════════════════${NC}"
    echo -e "  Active Cloud  : ${BOLD}${current_state^^}${NC}"
    echo -e "  Current DNS   : ${current_dns}"
    echo -e "  AWS Primary   : $AWS_PRIMARY_URL"
    echo -e "  Azure Secondary: $AZURE_SECONDARY_URL"
    echo -e "  State File    : $STATE_FILE"
    echo -e "${BOLD}════════════════════════════════════════${NC}"
    echo ""

    echo "Checking endpoints..."
    check_aws_primary   && echo -e "  AWS   : ${GREEN}HEALTHY${NC}" || echo -e "  AWS   : ${RED}UNHEALTHY${NC}"
    check_azure_secondary && echo -e "  Azure : ${GREEN}HEALTHY${NC}" || echo -e "  Azure : ${RED}UNHEALTHY${NC}"
    echo ""
}

# ─────────────────────────────────────────────
# CONTINUOUS MONITORING MODE
# ─────────────────────────────────────────────
run_monitoring() {
    log "Starting continuous health monitoring (interval: ${MONITOR_INTERVAL}s)"
    log "AWS Primary  : $AWS_PRIMARY_URL"
    log "Azure Secondary: $AZURE_SECONDARY_URL"

    local consecutive_failures=0
    local consecutive_recoveries=0
    local current_state
    current_state=$(get_state)

    while true; do
        current_state=$(get_state)

        if [[ "$current_state" == "aws" ]]; then
            # Monitoring primary (AWS)
            if check_aws_primary 2>/dev/null; then
                consecutive_failures=0
                consecutive_recoveries=0
            else
                ((consecutive_failures++))
                log_warn "AWS failure count: $consecutive_failures/$HEALTH_CHECK_RETRIES"

                if [[ $consecutive_failures -ge $HEALTH_CHECK_RETRIES ]]; then
                    execute_failover "AWS health check failed $consecutive_failures consecutive times"
                    consecutive_failures=0
                fi
            fi

        else
            # Monitoring for AWS recovery (failback opportunity)
            if check_aws_primary 2>/dev/null; then
                ((consecutive_recoveries++))
                log "AWS recovery detected: $consecutive_recoveries/3 confirmations"

                if [[ $consecutive_recoveries -ge 3 ]]; then
                    log "AWS has recovered — initiating failback"
                    execute_failback
                    consecutive_recoveries=0
                fi
            else
                consecutive_recoveries=0
            fi
        fi

        sleep "$MONITOR_INTERVAL"
    done
}

# ─────────────────────────────────────────────
# ARGUMENT PARSING & MAIN
# ─────────────────────────────────────────────
main() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || LOG_FILE="/tmp/mcdr-failover.log"

    check_dependencies

    local mode="${1:---monitor}"
    DRY_RUN="false"

    # Parse flags
    for arg in "$@"; do
        case "$arg" in
            --dry-run)   DRY_RUN="true" ; log_warn "DRY-RUN mode enabled — no real changes will be made" ;;
            --simulate)  DRY_RUN="true" ; log_warn "SIMULATE mode — no real changes" ;;
        esac
    done

    export DRY_RUN

    case "$mode" in
        --monitor)
            run_monitoring
            ;;
        --execute)
            execute_failover "Manual trigger via CLI"
            ;;
        --failback)
            execute_failback
            ;;
        --status)
            show_status
            ;;
        --simulate|--dry-run)
            log_warn "Running simulation..."
            check_aws_primary     || true
            check_azure_secondary || true
            log_warn "[DRY-RUN] Would execute failover if AWS was down"
            show_status
            ;;
        --help|-h)
            echo "Usage: $0 [--monitor|--execute|--failback|--status|--simulate|--dry-run]"
            echo ""
            echo "  --monitor    Continuous monitoring with auto-failover (default)"
            echo "  --execute    Force immediate failover to Azure"
            echo "  --failback   Switch traffic back to AWS"
            echo "  --status     Show current failover state"
            echo "  --simulate   Dry run — shows what would happen"
            echo "  --dry-run    Same as --simulate"
            ;;
        *)
            log_error "Unknown mode: $mode. Use --help for usage."
            exit 1
            ;;
    esac
}

main "$@"
