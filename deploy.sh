#!/bin/bash

set -e

if [ "${DEBUG:-0}" -eq 1 ]; then
    set -x
fi

# required variables
set -u
# redefine variables from ENV to prevent SC2154
# shellcheck disable=SC2153
url="${URL}"
set +u
# shellcheck disable=SC2153
image="${IMAGE}"
# shellcheck disable=SC2153
service="${SERVICE}"
# shellcheck disable=SC2153
task="${TASK}"
# shellcheck disable=SC2153
token="${TOKEN}"
# shellcheck disable=SC2153
client_id="${CLIENT_ID}"
# shellcheck disable=SC2153
client_secret="${CLIENT_SECRET}"

# optional variables
# shellcheck disable=SC2153
force="${FORCE}"
# shellcheck disable=SC2153
secret_arns="${SECRET_ARNS}"
# shellcheck disable=SC2153
desired_count="${DESIRED_COUNT}"
# shellcheck disable=SC2153
schedule_expression="${SCHEDULE_EXPRESSION}"
# shellcheck disable=SC2153
detached="${DETACHED}"
# shellcheck disable=SC2153
timeout="${TIMEOUT:-10}"
# shellcheck disable=SC2153
run="${RUN:-false}"
# shellcheck disable=SC2153
logs="${LOGS:-true}"
# shellcheck disable=SC2153
container="${CONTAINER}"

### determine deployment target (service or task)
if [[ "${run}" == "true" ]]; then
    # run a scheduled task or a one-off task from a service's task definition once
    if [[ -n "${service}" && -n "${task}" ]] || [[ -z "${service}" && -z "${task}" ]]; then
        printf "\n\e[1;31mExactly one of service or task is required\e[0m\n\n"
        exit 1
    fi
    # the run uses the currently deployed task definition, deployment options do not apply
    for _option in image secret_arns desired_count schedule_expression; do
        if [[ -n "${!_option}" ]]; then
            printf "\n\e[1;31m%s is not supported with run\e[0m\n\n" "${_option}"
            exit 1
        fi
    done
    if [[ "${force}" == "true" ]]; then
        printf "\n\e[1;31mforce is not supported with run\e[0m\n\n"
        exit 1
    fi
    endpoint="${url}/v1/tasks/${task:-${service}}"
elif [[ -z "${image}" ]]; then
    printf "\n\e[1;31mimage is required\e[0m\n\n"
    exit 1
elif [[ -n "${service}" && -z "${task}" ]]; then
    endpoint="${url}/v1/services/${service}"
    if [[ -n "${schedule_expression}" ]]; then
        printf "\n\e[1;31mschedule_expression is only supported for tasks\e[0m\n\n"
        exit 1
    fi
elif [[ -n "${task}" && -z "${service}" ]]; then
    endpoint="${url}/v1/tasks/${task}"
    if [[ -n "${secret_arns}" ]]; then
        printf "\n\e[1;31msecret_arns is only supported for services\e[0m\n\n"
        exit 1
    fi
    if [[ -n "${desired_count}" ]]; then
        printf "\n\e[1;31mdesired_count is only supported for services\e[0m\n\n"
        exit 1
    fi
else
    printf "\n\e[1;31mExactly one of service or task is required\e[0m\n\n"
    exit 1
fi

### validate desired_count (non-negative integer, 0 scales to zero)
if [[ -n "${desired_count}" && ! "${desired_count}" =~ ^[0-9]+$ ]]; then
    printf "\n\e[1;31mdesired_count must be a non-negative integer\e[0m\n\n"
    exit 1
fi

### authentication
if [[ -n "${token}" ]]; then
    _auth="x-api-key: ${token}"
fi

