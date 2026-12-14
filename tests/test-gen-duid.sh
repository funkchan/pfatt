#!/bin/sh
set -eu

script="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)/bin/gen-duid.sh"

check_identifier() {
    name=$1
    input=$2
    expected=$3

    if ! output=$(printf '%s' "$input" | sh "$script" 2>&1); then
        printf 'FAIL: %s exited unsuccessfully\n%s\n' "$name" "$output" >&2
        exit 1
    fi
    case $output in
        *"Identifier: $expected

Step 2)"*) printf 'PASS: %s\n' "$name" ;;
        *) printf 'FAIL: %s produced an unexpected identifier\n%s\n' "$name" "$output" >&2; exit 1 ;;
    esac
}

check_eof() {
    name=$1
    input=$2
    expected=$3

    if output=$(printf '%s' "$input" | sh "$script" 2>&1); then
        printf 'FAIL: %s succeeded with incomplete input\n' "$name" >&2
        exit 1
    fi
    case $output in
        *"$expected"*) ;;
        *) printf 'FAIL: %s did not report the missing input\n%s\n' "$name" "$output" >&2; exit 1 ;;
    esac
    case $output in
        *"Identifier:"*) printf 'FAIL: %s generated an identifier\n' "$name" >&2; exit 1 ;;
    esac
    printf 'PASS: %s\n' "$name"
}

check_identifier 'Pace identifier' '1
TEST123
' '30:30:44:30:39:45:2d:54:45:53:54:31:32:33'
check_identifier 'Arris identifier after invalid selection' '3
2
TEST123
' '30:30:31:45:34:36:2d:54:45:53:54:31:32:33'
check_identifier 'literal backslash in serial' '1
A\B
' '30:30:44:30:39:45:2d:41:5c:42'
check_identifier 'byte values are zero-padded' "$(printf '2\nA\001B')
" '30:30:31:45:34:36:2d:41:01:42'
check_eof 'missing manufacturer' '' 'Manufacturer is required.'
check_eof 'missing serial' '1
' 'Serial number is required.'
