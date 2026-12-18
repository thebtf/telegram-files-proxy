#!/bin/sh
# Run the suite on the exact candidate that will be published.
set -eu
if [ "$#" -eq 0 ]; then
    docker build --pull -t tfp-test .
    set -- tfp-test
fi
exec python3 "$(dirname "$0")/test.py" "$1"
