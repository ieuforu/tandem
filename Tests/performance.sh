#!/bin/bash
# Retain the original local replay command.
exec bash "$(dirname "$0")/history.sh" "$@"
