#!/usr/bin/env bash
# ============================================================
# Multi-Cloud DR — Monitoring Daemon Script
# Continuously polls all system endpoints and logs metrics.
# Sends alerts when thresholds are breached.
#
# Usage:
#   ./monitoring.sh               # Start daemon
#   ./monitoring.sh --report      # One-shot report
#   ./monitoring.sh --metrics     # Print Prometheus-style metrics
# ============================================================

set -euo pipefail

# ─────────────────────────────────────────────
# CONFIG
# ─────────────────────────────────────────────
AWS_API_URL="${AWS_API_URL:-https://api.yourdomain.com}"
AZURE_API_URL="${AZURE_API_URL:-http://AZURE_LB_IP}"
HEALTH_SVC_URL="${HEALTH_SVC_URL:-http://localhost:8001}"
REPL_SVC_URL="${REPL_SVC_URL:-http://localhost:8002}"
CHECK_INTERVAL="${CHECK_INTERVAL:-30}"
LOG_FILE="${LOG_FILE:-/var/log/mcdr-monitor.log}"
METRICS_FILE="${METRICS_FILE:-/tmp/mcdr-metrics.prom}"
SNS_TOPIC_ARN="${SNS_TOPIC_ARN:-}"
SLACK_WEBHOOK="${SLACK_WEBHOOK:-}"
RESPONSE_TIME_ALERT_MS="${RESPONSE_TIME_ALERT_MS:-3000}"
MAX_REPL_LAG_SECONDS="${MAX_REPL_LAG_SECONDS:-300}"

# ─────────────────────────────────────────────
# COLORS
# ─────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'
YELLOW='\033[1;33m'; BLUE='\033[0;34m'
BOLD='\033[1m'; NC='\033[0m'

log()      { echo "$(date '+%Y-%m-%dT%H:%M:%SZ') [INFO]  $*" | tee -a "$LOG_FILE"; }
log_ok()   { echo "$(date '+%Y-%m-%dT%H:%M:%SZ') [OK]    $*" | tee -a "$LOG_FILE"; }
log_warn() { echo "$(date '+%Y-%m-%dT%H:%M:%SZ') [WARN]  $*" | tee -a "$LOG_FILE"; }
log_err()  { echo "$(date '+%Y-%m-%dT%H:%M:%SZ') [ERROR] $*" | tee -a "$LOG_FILE"; }

# ─────────────────────────────────────────────
# CHECK SINGLE HTTP ENDPOINT
# Returns: "200 145" (http_code response_ms) or "000 0"
# ─────────────────────────────────────────────
check_http() {
    local url="$1"
    local timeout="${2:-10}"
    local start end http_code elapsed_ms

    start=$(date +%s%N 2>/dev/null || echo 0)

    http_code=$(curl -s -o /tmp/mcdr_check_resp.json \
        -w "%{http_code}" \
        --max-time "$timeout" \
        --connect-timeout 5 \
        "$url" 2>/dev/null) || http_code="000"

    end=$(date +%s%N 2>/dev/null || echo 0)
    elapsed_ms=$(( (end - start) / 1000000 ))

    echo "$http_code $elapsed_ms"
}

# ─────────────────────────────────────────────
# PARSE JSON FIELD FROM LAST CHECK RESPONSE
# ─────────────────────────────────────────────
parse_json() {
    local field="$1"
    jq -r ".${field} // \"unknown\"" /tmp/mcdr_check_resp.json 2>/dev/null || echo "unknown"
}

# ─────────────────────────────────────────────
# SEND ALERT
# ─────────────────────────────────────────────
send_alert() {
    local severity="$1"   # CRITICAL / WARNING / OK
    local title="$2"
    local body="$3"
    local timestamp
    timestamp=$(date '+%Y-%m-%dT%H:%M:%SZ')

    log_warn "ALERT [$severity]: $title"

    # SNS
    if [[ -n "$SNS_TOPIC_ARN" ]]; then
        aws sns publish \
            --topic-arn "$SNS_TOPIC_ARN" \
            --subject "[$severity] $title" \
            --message "Time: $timestamp\n\n$body" \
            --region "${AWS_REGION:-us-east-1}" \
            >/dev/null 2>&1 || true
    fi

    # Slack
    if [[ -n "$SLACK_WEBHOOK" ]]; then
        local icon
        case "$severity" in
            CRITICAL) icon="🔴" ;;
            WARNING)  icon="🟡" ;;
            OK)       icon="🟢" ;;
            *)        icon="ℹ️" ;;
        esac
        curl -s -X POST "$SLACK_WEBHOOK" \
            -H 'Content-type: application/json' \
            --data "{\"text\": \"${icon} *[${severity}] ${title}*\n${body}\"}" \
            >/dev/null 2>&1 || true
    fi
}

