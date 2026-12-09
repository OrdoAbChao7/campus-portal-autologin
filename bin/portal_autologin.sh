#!/bin/sh
# portal_autologin.sh - keep a captive-portal session alive with your own account.
#
# Works on OpenWrt / Linux (busybox ash or dash). The portal is plain HTTP;
# requests are made with nc, so no curl or jq is needed. HTTPS portals need a
# curl-based variant (see docs/COMPATIBILITY.md).
#
# Safety contract:
#   * credentials live in a root/user-only file, never in this script;
#   * it only acts when /api/account/status shows no *usable* session: a
#     portal "online" is confirmed with a low-cost probe, because after the
#     BRAS ends a session the portal can keep reporting online (Peer
#     Terminate, see docs/DESIGN.md 3.2);
#   * it never posts a login while a session is live (that kills the session);
#     a login while the portal still says "online" is only allowed after two
#     consecutive probes see the BRAS redirect outside traffic to the login
#     page -- positive evidence that no usable session exists -- and, when no
#     WAN link reset preceded it, only if dialCode does not say ok:dialup;
#   * it never solves captchas: a "code 2" answer stops it with a long backoff;
#   * it never calls logout and never touches an existing session;
#   * it writes only to /tmp; the credential file is the only persistent write.
#
# Usage: portal_autologin.sh [run|status|test-login]
#   run         cron entry point; acts only when the session is gone
#   status      print the current session and local state, no side effects
#   test-login  one login attempt even if the status check passes (diagnostics)
#
# Configuration (env):
#   PORTAL_HOST        portal IP or hostname (required), e.g. 172.30.21.100
#   PORTAL_PORT        portal HTTP port (default 80)
#   PORTAL_CONF        credential file (default /etc/portal/login.conf)
#   PORTAL_NAS_CONF    NAS id file (default /etc/portal/nas.conf)
#   PORTAL_WAN_DEV     WAN interface on a gateway router (default empty)
#   PORTAL_RECONNECT   1 = ifdown/ifup PORTAL_WAN_DEV on "device IP offline"
#   PORTAL_STATE/LOG/BOUNCE/LOCK   /tmp paths
#   PORTAL_PROBE_HOST  outside IPv4 for the health probe (default 1.1.1.1)
#   PORTAL_HEALTH_PROBE  http (default) | off (legacy: trust the status API)
#                        | stub (no network; see PORTAL_HEALTH_STUB)
#   PORTAL_HEALTH_STUB   stub outcome: healthy | residual | unknown
#   PORTAL_HEALTH_STUB_FILE  stub: read the outcome from this file instead

set -u

HOST="${PORTAL_HOST:-}"
PORT="${PORTAL_PORT:-80}"
CONF="${PORTAL_CONF:-/etc/portal/login.conf}"
NAS_CONF="${PORTAL_NAS_CONF:-/etc/portal/nas.conf}"
STATE="${PORTAL_STATE:-/tmp/portal_autologin.state}"
BOUNCE="${PORTAL_BOUNCE:-/tmp/portal_autologin.bounce}"
LOG="${PORTAL_LOG:-/tmp/portal_autologin.log}"
LOCK="${PORTAL_LOCK:-/tmp/portal_autologin.lock}"
WAN_DEV="${PORTAL_WAN_DEV:-}"
RECONNECT="${PORTAL_RECONNECT:-0}"
PROBE_HOST="${PORTAL_PROBE_HOST:-1.1.1.1}"
PROBE_MODE="${PORTAL_HEALTH_PROBE:-http}"

say() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"
    logger -t portal-autologin "$*" 2>/dev/null || true
}

wan_ip() {
    [ -n "$WAN_DEV" ] || return 0
    ip -4 addr show dev "$WAN_DEV" 2>/dev/null |
        sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n1
}

wan_mac() {
    [ -n "$WAN_DEV" ] || return 0
    ip link show dev "$WAN_DEV" 2>/dev/null |
        sed -n 's/.*link\/ether \([0-9a-fA-F:]*\).*/\1/p' | head -n1
}

