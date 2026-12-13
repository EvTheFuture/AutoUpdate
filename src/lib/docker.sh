#!/bin/sh
# docker.sh - opt-in updates of Docker container images
#
# Only Compose projects are recreated: the directories in
# DOCKER_COMPOSE_DIRS, and the projects of containers labelled
# "$DOCKER_LABEL=true" (found through the compose working_dir label).
# Labelled containers started with plain "docker run" are only checked for
# a newer image and reported, as their options cannot be reproduced safely.
# Containers managed by the Home Assistant Supervisor (io.hass.* labels)
# are never touched; it updates them itself.
#
# Per changed service: the previous image is kept as
# autoupgrade/rollback:<project>-<service>, the service is recreated, and
# when it does not reach "running" (and "healthy" if it has a health check)
# within DOCKER_HEALTH_TIMEOUT seconds the previous image is put back.

# Inspect format: id|name|image ref|image id|status|health|compose
# working dir|compose service|io.hass.type
AU_DOCKER_FMT='{{.Id}}|{{.Name}}|{{.Config.Image}}|{{.Image}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "io.hass.type"}}'

# True if container updates are configured at all
docker_enabled() {
    [ -n "$DOCKER_COMPOSE_DIRS" ] || [ -n "$DOCKER_LABEL" ]
}

# The compose command: the docker plugin or the standalone docker-compose
docker_compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        echo "docker compose"
    elif have docker-compose; then
        echo docker-compose
    else
        return 1
    fi
}

# docker_compose DIR ARGS... - compose inside a project directory
docker_compose() {
    _dc_dir=$1
    shift
    # shellcheck disable=SC2086
    (cd "$_dc_dir" && $AU_COMPOSE "$@") 9>&-
}

# One inspect line for a container
docker_inspect() {
    docker inspect -f "$AU_DOCKER_FMT" "$1" 2>/dev/null 9>&-
}

# Image id a reference points to locally
docker_image_id() {
    docker image inspect -f '{{.Id}}' "$1" 2>/dev/null 9>&-
}

# Short form of an image id for reports
docker_short() {
    printf '%s\n' "$1" | sed -e 's/^sha256://' | cut -c1-12
}

# Tag-safe "project-service"
docker_tag_name() {
    printf '%s-%s\n' "$1" "$2" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_.\n-' '-'
}

# Containers with the opt-in label, one inspect line each
docker_labelled() {
    if [ -z "$DOCKER_LABEL" ]; then
        return 0
    fi

    for _dl_id in $(docker ps -q --filter "label=$DOCKER_LABEL=true" 2>/dev/null 9>&-); do
        docker_inspect "$_dl_id"
    done
}

# docker_image_brings IMAGE - true when the image itself carries the
# compose working_dir label or the opt-in label. Compose puts those on the
# containers it creates; an image that brings them along chooses where root
# runs compose and opts itself in
docker_image_brings() {
    _ib_labels=$(docker image inspect -f "{{index .Config.Labels \"com.docker.compose.project.working_dir\"}}|{{index .Config.Labels \"$DOCKER_LABEL\"}}" "$1" 2>/dev/null 9>&-)
    [ -n "$(printf '%s' "$_ib_labels" | tr -d '|')" ]
}

# docker_dir_trusted DIR - a compose project directory root may run: the
# directory and the files compose reads there (compose files, .env) owned
# by root and writable by nobody else
docker_dir_trusted() {
    if [ ! -d "$1" ] || ! file_is_trusted "$1"; then
        return 1
    fi

    for _dt_file in "$1"/compose*.y*ml "$1"/docker-compose*.y*ml "$1"/.env; do

        if [ -e "$_dt_file" ] && ! file_is_trusted "$_dt_file"; then
            return 1
        fi
    done

    return 0
}

# Compose project directories to update: configured plus labelled. The
# directory of a labelled container comes from its labels: not when its
# image brings those labels, and only when root could have written it (a
# container running as root writes root-owned files into its bind mounts,
# hence the image check)
docker_project_dirs() {
    {
        # shellcheck disable=SC2086
        printf '%s\n' $DOCKER_COMPOSE_DIRS
        docker_labelled | awk -F '|' '$9 == "" && $7 != "" { print $4 "|" $7 }' | while IFS='|' read -r _dp_image _dp_dir; do

            if docker_image_brings "$_dp_image"; then
                log WARN "docker: the image of the container in $_dp_dir brings the compose or opt-in label itself, not updated"
            elif docker_dir_trusted "$_dp_dir"; then
                printf '%s\n' "$_dp_dir"
            else
                log WARN "docker: $_dp_dir (from a container label) is not root-owned or is writable by others, not updated"
            fi
        done
    } | awk 'NF && !seen[$0]++'
}

