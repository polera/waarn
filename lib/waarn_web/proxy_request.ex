defmodule WaarnWeb.ProxyRequest do
  import Plug.Conn, only: [get_req_header: 2, get_resp_header: 2]

  @harness_names %{
    "opencode" => "OpenCode",
    "pi" => "Pi",
    "pi-coding-agent" => "Pi",
    "claude-cli" => "Claude Code",
    "codex_cli_rs" => "Codex CLI",
    "codex_vscode" => "Codex VS Code",
    "charm-crush" => "Crush"
  }
  @user_agent ~r/\A(?<product>[a-z][a-z0-9_-]*)(?:\/v?(?<version>[0-9][a-z0-9.+-]{0,63}))?(?=\s|\z)/i
  @opencode_user_agent ~r/\Aopencode\/[a-z0-9._-]{1,32}\/(?<version>[0-9][a-z0-9.+-]{0,63})\/[a-z0-9._-]{1,32}(?=\s|\z)/i

  def opts(conn, api_surface \\ :unspecified) do
    {harness, version} = detect_harness(get_req_header(conn, "user-agent"))

    [
      principal: conn.assigns[:waarn_principal],
      request_id: List.first(get_resp_header(conn, "x-request-id")),
      agent_harness: harness,
      agent_version: version,
      api_surface: api_surface
    ]
  end

  defp detect_harness([user_agent]) do
    case Regex.named_captures(@opencode_user_agent, user_agent) do
      %{"version" => version} -> {"OpenCode", version}
      _ -> detect_product(user_agent)
    end
  end

  defp detect_harness(_), do: {nil, nil}

  defp detect_product(user_agent) do
    with %{"product" => product, "version" => version} <-
           Regex.named_captures(@user_agent, user_agent),
         {:ok, harness} <- Map.fetch(@harness_names, String.downcase(product)) do
      {harness, if(version != "", do: version)}
    else
      _ -> {nil, nil}
    end
  end
end