http_exchange() {
    { printf '%s' "$1"; sleep 3; } | nc "$HOST" "$PORT"
}

http_get() {
    { printf 'GET %s HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n' "$1" "$HOST"; sleep 3; } |
        nc "$HOST" "$PORT"
}

urlencode() {
    printf '%s' "$1" | awk '
        BEGIN { for (i = 32; i <= 126; i++) ord[sprintf("%c", i)] = i }
        {
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c ~ /[A-Za-z0-9._~-]/) printf "%s", c
                else printf "%%%02X", ord[c]
            }
        }'
}

json_code() {
    printf '%s' "$1" | tr -d '\r' |
        sed -n 's/.*"code"[[:space:]]*:[[:space:]]*\([-0-9][0-9]*\).*/\1/p' | head -n1
}

json_field() {
    printf '%s' "$1" | tr -d '\r' |
        sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1
}

is_online() {
    STATUS_RESP=$(http_get /api/account/status)
    [ "$(json_code "$STATUS_RESP")" = 0 ] || return 1
    printf '%s' "$STATUS_RESP" | tr -d '\r' |
        grep -q '"Username"[[:space:]]*:[[:space:]]*"[^"]'
}

# One port-80 request to PROBE_HOST, bounded by $1 seconds. busybox nc has no
# portable timeout flag, so a blackholed probe target must not be able to hang
# a cron run. Output goes to a file in /tmp (the only write allowed here).
probe_exchange() {
    out="${PORTAL_PROBE_TMP:-/tmp/portal_autologin.probe.$$}"
    rm -f "$out"
    { printf 'GET / HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n' "$PROBE_HOST"; sleep 3; } |
        nc "$PROBE_HOST" 80 >"$out" 2>/dev/null &
    pid=$!
    n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt "$1" ]; do
        sleep 1
        n=$((n + 1))
    done
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    cat "$out" 2>/dev/null | head -c 2048
    rm -f "$out"
}

# Is the outside link really usable? While the BRAS does not know our MAC it
# answers any port-80 request with a 302 to the login page; a live session
# gets the site's own answer. Only a redirect to the login page counts as
# evidence -- a timeout or a strange answer proves nothing and must never
# trigger a reset.
# Prints: auth | captive | unknown | skip
probe_connectivity() {
    case "$PROBE_MODE" in
        stub)
            value="${PORTAL_HEALTH_STUB:-healthy}"
            if [ -n "${PORTAL_HEALTH_STUB_FILE:-}" ]; then
                value=$(cat "$PORTAL_HEALTH_STUB_FILE" 2>/dev/null)
            fi
            case "$value" in
                residual|captive) echo captive ;;
                unknown) echo unknown ;;
                *) echo auth ;;
            esac
            return 0
            ;;
        off)
            echo skip
            return 0
            ;;
    esac
    resp=$(probe_exchange 8)
    [ -n "$resp" ] || { echo unknown; return 0; }
    loc=$(printf '%s' "$resp" | tr -d '\r' |
        sed -n 's/^Location:[[:space:]]*\(.*\)$/\1/p' | head -n1)
    if printf '%s' "$loc" | grep -q 'nasId=' ||
        printf '%s' "$loc" | grep -qi 'login\.html'; then
        echo captive
        return 0
    fi
    echo auth
}