if [[ -z "${_auth}" && (-n "$client_id" && -n "$client_secret") ]]; then
    jo -o /tmp/token.json client_id="${client_id}" client_secret="${client_secret}"
    oauth_result="$(curl \
        -s \
        "${url}/token" \
        -H "accept: application/json" \
        -H "Content-Type: application/json" \
        -o /tmp/result.json \
        -w "%{http_code}" \
        -d@/tmp/token.json)"
    rm -f /tmp/token.json
    if [ "${oauth_result}" -ne 201 ]; then
        printf "\n\e[1;31mUnable to login via OAuth\e[0m\n\n"
        echo ""
        jq . /tmp/result.json 2>/dev/null || cat /tmp/result.json | tee -a "${GITHUB_OUTPUT}"
        echo ""
        exit 1
    fi
    access_token="$(jq -r .access_token </tmp/result.json)"
    _auth="Authorization: Bearer ${access_token}"
fi

if [[ -z "${_auth}" ]]; then
    printf "\n\e[1;31mNo suitable authentication method found\e[0m\n\n"
    exit 1
fi

### run task once
if [[ "${run}" == "true" ]]; then
    printf "\n\e[1;36mStarting task run ...\e[0m\n\n"
    run_result="$(curl \
        -s \
        --max-time "${timeout}" \
        -X "POST" \
        "${endpoint}/run" \
        -H "accept: application/json" \
        -H "${_auth}" \
        -o /tmp/result.json \
        -w "%{http_code}" || true)"
    if [[ "${run_result}" != "201" ]]; then
        printf "\n\e[1;31mTask run failed to start\e[0m\n\n"
        echo ""
        jq . /tmp/result.json 2>/dev/null || cat /tmp/result.json
        echo ""
        exit 1
    fi
    run_id="$(jq -r .task_id </tmp/result.json)"
    echo "run_id=${run_id}" >>"${GITHUB_OUTPUT}"
    printf "\e[1;32mTask run %s successfully started for task %s\e[0m\n\n" "${run_id}" "${task:-${service}}"

    if [[ "${detached}" != "false" ]]; then
        exit 0
    fi

    run_endpoint="${endpoint}/runs/${run_id}"
    next_token=""
    # prevent task logs from being interpreted as workflow commands
    stop_token="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"

    # print the task logs since the last call, disables logs when they are not available
    fetch_logs() {
        local args logs_result count
        while true; do
            args=(--data-urlencode "limit=1000")
            [[ -n "${container}" ]] && args+=(--data-urlencode "container=${container}")
            [[ -n "${next_token}" ]] && args+=(--data-urlencode "next_token=${next_token}")
            logs_result="$(curl \
                -s \
                -G \
                --max-time "${timeout}" \
                -H "accept: application/json" \
                -H "${_auth}" \
                -o /tmp/run_logs.json \
                -w "%{http_code}" \
                "${args[@]}" \
                "${run_endpoint}/logs" || true)"
            if [[ "${logs_result}" == "000" ]]; then
                # transient connection error, retry with the next status check
                return 0
            fi
            if [[ "${logs_result}" != "200" ]]; then
                printf "\e[0;33m[WARN] Logs are not available: %s\e[0m\n" \
                    "$(jq -c '.detail // .' /tmp/run_logs.json 2>/dev/null || echo "HTTP ${logs_result}")"
                logs="false"
                return 0
            fi
            count="$(jq '.events | length' /tmp/run_logs.json)"
            if [[ "${count}" -gt 0 ]]; then
                echo "::stop-commands::${stop_token}"
                jq -r '.events[].message' /tmp/run_logs.json
                echo "::${stop_token}::"
            fi
            next_token="$(jq -r '.next_token // empty' /tmp/run_logs.json)"
            # fetch again when the page was full
            if [[ "${count}" -lt 1000 ]]; then
                return 0
            fi
        done
    }

    last_status=""
    while true; do
        if [[ "${logs}" == "true" ]]; then
            fetch_logs
        fi
        status_result="$(curl \
            -s \
            --max-time "${timeout}" \
            -H "accept: application/json" \
            -H "${_auth}" \
            -o /tmp/run_status.json \
            -w "%{http_code}" \
            "${run_endpoint}" || true)"
        if [[ "${status_result}" == "000" ]]; then
            # transient connection error, retry
            sleep 5
            continue
        fi
        if [[ "${status_result}" != "200" ]]; then
            printf "\n\e[1;31mUnable to get task run status\e[0m\n\n"
            jq . /tmp/run_status.json 2>/dev/null || cat /tmp/run_status.json
            exit 1
        fi
        run_status="$(jq -r .status /tmp/run_status.json)"
        exit_code="$(jq -r '.exit_code // empty' /tmp/run_status.json)"
        if [[ "${run_status}" != "${last_status}" ]]; then
            printf "\e[0;36mStatus: %s\e[0m\n" "${run_status}"
            last_status="${run_status}"
        fi
        if [[ "${run_status}" == "STOPPED" && -n "${exit_code}" ]]; then
            break
        fi
        sleep 5
    done

    # CloudWatch receives the last log lines with a short delay
    if [[ "${logs}" == "true" ]]; then
        for _ in 1 2 3; do
            sleep 2
            fetch_logs
        done
    fi

    echo "exit_code=${exit_code}" >>"${GITHUB_OUTPUT}"
    if [[ "${exit_code}" -eq 0 ]]; then
        printf "\n\e[1;32mTask run succeeded with exit code 0\e[0m\n\n"
        exit 0
    fi
    stop_code="$(jq -r '.stop_code // empty' /tmp/run_status.json)"
    stopped_reason="$(jq -r '.stopped_reason // empty' /tmp/run_status.json)"
    printf "\n\e[1;31mTask run failed with exit code %s (%s: %s)\e[0m\n\n" "${exit_code}" "${stop_code}" "${stopped_reason}"
    # -1: the task failed to start
    if [[ "${exit_code}" -lt 1 || "${exit_code}" -gt 255 ]]; then
        exit 1
    fi
    exit "${exit_code}"