# Labelled containers that are not Compose services: inspect lines
docker_standalone() {
    docker_labelled | awk -F '|' '$9 == "" && $7 == ""'
}

# docker_wait DIR SERVICE - wait until the service's container runs (and
# is healthy when it has a health check); prints the final state
docker_wait() {
    sleep "$DOCKER_SETTLE"
    _dw_waited=0

    while :; do
        _dw_id=$(docker_compose "$1" ps -q "$2" 2>/dev/null | head -n 1)
        _dw_line=$(docker_inspect "$_dw_id")
        _dw_status=$(printf '%s\n' "$_dw_line" | cut -d'|' -f5)
        _dw_health=$(printf '%s\n' "$_dw_line" | cut -d'|' -f6)

        case "$_dw_status:$_dw_health" in
        running: | running:healthy)
            echo running
            return 0
            ;;
        running:unhealthy | exited:* | dead:* | restarting:* | :*)
            printf '%s\n' "${_dw_status:-missing}${_dw_health:+/$_dw_health}"
            return 1
            ;;
        esac

        if [ "$_dw_waited" -ge "$DOCKER_HEALTH_TIMEOUT" ]; then
            printf '%s (timeout)\n' "$_dw_status${_dw_health:+/$_dw_health}"
            return 1
        fi

        sleep "${AU_DOCKER_POLL:-5}"
        _dw_waited=$((_dw_waited + ${AU_DOCKER_POLL:-5}))
    done
}