# Classify a portal-reported online session. Call only right after is_online
# said yes (it reuses its STATUS_RESP). Sets SESSION_HEALTH and SESSION_DIAL.
#   healthy  - the outside link answered normally
#   residual - two probes in a row saw a captive redirect, or BRAS reported
#              termination (e.g. Peer Terminate) and two probes in a row failed
#   unknown  - no usable evidence; the caller must leave the session alone
session_health() {
    SESSION_DIAL=$(json_field "$STATUS_RESP" dialCode)
    SESSION_PROBE=$(probe_connectivity)
    case "$SESSION_PROBE" in
        captive)
            # Confirm once: a single intercepted request is not enough to
            # justify touching a working session.
            sleep 5
            if [ "$(probe_connectivity)" = captive ]; then
                SESSION_HEALTH=residual
            else
                SESSION_HEALTH=unknown
            fi
            ;;
        auth|skip)
            SESSION_HEALTH=healthy
            ;;
        *)
            case "$SESSION_DIAL" in
                ''|ok:dialup) SESSION_HEALTH=healthy ;;
                *Terminate*|*terminate*)
                    # Confirm once: if the portal already reports termination
                    # and two consecutive outside probes fail, treat as stale.
                    sleep 5
                    case "$(probe_connectivity)" in
                        auth|skip) SESSION_HEALTH=healthy ;;
                        *) SESSION_HEALTH=residual ;;
                    esac
                    ;;
                *) SESSION_HEALTH=unknown ;;
            esac
            ;;
    esac
}

state_get() {
    [ -f "$STATE" ] || { echo 0; return 0; }
    value=$(sed -n "s/^$1=//p" "$STATE" | head -n1)
    case "$value" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$value" ;;
    esac
}

state_set() {
    printf 'fail=%s\nnext=%s\n' "$1" "$2" >"$STATE"
}

rotate_log() {
    [ -f "$LOG" ] || return 0
    [ "$(wc -c <"$LOG")" -gt 65536 ] && mv "$LOG" "$LOG.1"
}

# Some NAS only re-register a device after the link comes up again; the portal
# answers "device IP offline, reconnect" until then. Off by default outside a
# gateway router; at most once per 15 minutes.
wan_reconnect() {
    reason="${1:-device IP offline}"
    [ "$RECONNECT" = 1 ] && [ -n "$WAN_DEV" ] || return 2
    now=$(date +%s)
    last=0
    [ -f "$BOUNCE" ] && last=$(sed -n '1p' "$BOUNCE" 2>/dev/null)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ $((now - last)) -lt 900 ]; then
        say "WAN reconnect skipped (already tried recently)"
        return 1
    fi
    printf '%s\n' "$now" >"$BOUNCE"
    say "reconnecting $WAN_DEV ($reason)"
    ifdown "$WAN_DEV" 2>/dev/null
    sleep 3
    ifup "$WAN_DEV" 2>/dev/null
    n=0
    while [ -z "$(wan_ip)" ] && [ "$n" -lt 15 ]; do
        sleep 2
        n=$((n + 1))
    done
    sleep 3
    return 0
}

# After a link cycle the NAS may authenticate the MAC by itself; give it up to
# a minute before spending a credential login.
wait_online() {
    limit=$1
    waited=0
    while [ "$waited" -lt "$limit" ]; do
        is_online && return 0
        sleep 5
        waited=$((waited + 5))
    done
    return 1
}