# ─────────────────────────────────────────────
# WRITE PROMETHEUS METRICS FILE
# ─────────────────────────────────────────────
write_metrics() {
    local ts
    ts=$(date +%s%3N)  # milliseconds
    local aws_code="$1"  azure_code="$2"
    local aws_ms="$3"    azure_ms="$4"
    local repl_lag="${5:-0}"
    local failover_active="${6:-0}"

    cat > "$METRICS_FILE" <<METRICS
# HELP mcdr_endpoint_up Whether the endpoint is reachable (1=up, 0=down)
# TYPE mcdr_endpoint_up gauge
mcdr_endpoint_up{cloud="aws",env="production"} $([ "$aws_code" == "200" ] && echo 1 || echo 0) $ts
mcdr_endpoint_up{cloud="azure",env="production"} $([ "$azure_code" == "200" ] && echo 1 || echo 0) $ts

# HELP mcdr_response_time_ms HTTP response time in milliseconds
# TYPE mcdr_response_time_ms gauge
mcdr_response_time_ms{cloud="aws"} ${aws_ms} $ts
mcdr_response_time_ms{cloud="azure"} ${azure_ms} $ts

# HELP mcdr_http_status_code HTTP status code from health endpoint
# TYPE mcdr_http_status_code gauge
mcdr_http_status_code{cloud="aws"} ${aws_code} $ts
mcdr_http_status_code{cloud="azure"} ${azure_code} $ts

# HELP mcdr_replication_lag_seconds Seconds since last successful replication
# TYPE mcdr_replication_lag_seconds gauge
mcdr_replication_lag_seconds ${repl_lag} $ts

# HELP mcdr_failover_active Whether failover is currently active (1=yes)
# TYPE mcdr_failover_active gauge
mcdr_failover_active ${failover_active} $ts
METRICS
}

