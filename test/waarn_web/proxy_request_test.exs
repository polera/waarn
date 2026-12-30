defmodule WaarnWeb.ProxyRequestTest do
  use ExUnit.Case, async: true

  alias WaarnWeb.ProxyRequest

  test "recognizes harness product tokens and keeps only their version" do
    for {user_agent, harness, version} <- [
          {"claude-cli/2.1.0 (external, cli)", "Claude Code", "2.1.0"},
          {"charm-crush/1.2.1 (https://charm.land/crush)", "Crush", "1.2.1"},
          {"Charm-Crush/v1.2.1 (https://charm.land/crush)", "Crush", "1.2.1"},
          {"Charm-Crush/v1.2.1-beta.1", "Crush", "1.2.1-beta.1"},
          {"Charm-Crush/v1.2.1<script>", nil, nil},
          {"codex_cli_rs/0.94.0-alpha.1 (Mac OS 15.2.0)", "Codex CLI", "0.94.0-alpha.1"},
          {"codex_vscode/0.94.0", "Codex VS Code", "0.94.0"},
          {"OpenCode project agent", "OpenCode", nil},
          {"opencode/latest/2.2.7/cli", "OpenCode", "2.2.7"},
          {"opencode/beta/2.3.0-beta.1/desktop", "OpenCode", "2.3.0-beta.1"},
          {"opencode/latest/2.2.7/cli<script>", nil, nil},
          {"pi/1.7.0 (darwin arm64)", "Pi", "1.7.0"},
          {"pi-coding-agent", "Pi", nil},
          {"OpenAI/Python 2.1.0 opencode/1.2.3", nil, nil},
          {"opencode/1.2.3<script>", nil, nil},
          {nil, nil, nil}
        ] do
      conn = Plug.Test.conn(:post, "/v1/chat/completions")

      conn =
        if user_agent, do: Plug.Conn.put_req_header(conn, "user-agent", user_agent), else: conn

      opts = ProxyRequest.opts(conn)

      assert opts[:agent_harness] == harness
      assert opts[:agent_version] == version
    end
  end
end
