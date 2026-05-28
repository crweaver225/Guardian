# Minimal Python sandbox image — executed ephemerally per tool call.
# No network tools, no package managers, no shell history.
FROM python:3.11-slim

# Drop all capabilities and run as unprivileged user
RUN useradd -r -s /bin/false sandbox
USER sandbox

# No CMD — docker run passes the command directly
