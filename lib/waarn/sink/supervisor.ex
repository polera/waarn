defmodule Waarn.Sink.Supervisor do
  use Supervisor

  require Logger

  alias Waarn.Config
  alias Waarn.Sink.Worker

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Waarn.Sink.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: Waarn.Sink.WorkerSupervisor},
      %{
        id: :reconcile_sinks_on_boot,
        start: {Task, :start_link, [fn -> reconcile(Config.sinks()) end]},
        restart: :transient
      }
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  def reconcile(sinks) when is_list(sinks) do
    if Process.whereis(Waarn.Sink.WorkerSupervisor) != nil and
         Process.whereis(Waarn.Sink.Registry) != nil do
      desired =
        sinks
        |> Enum.filter(& &1.enabled)
        |> Map.new(&{&1.name, &1})

      running = running_workers()

      Enum.each(running, fn {name, pid} ->
        case Map.fetch(desired, name) do
          :error ->
            stop_worker(pid)

          {:ok, desired_cfg} ->
            if Worker.current_config(pid) != desired_cfg do
              stop_worker(pid)
              start_worker(desired_cfg)
            end
        end
      end)

      Enum.each(desired, fn {name, cfg} ->
        unless Map.has_key?(running, name) do
          start_worker(cfg)
        end
      end)
    end

    :ok
  end

  def worker_status(name) when is_binary(name) do
    if Process.whereis(Waarn.Sink.Registry) != nil do
      Worker.status(name)
    else
      stopped_status()
    end
  end

  def all_statuses do
    Config.sinks()
    |> Map.new(fn sink -> {sink.name, worker_status(sink.name)} end)
  end

  def flush_all do
    if Process.whereis(Waarn.Sink.Registry) != nil do
      running_workers()
      |> Enum.each(fn {name, _pid} -> Worker.flush_now(name) end)
    end

    :ok
  end

  defp running_workers do
    Registry.select(Waarn.Sink.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  defp start_worker(config) do
    case DynamicSupervisor.start_child(Waarn.Sink.WorkerSupervisor, {Worker, config}) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      {:error, reason} ->
        Logger.warning("failed to start sink worker #{config.name}: #{inspect(reason)}")
        :ok
    end
  end

  defp stop_worker(pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(Waarn.Sink.WorkerSupervisor, pid)
    :ok
  end

  defp stopped_status do
    %{
      status: :stopped,
      buffer_events: 0,
      buffer_bytes: 0,
      published_count: 0,
      dropped_count: 0,
      failed_count: 0,
      last_error: nil
    }
  end
end
