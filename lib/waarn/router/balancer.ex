defmodule Waarn.Router.Balancer do
  alias Waarn.Router.DeploymentTracker

  def order_deployments(model_name, deployments, strategy) do
    healthy = Enum.reject(deployments, &DeploymentTracker.in_cooldown?(&1.id))
    candidates = if healthy == [], do: deployments, else: healthy

    candidates
    |> Enum.group_by(&Map.get(&1, :priority, 0))
    |> Enum.sort_by(fn {priority, _} -> priority end)
    |> Enum.flat_map(fn {_priority, group} ->
      order_group(model_name, group, strategy)
    end)
  end

  defp order_group(_model_name, [single], _strategy), do: [single]

  defp order_group(model_name, group, :round_robin) do
    count = length(group)
    offset = rem(DeploymentTracker.next_rr_index(model_name), count)
    {head, tail} = Enum.split(group, offset)
    tail ++ head
  end

  defp order_group(_model_name, group, :least_latency) do
    Enum.sort_by(group, fn d -> DeploymentTracker.latency(d.id) end)
  end

  defp order_group(_model_name, group, :weighted) do
    weighted_order(group, [])
  end

  defp weighted_order([], acc), do: Enum.reverse(acc)

  defp weighted_order(remaining, acc) do
    total = Enum.reduce(remaining, 0, fn d, sum -> sum + max(Map.get(d, :weight, 1), 1) end)
    pick = :rand.uniform(total)
    chosen = select_by_weight(remaining, pick)
    weighted_order(List.delete(remaining, chosen), [chosen | acc])
  end

  defp select_by_weight([last], _pick), do: last

  defp select_by_weight([head | tail], pick) do
    weight = max(Map.get(head, :weight, 1), 1)

    if pick <= weight do
      head
    else
      select_by_weight(tail, pick - weight)
    end
  end
end