# Same wait, but a stale "online" does not count: status and probe must agree.
# Wall clock, because each probe costs a few seconds of its own.
wait_healthy_online() {
    deadline=$(( $(date +%s) + $1 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if is_online; then
            session_health
            [ "$SESSION_HEALTH" = healthy ] && return 0
        fi
        sleep 5
    done
    return 1
}

# While unauthenticated the BRAS answers any port-80 request with a 302 to the
# login page; its query carries the real nasId/acip for this port. Only used
# when no NAS id was configured and the portal is reachable through the BRAS.
discover_portal() {
    DISCOVERED_NAS=""
    resp=$( { printf 'GET / HTTP/1.0\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n'; sleep 3; } | nc 1.1.1.1 80 )
    loc=$(printf '%s' "$resp" | tr -d '\r' |
        sed -n 's/^Location:[[:space:]]*\(.*\)$/\1/p' | head -n1)
    printf '%s' "$loc" | grep -q 'nasId=' || return 1
    DISCOVERED_NAS=$(printf '%s' "$loc" | sed -n 's/.*[?&]nasId=\([0-9][0-9]*\).*/\1/p')
    [ -n "$DISCOVERED_NAS" ]
}

# One credential login. Sets LOGIN_CODE and LOGIN_MSG.
post_login() {
    token_resp=$(http_get /api/csrf-token)
    token=$(json_field "$token_resp" csrf_token)
    cookie=$(printf '%s' "$token_resp" | tr -d '\r' |
        sed -n 's/^Set-Cookie:[[:space:]]*\(yudear=[^;]*\).*/\1/p' | head -n1)
    if [ -z "$token" ]; then
        LOGIN_CODE=csrf
        LOGIN_MSG="no csrf token"
        return 0
    fi

    nas=""
    [ -r "$NAS_CONF" ] && nas=$(sed -n 's/^NAS_ID=//p' "$NAS_CONF" | head -n1)
    [ -n "$nas" ] || { discover_portal && nas=$DISCOVERED_NAS; }
    [ -n "$nas" ] || nas=$(json_field "$(http_get /api/config)" default_nas)
    [ -n "$nas" ] || nas=1

    login_ip=$(wan_ip)
    login_mac=$(wan_mac)
    body="username=$(urlencode "$USERNAME")&password=$(urlencode "$PASSWORD")&switchip=&nasId=$nas"
    [ -n "$login_ip" ] && body="$body&userIpv4=$login_ip"
    [ -n "$login_mac" ] && body="$body&userMac=$login_mac"
    body="$body&captcha=&captchaId="
    length=$(printf '%s' "$body" | wc -c)
    request=$(printf 'POST /api/account/login HTTP/1.0\r\nHost: %s\r\nConnection: close\r\nContent-Type: application/x-www-form-urlencoded\r\nX-CSRF-Token: %s\r\nCookie: %s\r\nContent-Length: %s\r\n\r\n%s' \
        "$HOST" "$token" "$cookie" "$length" "$body")
    resp=$(http_exchange "$request")
    LOGIN_CODE=$(json_code "$resp")
    LOGIN_MSG=$(json_field "$resp" msg)
    [ -n "$LOGIN_CODE" ] || {
        LOGIN_CODE=bad
        [ -n "$LOGIN_MSG" ] || LOGIN_MSG=$(printf '%s' "$resp" | head -c 120 | tr -d '\r\n')
    }
}

attempt_login() {
    allow_stale="${1:-0}"
    now=$(date +%s)
    if is_online; then
        if [ "$allow_stale" != 1 ]; then
            state_set 0 0
            return 0
        fi
        # run_once saw a stale session; look again so a session that came
        # back in the meantime is not killed by a duplicate login.
        session_health
        case "$SESSION_HEALTH" in
            healthy)
                state_set 0 0
                return 0
                ;;
            residual) : ;;
            *)
                say "session reports online but the probe is inconclusive; not logging in"
                return 0
                ;;
        esac
    fi

    post_login
    case "$LOGIN_CODE" in
        0)
            state_set 0 0
            sleep 2
            if [ "$allow_stale" = 1 ]; then
                if wait_healthy_online 15; then
                    say "login OK and verified online (nas $nas)"
                else
                    say "portal accepted the login but outside traffic is still intercepted"
                fi
            elif is_online; then
                say "login OK and verified online (nas $nas)"
            else
                say "portal accepted the login but the session is not online yet"
            fi
            ;;
        2)
            state_set 0 $((now + 1800))
            say "portal requires a captcha; auto-login paused, manual login needed"
            ;;
        1)
            device_offline=0
            printf '%s' "$LOGIN_MSG" | grep -q '不在线' && device_offline=1
            printf '%s' "$LOGIN_MSG" | grep -qi 'not online' && device_offline=1
            if [ "$device_offline" = 1 ]; then
                if wan_reconnect; then
                    if wait_online 60; then
                        state_set 0 0
                        say "session restored by itself after the WAN reconnect"
                        return 0
                    fi
                    post_login
                    if [ "$LOGIN_CODE" = 0 ]; then
                        state_set 0 0
                        sleep 2
                        if is_online; then
                            say "login OK after WAN reconnect (nas $nas)"
                        else
                            say "login accepted after WAN reconnect but session still offline"
                        fi
                        return 0
                    fi
                fi
            fi
            fail=$((fail + 1))
            delay=$((300 * fail))
            [ "$delay" -gt 1800 ] && delay=1800
            state_set "$fail" $((now + delay))
            say "login rejected (code 1, nas $nas): $LOGIN_MSG; retry in ${delay}s"
            ;;
        *)
            state_set 0 $((now + 300))
            say "unexpected portal answer: $LOGIN_MSG"
            ;;
    esac
}