# docker_project DIR - update one Compose project
docker_project() {
    _dp_dir=$1
    _dp_name=${_dp_dir%/}
    _dp_name=${_dp_name##*/}

    if [ ! -d "$_dp_dir" ]; then
        check_item warn "compose project $_dp_dir not found"
        return 0
    fi

    : >"$AU_TMP/docker-before"

    for _dp_id in $(docker_compose "$_dp_dir" ps -q 2>/dev/null); do
        _dp_line=$(docker_inspect "$_dp_id")

        if [ -n "$(printf '%s\n' "$_dp_line" | cut -d'|' -f9)" ]; then
            check_item info "$_dp_name: managed by the Home Assistant Supervisor, skipped"
            return 0
        fi

        printf '%s\n' "$_dp_line" | awk -F '|' -v OFS='|' '$8 != "" { print $8, $3, $4 }' >>"$AU_TMP/docker-before"
    done

    if [ ! -s "$AU_TMP/docker-before" ]; then
        check_item info "$_dp_name: no running containers"
        return 0
    fi

    _dp_svcs=$(cut -d'|' -f1 "$AU_TMP/docker-before" | awk '!seen[$0]++' | words_line)

    # shellcheck disable=SC2086
    if ! docker_compose "$_dp_dir" pull -q $_dp_svcs >>"$AU_LOG_FILE" 2>&1; then
        check_item warn "$_dp_name: pulling images failed, see $AU_LOG_FILE"
        return 0
    fi

    # Services whose image reference now points to another image
    : >"$AU_TMP/docker-changed"

    while IFS='|' read -r _dp_svc _dp_ref _dp_old; do
        _dp_new=$(docker_image_id "$_dp_ref")

        if [ -n "$_dp_new" ] && [ "$_dp_new" != "$_dp_old" ] &&
            ! grep -q "^$_dp_svc|" "$AU_TMP/docker-changed"; then
            docker tag "$_dp_old" "autoupgrade/rollback:$(docker_tag_name "$_dp_name" "$_dp_svc")" >>"$AU_LOG_FILE" 2>&1 9>&-
            printf '%s|%s|%s|%s\n' "$_dp_svc" "$_dp_ref" "$_dp_old" "$_dp_new" >>"$AU_TMP/docker-changed"
        fi
    done <"$AU_TMP/docker-before"

    if [ ! -s "$AU_TMP/docker-changed" ]; then
        check_item ok "$_dp_name: images up to date"
        return 0
    fi

    _dp_changed=$(cut -d'|' -f1 "$AU_TMP/docker-changed" | words_line)
    log INFO "$_dp_name: recreating $_dp_changed"
    # shellcheck disable=SC2086
    docker_compose "$_dp_dir" up -d --no-deps $_dp_changed >>"$AU_LOG_FILE" 2>&1
    _dp_rc=0

    while IFS='|' read -r _dp_svc _dp_ref _dp_old _dp_new; do

        if _dp_state=$(docker_wait "$_dp_dir" "$_dp_svc"); then
            check_item ok "$_dp_name/$_dp_svc: $_dp_ref updated ($(docker_short "$_dp_old") -> $(docker_short "$_dp_new"))"
            AU_DOCKER_UPDATED=$((AU_DOCKER_UPDATED + 1))
            continue
        fi

        # Put the previous image back under the reference and recreate
        _dp_rb="autoupgrade/rollback:$(docker_tag_name "$_dp_name" "$_dp_svc")"
        docker tag "$_dp_rb" "$_dp_ref" >>"$AU_LOG_FILE" 2>&1 9>&-
        docker_compose "$_dp_dir" up -d --no-deps "$_dp_svc" >>"$AU_LOG_FILE" 2>&1

        if _dp_back=$(docker_wait "$_dp_dir" "$_dp_svc"); then
            check_item fail "$_dp_name/$_dp_svc: new image $(docker_short "$_dp_new") was $_dp_state, rolled back to $(docker_short "$_dp_old")"
        else
            check_item fail "$_dp_name/$_dp_svc: new image was $_dp_state and the rollback is $_dp_back too"
        fi

        AU_DOCKER_FAILED=1
        _dp_rc=1
    done <"$AU_TMP/docker-changed"

    return "$_dp_rc"
}

# Labelled plain containers: report newer images, do not recreate
docker_standalone_check() {
    docker_standalone >"$AU_TMP/docker-standalone"

    while IFS='|' read -r _ds_id _ds_name _ds_ref _ds_old _ds_rest; do

        if ! docker pull -q "$_ds_ref" >>"$AU_LOG_FILE" 2>&1 9>&-; then
            check_item warn "${_ds_name#/}: pulling $_ds_ref failed"
            continue
        fi

        _ds_new=$(docker_image_id "$_ds_ref")

        if [ -n "$_ds_new" ] && [ "$_ds_new" != "$_ds_old" ]; then
            check_item warn "${_ds_name#/}: new image for $_ds_ref ($(docker_short "$_ds_new")); not a Compose service, recreate it by hand"
        else
            check_item ok "${_ds_name#/}: image up to date"
        fi
    done <"$AU_TMP/docker-standalone"
}

# The container phase of a run. Sets AU_DOCKER_UPDATED, AU_DOCKER_FAILED.
docker_phase() {
    if ! docker_enabled || ! have docker; then
        return 0
    fi

    report_line ""
    report_line "Containers"

    if ! docker info >/dev/null 2>&1 9>&-; then
        check_item warn "the Docker daemon is not reachable, container images not checked"
        return 0
    fi

    if ! AU_COMPOSE=$(docker_compose_cmd); then
        check_item warn "neither 'docker compose' nor docker-compose found, only plain containers are checked"
        AU_COMPOSE=""
    fi

    if [ "$AU_DRY_RUN" = 1 ]; then
        check_item info "dry run: would update the projects: $(docker_project_dirs | words_line)"
        return 0
    fi

    if [ "$DOCKER_IN_WINDOW" = yes ] && [ "$AU_REBOOT_OVERRIDE" != force ] && window_closed; then
        check_item info "container images are updated by $(window_until)"
        return 0
    fi

    if [ "$DOCKER_IN_WINDOW" = yes ] && [ "$AU_REBOOT_OVERRIDE" != force ] && ! time_in_window "$REBOOT_WINDOW"; then
        check_item info "container images are updated inside the $REBOOT_WINDOW window"
        return 0
    fi

    if [ -n "$AU_COMPOSE" ]; then

        for _dph_dir in $(docker_project_dirs); do
            docker_project "$_dph_dir"
        done
    fi

    docker_standalone_check

    if [ "$AU_DOCKER_UPDATED" -gt 0 ] && [ "$DOCKER_PRUNE" = yes ]; then
        docker image prune -f >>"$AU_LOG_FILE" 2>&1 9>&-
    fi
}

# --check: what is managed, without pulling anything
docker_check() {
    if ! have docker; then
        return 0
    fi

    _dk_hass=$(docker ps -q --filter label=io.hass.type 2>/dev/null 9>&- | wc -l | tr -d ' ')

    if ! docker_enabled && [ "$_dk_hass" = 0 ]; then
        return 0
    fi

    report_line ""
    report_line "Containers"

    if [ "$_dk_hass" -gt 0 ]; then
        check_item info "$_dk_hass container(s) managed by the Home Assistant Supervisor: never touched"
    fi

    if ! docker_enabled; then
        return 0
    fi

    _dk_dirs=$(docker_project_dirs | words_line)
    _dk_plain=$(docker_standalone | cut -d'|' -f2 | sed 's|^/||' | words_line)
    check_item info "compose projects updated: ${_dk_dirs:-none}"

    if [ -n "$_dk_plain" ]; then
        check_item info "plain containers only checked for new images: $_dk_plain"
    fi

    if [ "$DOCKER_IN_WINDOW" = yes ] && window_closed; then
        check_item info "container updates are done by $(window_until)"
    elif [ "$DOCKER_IN_WINDOW" = yes ]; then
        check_item info "container updates run inside the $REBOOT_WINDOW window"
    fi
}

# --- The containers after an upgrade that restarted the Docker daemon ---
#
# An upgrade of Docker (docker-ce, containerd.io, docker.io) restarts the
# daemon, and that stops every container. The ones with a restart policy
# come back, the others stay down: of a Home Assistant Supervised
# installation that is Home Assistant itself and its add-ons. So the
# running containers are noted before the upgrade and looked at after it.

# docker_running - the containers that run now, as "name|started at"
# lines, the one started first on top
docker_running() {
    _dn_ids=$(docker ps -q 2>/dev/null 9>&-)

    if [ -z "$_dn_ids" ]; then
        return 0
    fi

    # shellcheck disable=SC2086
    docker inspect -f '{{.Name}}|{{.State.StartedAt}}' $_dn_ids 2>/dev/null 9>&- |
        sed 's|^/||' | sort -t '|' -k 2
}

# docker_daemon_pid - the process of the daemon, empty when it does not run
docker_daemon_pid() {
    if have pidof; then
        pidof dockerd 2>/dev/null | awk '{ print $1 }'
    fi
}

# docker_before - before the packages are upgraded: note the daemon and
# the containers that run
docker_before() {
    rm -f "$AU_TMP/docker-before" "$AU_TMP/docker-pid"

    if [ "$DOCKER_RESTORE" = no ] || ! have docker || ! docker info >/dev/null 2>&1 9>&-; then
        return 0
    fi

    docker_running >"$AU_TMP/docker-before"
    docker_daemon_pid >"$AU_TMP/docker-pid"
}

# docker_state NAME - running, stopped, or gone (no such container)
docker_state() {
    case "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null 9>&-)" in
    true) echo running ;;
    false) echo stopped ;;
    *) echo gone ;;
    esac
}

