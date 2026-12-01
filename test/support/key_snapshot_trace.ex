defmodule Waarn.KeySnapshotTrace do
  use GenServer

  alias Waarn.{KeySnapshotManifest, KeySnapshotPeers}

  def start do
    GenServer.start(__MODULE__, :ok, name: __MODULE__)
  end

  def events do
    GenServer.call(__MODULE__, :events)
  end

  def stop do
    if Process.whereis(__MODULE__) do
      GenServer.stop(__MODULE__)
    end

    :ok
  end

  def forward(trace, recipient) do
    send(recipient, trace)
    recipient
  end

  @impl true
  def init(:ok) do
    Code.ensure_loaded!(:erpc)
    Code.ensure_loaded!(KeySnapshotPeers)
    Code.ensure_loaded!(KeySnapshotManifest)

    {:ok, _} = :dbg.tracer(:process, {&__MODULE__.forward/2, self()})

    {:ok, [{:matched, _, 1} | _]} =
      :dbg.tp(:erpc, :call, 5, [{[:_, KeySnapshotPeers, :chunk, :_, :_], [], [{:return_trace}]}])

    {:ok, [{:matched, _, 1} | _]} =
      :dbg.tp(KeySnapshotManifest, :verify_chunk, 3, [{:_, [], [{:return_trace}]}])

    {:ok, _} = :dbg.p(:all, :call)

    {:ok, %{pending_chunks: %{}, chunks: [], pending_verifications: %{}, verifications: []}}
  end

  @impl true
  def handle_call(:events, _from, state) do
    {:reply,
     %{
       chunks: Enum.reverse(state.chunks),
       verifications: Enum.reverse(state.verifications)
     }, state}
  end

  @impl true
  def handle_info(
        {:trace, pid, :call,
         {:erpc, :call, [peer, KeySnapshotPeers, :chunk, [manifest, index], _]}},
        state
      ) do
    pending = Map.put(state.pending_chunks, pid, {peer, manifest.revision, index})
    {:noreply, %{state | pending_chunks: pending}}
  end

  def handle_info({:trace, pid, :return_from, {:erpc, :call, 5}, result}, state) do
    case Map.pop(state.pending_chunks, pid) do
      {{peer, revision, index}, pending} ->
        status = if match?({:ok, bytes} when is_binary(bytes), result), do: :ok, else: result

        {:noreply,
         %{
           state
           | pending_chunks: pending,
             chunks: [{peer, revision, index, status} | state.chunks]
         }}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:trace, pid, :call, {KeySnapshotManifest, :verify_chunk, [manifest, index, _]}},
        state
      ) do
    pending = Map.put(state.pending_verifications, pid, {manifest.revision, index})
    {:noreply, %{state | pending_verifications: pending}}
  end

  def handle_info(
        {:trace, pid, :return_from, {KeySnapshotManifest, :verify_chunk, 3}, result},
        state
      ) do
    case Map.pop(state.pending_verifications, pid) do
      {{revision, index}, pending} ->
        {:noreply,
         %{
           state
           | pending_verifications: pending,
             verifications: [{revision, index, result} | state.verifications]
         }}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, _state) do
    :dbg.stop()
    :ok
  end
end
