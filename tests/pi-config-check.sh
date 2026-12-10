#!/usr/bin/env bash
# Checks the tracked pi configuration, not behavior: both Bash entry points use
# the adapter, and the MCP key resolves from pass only at connection. It reads
# the working-tree files, so a local edit to them fails here, under
# `make check`, and leaves `make test` on fixtures.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
settings="$repo/.config/pi/agent/settings.json"
models_config="$repo/.config/pi/agent/models.json"
mcp_config="$repo/.config/pi/agent/mcp.json"

python3 - "$settings" "$models_config" "$mcp_config" <<'PY'
import json
import sys

settings = json.load(open(sys.argv[1], encoding="utf-8"))
assert settings.get("shellPath") == "~/.local/scripts/pi-bash"
models = settings.get("enabledModels", [])
assert not any("gpt-5.6" in model for model in models)
assert settings["piClaudePermissions"]["planModeAllowedMcpServers"] == ["asta-mcp"]
model_config = json.load(open(sys.argv[2], encoding="utf-8"))
assert "gpt-5.6" not in json.dumps(model_config)
mcp_config = json.load(open(sys.argv[3], encoding="utf-8"))
assert set(mcp_config["mcpServers"]) == {"asta-mcp"}
assert mcp_config["mcpServers"]["asta-mcp"]["headers"]["x-api-key"] == "!pass show asta-mcp"
PY