# docker_down - the noted containers that do not run now, in the order
# they were started: "name|stopped" or "name|gone" lines
docker_down() {
    while IFS='|' read -r _dd_name _dd_at; do
        _dd_state=$(docker_state "$_dd_name")

        if [ "$_dd_state" != running ]; then
            printf '%s|%s\n' "$_dd_name" "$_dd_state"
        fi
    done <"$AU_TMP/docker-before"
}

# docker_wait_all SECONDS - wait until every noted container that is
# still there runs again; false when the time is over. What does not run
# is in docker-down (one that is gone is not waited for)
docker_wait_all() {
    _da_waited=0

    while :; do
        docker_down >"$AU_TMP/docker-down"

        if ! grep -q '|stopped$' "$AU_TMP/docker-down"; then
            return 0
        fi

        if [ "$_da_waited" -ge "$1" ]; then
            return 1
        fi

        sleep "${AU_DOCKER_POLL:-5}"
        _da_waited=$((_da_waited + ${AU_DOCKER_POLL:-5}))
    done
}

# docker_daemon_wait SECONDS - wait until the daemon answers
docker_daemon_wait() {
    _dy_waited=0

    while ! docker info >/dev/null 2>&1 9>&-; do

        if [ "$_dy_waited" -ge "$1" ]; then
            return 1
        fi

        sleep "${AU_DOCKER_POLL:-5}"
        _dy_waited=$((_dy_waited + ${AU_DOCKER_POLL:-5}))
    done
}