fi

### build request body
params=(image="${image}" force="${force}")
if [[ -n "${service}" ]]; then
    if [[ -n "${secret_arns}" ]]; then
        IFS=',' read -r -a _secret_arns <<<"${secret_arns}"
        jo -o /tmp/secret_arns.json -a "${_secret_arns[@]}"
    else
        echo "[]" >/tmp/secret_arns.json
    fi
    params+=(secret_arns=:/tmp/secret_arns.json)
    # jo emits numeric strings as JSON numbers, 0 is a valid value
    if [[ -n "${desired_count}" ]]; then
        params+=(desired_count="${desired_count}")
    fi
elif [[ -n "${schedule_expression}" ]]; then
    params+=(schedule_expression="${schedule_expression}")
fi
jo -o /tmp/params.json "${params[@]}"

### start deployment
printf "\n\e[1;36mCreating deployment ...\e[0m\n\n"
deploy_result="$(curl \
    -s \
    -X "PATCH" \
    "${endpoint}" \
    -H "accept: application/json" \
    -H "${_auth}" \
    -H "Content-Type: application/json" \
    -o /tmp/result.json \
    -w "%{http_code}" \
    -d@/tmp/params.json)"
if [ "${deploy_result}" -ne 201 ]; then
    printf "\n\e[1;31mDeployment failed to start\e[0m\n\n"
    echo ""
    jq . /tmp/result.json 2>/dev/null || cat /tmp/result.json | tee -a "${GITHUB_OUTPUT}"
    echo ""
    exit 1
fi

### wait for deployment status
if [[ "${detached}" == "false" ]]; then
    while true; do
        status="$(curl \
            -s \
            --max-time "${timeout}" \
            -o /dev/null \
            -w "%{http_code}" \
            -H "${_auth}" "${endpoint}")"
        if [ "${status}" -eq 202 ]; then
            printf "\n\e[0;36mDeployment in progress ...\e[0m\n\n"
            sleep 5
            continue
        fi
        if [ "${status}" -eq 200 ]; then
            printf "\n\e[1;32mDeployment succeeded\e[0m\n\n"
            exit 0
        fi
        printf "\n\e[1;31mDeployment failed\e[0m\n\n"
        exit 1
    done
fi
