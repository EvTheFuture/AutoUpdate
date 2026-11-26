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

    if [ "$DOCKER_IN_WINDOW" = yes ]; then
        check_item info "container updates run inside the $REBOOT_WINDOW window"
    fi
}