# docker_restarted - true when the daemon was restarted since the note
# (or does not answer). Its process says so; where that is not known, the
# containers do: a restart of the daemon starts every one of them anew,
# so none runs since the same moment as before. A container that
# restarted on its own while the daemon stayed is not this
docker_restarted() {
    if ! docker info >/dev/null 2>&1 9>&-; then
        return 0
    fi

    _dt_was=$(cat "$AU_TMP/docker-pid" 2>/dev/null)
    _dt_now=$(docker_daemon_pid)

    if [ -n "$_dt_was" ] && [ -n "$_dt_now" ]; then
        [ "$_dt_was" != "$_dt_now" ]
        return
    fi

    docker_running >"$AU_TMP/docker-now"

    # A line that is in both: that container was not restarted
    ! grep -qxF -f "$AU_TMP/docker-before" "$AU_TMP/docker-now"
}

# docker_restore - after the upgrade: when the daemon was restarted, see
# that every container that ran before runs again. They get the time of
# DOCKER_HEALTH_TIMEOUT to come back by themselves (restart policies, the
# Home Assistant Supervisor); what is still down then is started, in the
# order it was started before (DOCKER_RESTORE=report only names it)
docker_restore() {
    if [ ! -s "$AU_TMP/docker-before" ]; then
        return 0
    fi

    _do_total=$(grep -c . "$AU_TMP/docker-before")

    if ! docker_restarted; then
        return 0
    fi

    report_line ""
    report_line "Containers after the upgrade"

    # An upgrade of containerd alone can leave the daemon stopped
    if ! docker_daemon_wait "${AU_DOCKER_DAEMON_WAIT:-60}"; then
        log INFO "the Docker daemon does not answer, starting it"

        if [ -d "$AU_ROOT/run/systemd/system" ] && have systemctl; then
            systemctl start docker >>"$AU_LOG_FILE" 2>&1 9>&-
        elif have rc-service; then
            rc-service docker start >>"$AU_LOG_FILE" 2>&1 9>&-
        elif have service; then
            service docker start >>"$AU_LOG_FILE" 2>&1 9>&-
        fi

        if ! docker_daemon_wait "${AU_DOCKER_DAEMON_WAIT:-60}"; then
            check_item fail "the Docker daemon does not answer after the upgrade, and starting it did not help: the $_do_total container(s) that ran before are down ($(cut -d '|' -f 1 "$AU_TMP/docker-before" | words_line))"
            return 0
        fi

        check_item warn "the Docker daemon was not running after the upgrade: started it"
    fi

    _do_back=0
    docker_wait_all "$DOCKER_HEALTH_TIMEOUT" && _do_back=1
    _do_gone=$(awk -F '|' '$2 == "gone" { printf " %s", $1 }' "$AU_TMP/docker-down")
    _do_down=$(awk -F '|' '$2 == "stopped" { printf " %s", $1 }' "$AU_TMP/docker-down")

    if [ -n "$_do_gone" ]; then
        check_item warn "no longer there after the restart of Docker (started with --rm?):$_do_gone"
    fi

    if [ "$_do_back" = 1 ]; then
        check_item ok "Docker was restarted by the upgrade: all $((_do_total - $(printf '%s\n' "$_do_gone" | wc -w))) container(s) that ran before${_do_gone:+ and are still there} run again"
        return 0
    fi

    if [ "$DOCKER_RESTORE" = report ]; then
        check_item warn "Docker was restarted by the upgrade, not running since:$_do_down (DOCKER_RESTORE=report: docker start NAME brings one back)"
        return 0
    fi

    _do_started=""
    _do_failed=""

    for _do_name in $_do_down; do

        if docker start "$_do_name" >>"$AU_LOG_FILE" 2>&1 9>&-; then
            _do_started="$_do_started $_do_name"
        else
            _do_failed="$_do_failed $_do_name"
        fi
    done

    # One that starts and ends at once is not back
    sleep "$DOCKER_SETTLE"
    _do_ok=""

    for _do_name in $_do_started; do

        if [ "$(docker_state "$_do_name")" = running ]; then
            _do_ok="$_do_ok $_do_name"
        else
            _do_failed="$_do_failed $_do_name"
        fi
    done

    if [ -n "$_do_ok" ]; then
        check_item warn "Docker was restarted by the upgrade and these did not come back by themselves within $DOCKER_HEALTH_TIMEOUT s: started them again:$_do_ok"
    fi

    if [ -n "$_do_failed" ]; then
        check_item fail "not running after the restart of Docker, and docker start did not bring them back:$_do_failed (docker logs NAME says why)"
    fi
}
