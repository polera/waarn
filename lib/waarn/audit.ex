defmodule Waarn.Audit do
  require Logger

  def log(action, metadata \\ %{}) when is_binary(action) and is_map(metadata) do
    Logger.info(
      "audit action=#{action} #{format_meta(metadata)}",
      audit: true,
      audit_action: action
    )
  end

  def warn(action, metadata \\ %{}) when is_binary(action) and is_map(metadata) do
    Logger.warning(
      "audit action=#{action} #{format_meta(metadata)}",
      audit: true,
      audit_action: action
    )
  end

  defp format_meta(metadata) do
    metadata
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{sanitize(v)}" end)
  end

  defp sanitize(val) do
    val
    |> to_string()
    |> String.replace(~r/[\r\n\t]+/, " ")
    |> String.slice(0, 128)
  end
end