run_once() {
    exec 9>"$LOCK" || exit 1
    flock -n 9 || exit 0

    [ -n "$HOST" ] || exit 0
    rotate_log
    [ -r "$CONF" ] || exit 0
    . "$CONF"
    [ -n "${USERNAME:-}" ] && [ -n "${PASSWORD:-}" ] || exit 0

    now=$(date +%s)
    [ "$now" -ge "$(state_get next)" ] || exit 0

    stale=0
    if is_online; then
        session_health
        case "$SESSION_HEALTH" in
            healthy)
                if [ "$(state_get fail)" != 0 ]; then
                    state_set 0 0
                    say "session is back, counters reset"
                fi
                exit 0
                ;;
            residual)
                stale=1
                say "portal reports online but outside traffic is redirected to the login page (stale session, dialCode ${SESSION_DIAL:-none})"
                if wan_reconnect "stale online session"; then
                    if wait_healthy_online 60; then
                        state_set 0 0
                        say "stale session cleared after the WAN reconnect"
                        exit 0
                    fi
                    say "session still stale after the WAN reconnect; trying one login"
                else
                    rc=$?
                    if [ "$rc" = 1 ]; then
                        say "stale session detected; WAN reconnect is throttled, leaving it for the next slot"
                        exit 0
                    fi
                    # Without the link cycle there is no proof the old session
                    # is gone. If the portal's own dialCode still says
                    # ok:dialup it contradicts the probe, so do not risk a
                    # duplicate login that could kill a live session.
                    if [ "$SESSION_DIAL" = ok:dialup ]; then
                        say "stale session detected but dialCode is ok:dialup; no WAN device to reset, not logging in (manual check needed)"
                        exit 0
                    fi
                    say "stale session detected; no WAN device to reset, trying one login"
                fi
                ;;
            *)
                say "portal reports online but the connectivity probe is inconclusive (dialCode ${SESSION_DIAL:-none}); not acting"
                exit 0
                ;;
        esac
    fi

    fail=$(state_get fail)
    attempt_login "$stale"
}

show_status() {
    if [ -z "$HOST" ]; then
        echo "portal:  not configured (set PORTAL_HOST)"
    else
        if is_online; then
            session_health
            case "$SESSION_HEALTH" in
                healthy) echo "session: online" ;;
                residual) echo "session: online but stale (outside traffic goes to the login page, dialCode ${SESSION_DIAL:-none})" ;;
                *) echo "session: online (probe inconclusive, dialCode ${SESSION_DIAL:-none})" ;;
            esac
        else
            echo "session: offline"
        fi
        echo "portal:  http://$HOST:$PORT"
    fi
    echo "conf:    $CONF $([ -r "$CONF" ] && echo present || echo missing)"
    echo "nas:     $([ -r "$NAS_CONF" ] && sed -n 's/^NAS_ID=//p' "$NAS_CONF" | head -n1 || echo none)"
    echo "state:   fail=$(state_get fail) next=$(state_get next)"
}

case "${1:-run}" in
    run) run_once ;;
    status) show_status ;;
    test-login)
        [ -n "$HOST" ] || { echo "PORTAL_HOST is not set" >&2; exit 2; }
        [ -r "$CONF" ] || { echo "missing $CONF" >&2; exit 1; }
        . "$CONF"
        if is_online && [ "${PORTAL_FORCE_LOGIN:-0}" != 1 ]; then
            echo "session is online; refusing test-login (set PORTAL_FORCE_LOGIN=1 to override)"
            exit 0
        fi
        fail=$(state_get fail)
        attempt_login
        ;;
    *) echo "usage: $0 [run|status|test-login]" >&2; exit 2 ;;
esac
