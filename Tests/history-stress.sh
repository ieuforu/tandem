#!/bin/bash
# Preserve the original timeline benchmark without resize or WebKit work.
exec bash "$(dirname "$0")/lab.sh" --baseline