# ─────────────────────────────────────────────
# SINGLE MONITORING PASS
# ─────────────────────────────────────────────
run_check() {
    local timestamp
    timestamp=$(date '+%Y-%m-%dT%H:%M:%SZ')
    local issues=()

    # ── AWS Primary ──────────────────────────
    read -r aws_code aws_ms <<< "$(check_http "${AWS_API_URL}/health")"
    if [[ "$aws_code" == "200" ]]; then
        local aws_cloud
        aws_cloud=$(parse_json "cloud")
        log_ok "AWS PRIMARY   | HTTP $aws_code | ${aws_ms}ms | cloud=$aws_cloud"
        [[ $aws_ms -gt $RESPONSE_TIME_ALERT_MS ]] && \
            issues+=("AWS response time ${aws_ms}ms exceeds ${RESPONSE_TIME_ALERT_MS}ms threshold")
    else
        log_err "AWS PRIMARY   | HTTP $aws_code | ${aws_ms}ms | ⚠ UNHEALTHY"
        issues+=("AWS primary endpoint returned HTTP $aws_code")
    fi

    # ── Azure Secondary ───────────────────────
    read -r az_code az_ms <<< "$(check_http "${AZURE_API_URL}/health")"
    if [[ "$az_code" == "200" ]]; then
        local az_cloud
        az_cloud=$(parse_json "cloud")
        log_ok "AZURE SECONDARY | HTTP $az_code | ${az_ms}ms | cloud=$az_cloud"
    else
        log_warn "AZURE SECONDARY | HTTP $az_code | ${az_ms}ms | standby/degraded"
        # Azure being down is only critical during active failover
        [[ -f /tmp/mcdr-failover-state ]] && \
        [[ "$(cat /tmp/mcdr-failover-state)" == "azure" ]] && \
            issues+=("Azure is the ACTIVE cloud but returned HTTP $az_code!")
    fi

    # ── Health Service ────────────────────────
    read -r hs_code hs_ms <<< "$(check_http "${HEALTH_SVC_URL}/status")"
    if [[ "$hs_code" == "200" ]]; then
        local failover_active active_cloud
        failover_active=$(parse_json "failover_active")
        active_cloud=$(parse_json "active_cloud")
        log_ok "HEALTH SERVICE  | HTTP $hs_code | ${hs_ms}ms | active=$active_cloud failover=$failover_active"

        [[ "$failover_active" == "true" ]] && \
            log_warn "⚠  FAILOVER IS CURRENTLY ACTIVE — traffic on Azure"
    else
        log_warn "HEALTH SERVICE  | HTTP $hs_code | cannot reach health monitor"
    fi

    # ── Replication Service ───────────────────
    local repl_lag=0
    read -r rs_code rs_ms <<< "$(check_http "${REPL_SVC_URL}/status")"
    if [[ "$rs_code" == "200" ]]; then
        repl_lag=$(parse_json "replication_lag_sec")
        local lag_status
        lag_status=$(parse_json "lag_status")
        log_ok "REPLICATION     | HTTP $rs_code | lag=${repl_lag}s | status=$lag_status"

        if [[ "$lag_status" == "high" ]] || \
           { [[ "$repl_lag" =~ ^[0-9]+$ ]] && [[ $repl_lag -gt $MAX_REPL_LAG_SECONDS ]]; }; then
            issues+=("Replication lag ${repl_lag}s exceeds max ${MAX_REPL_LAG_SECONDS}s")
        fi
    else
        log_warn "REPLICATION     | HTTP $rs_code | cannot reach replication service"
    fi

    # ── CloudWatch Health Checks (if AWS CLI available) ──
    if command -v aws &>/dev/null && [[ -n "${HEALTH_CHECK_ID:-}" ]]; then
        local hc_status
        hc_status=$(aws route53 get-health-check-status \
            --health-check-id "$HEALTH_CHECK_ID" \
            --query 'HealthCheckObservations[0].StatusReport.Status' \
            --output text 2>/dev/null || echo "unknown")
        log "ROUTE53 HC      | status=$hc_status"
    fi

    # ── Write Prometheus metrics ──────────────
    local failover_flag=0
    [[ -f /tmp/mcdr-failover-state ]] && \
    [[ "$(cat /tmp/mcdr-failover-state)" == "azure" ]] && \
        failover_flag=1

    write_metrics "$aws_code" "$az_code" "$aws_ms" "$az_ms" "$repl_lag" "$failover_flag"

    # ── Alert on issues ───────────────────────
    if [[ ${#issues[@]} -gt 0 ]]; then
        local issue_list
        issue_list=$(printf '• %s\n' "${issues[@]}")
        send_alert "WARNING" "MCDR System Issues Detected" \
            "Issues at $timestamp:\n$issue_list"
    fi

    echo "─────────────────────────────── $timestamp"
}

# ─────────────────────────────────────────────
# ONE-SHOT REPORT
# ─────────────────────────────────────────────
print_report() {
    echo ""
    echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}   MULTI-CLOUD DR — SYSTEM HEALTH REPORT            ${NC}"
    echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
    echo -e "  Generated: $(date '+%Y-%m-%d %H:%M:%S UTC')"
    echo ""

    local endpoints=(
        "AWS Primary|${AWS_API_URL}/health"
        "Azure Secondary|${AZURE_API_URL}/health"
        "Health Service|${HEALTH_SVC_URL}/health"
        "Replication Svc|${REPL_SVC_URL}/health"
    )

    printf "  %-20s %-10s %-12s %s\n" "ENDPOINT" "HTTP" "RESPONSE(ms)" "STATUS"
    echo "  ──────────────────────────────────────────────────"

    for entry in "${endpoints[@]}"; do
        local name url http_code resp_ms
        name="${entry%%|*}"
        url="${entry##*|}"
        read -r http_code resp_ms <<< "$(check_http "$url" 5)"

        if [[ "$http_code" == "200" ]]; then
            status="${GREEN}HEALTHY${NC}"
        elif [[ "$http_code" == "000" ]]; then
            status="${RED}UNREACHABLE${NC}"
        else
            status="${YELLOW}DEGRADED (HTTP $http_code)${NC}"
        fi

        printf "  %-20s %-10s %-12s " "$name" "$http_code" "${resp_ms}ms"
        echo -e "$status"
    done

    echo ""
    echo -e "  Failover State : $(cat /tmp/mcdr-failover-state 2>/dev/null || echo 'aws (default)')"
    echo -e "  Log File       : $LOG_FILE"
    echo -e "  Metrics File   : $METRICS_FILE"
    echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
    echo ""
}

# ─────────────────────────────────────────────
# PROMETHEUS METRICS DUMP
# ─────────────────────────────────────────────
print_metrics() {
    if [[ -f "$METRICS_FILE" ]]; then
        cat "$METRICS_FILE"
    else
        echo "# No metrics file yet. Run monitoring daemon first."
    fi
}

# ─────────────────────────────────────────────
# MAIN
# ─────────────────────────────────────────────
main() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || LOG_FILE="/tmp/mcdr-monitor.log"

    case "${1:---daemon}" in
        --daemon)
            log "════════════════════════════════════════"
            log "  MCDR Monitoring Daemon starting"
            log "  Interval : ${CHECK_INTERVAL}s"
            log "  Log      : $LOG_FILE"
            log "════════════════════════════════════════"
            while true; do
                run_check || true
                sleep "$CHECK_INTERVAL"
            done
            ;;
        --report)
            print_report
            ;;
        --metrics)
            print_metrics
            ;;
        --once)
            run_check
            ;;
        --help|-h)
            echo "Usage: $0 [--daemon|--report|--metrics|--once]"
            echo ""
            echo "  --daemon   Start continuous monitoring (default)"
            echo "  --report   Print one-shot health report"
            echo "  --metrics  Dump Prometheus metrics"
            echo "  --once     Run a single check pass"
            ;;
        *)
            echo "Unknown option: $1. Use --help."
            exit 1
            ;;
    esac
}

main "$@"
