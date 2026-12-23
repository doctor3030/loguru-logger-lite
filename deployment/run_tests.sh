#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
utils="$root/tests/utils"
python="$root/.venv/bin/python"
compose=(sudo docker compose --project-name loguru-logger-lite-tests
         --env-file .env_development --file docker-compose.yml)
child_pid=
start_attempted=0

# Wait for each stage without letting it consume the answer to the final prompt.
run_stage() {
    local status=0
    "$@" </dev/null &
    child_pid=$!
    wait "$child_pid" || status=$?
    child_pid=
    return "$status"
}

finish() {
    local status=$? answer
    trap - EXIT
    trap '' INT TERM HUP

    # A signal can interrupt wait while its child is still running.
    if [[ -n "$child_pid" ]]; then
        kill -TERM "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
    fi

    if (( status != 0 )); then
        printf '\nTest run ended with exit code %d.\n' "$status" >&2
    fi
    while true; do
        printf 'Stop the Kafka test environment? [Y/n] ' >&2
        if ! read -r answer; then
            if (( ! start_attempted )); then
                printf 'No input. Leaving the existing environment unchanged.\n' >&2
                break
            fi
            printf 'No input. Stopping the test environment.\n' >&2
            answer=y
        fi
        case "${answer,,}" in
            y|yes|'')
                if ! (cd -- "$utils" && "${compose[@]}" down); then
                    printf 'Failed to stop the Kafka test environment.\n' >&2
                    if (( status == 0 )); then status=1; fi
                fi
                break
                ;;
            n|no)
                printf 'To stop the test environment later, run\n  cd %q &&' "$utils"
                printf ' %q' "${compose[@]}" down
                printf '\n'
                break
                ;;
            *) printf 'Please enter y or n.\n' >&2 ;;
        esac
    done
    exit "$status"
}

trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [[ ! -x "$python" ]]; then
    printf 'Missing project interpreter at %s\n' "$python" >&2
    exit 1
fi

# Compose uses PWD for its Kafka data directory. Read the resolved port without sourcing the env file.
cd -- "$utils"
KAFKA_PORT_EXTERNAL=$("${compose[@]}" config --environment | awk -F= '$1 == "KAFKA_PORT_EXTERNAL" {print $2}')
if [[ ! "$KAFKA_PORT_EXTERNAL" =~ ^[0-9]+$ ]]; then
    printf 'Missing or invalid KAFKA_PORT_EXTERNAL.\n' >&2
    exit 1
fi
export KAFKA_PORT_EXTERNAL

printf 'Starting the Kafka test environment...\n'
start_attempted=1
run_stage "${compose[@]}" up --detach --wait --wait-timeout 60

# A running container may still be creating the topic or electing partition leaders.
printf 'Waiting up to 90 seconds for test_topic on 127.0.0.1:%s...\n' "$KAFKA_PORT_EXTERNAL"
run_stage timeout --kill-after=5s 90s "$python" -I -B -c '
import sys
import time
from kafka import KafkaConsumer, TopicPartition
from kafka.errors import KafkaError

while True:
    try:
        with KafkaConsumer(
            bootstrap_servers=[f"127.0.0.1:{sys.argv[1]}"],
            bootstrap_timeout_ms=2000, request_timeout_ms=4000,
            group_id=None, enable_auto_commit=False, allow_auto_create_topics=False,
        ) as consumer:
            partitions = [TopicPartition("test_topic", p) for p in consumer.partitions_for_topic("test_topic")]
            if partitions and len(consumer.end_offsets(partitions, timeout_ms=3000)) == len(partitions):
                break
    except (KafkaError, OSError):
        pass
    time.sleep(1)
' "$KAFKA_PORT_EXTERNAL"

# With host networking, the configured port could belong to another broker.
if ! "${compose[@]}" ps --status running --services kafka | grep -Fxq kafka; then
    printf 'The Kafka container for this test environment is not running.\n' >&2
    exit 1
fi

cd -- "$root"
printf 'Running tests/test_logger.py...\n'
run_stage "$python" -B -m unittest discover -s tests -p test_logger.py -v
