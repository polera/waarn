defmodule Waarn.KeySnapshotFetch do
  alias Waarn.KeySnapshotManifest, as: Manifest

  def fetch(%Manifest{} = manifest, peers, fetch_peer, fetch_source, opts \\ []) do
    peers = peers |> Enum.uniq() |> List.to_tuple()
    count = Manifest.count(manifest)

    if count == 0 do
      {:ok, []}
    else
      0..(count - 1)
      |> Task.async_stream(
        fn index ->
          fetch_chunk(manifest, index, peers, fetch_peer, fetch_source, opts)
        end,
        max_concurrency: Keyword.get(opts, :max_concurrency, 4),
        timeout: Keyword.get(opts, :chunk_timeout, 5_000),
        on_timeout: :kill_task
      )
      |> Enum.reduce_while({:ok, []}, fn
        {:ok, {:ok, bytes}}, {:ok, chunks} -> {:cont, {:ok, [bytes | chunks]}}
        {:ok, {:error, _} = error}, _ -> {:halt, error}
        {:exit, reason}, _ -> {:halt, {:error, {:chunk_task_failed, reason}}}
      end)
      |> case do
        {:ok, chunks} -> {:ok, Enum.reverse(chunks)}
        error -> error
      end
    end
  end

  defp fetch_chunk(manifest, index, peers, fetch_peer, fetch_source, opts) do
    result =
      if tuple_size(peers) == 0 do
        :error
      else
        peer = elem(peers, rem(index, tuple_size(peers)))
        caller = self()
        timeout = Keyword.get(opts, :peer_timeout, 1_000)

        {pid, ref} =
          spawn_monitor(fn ->
            send(
              caller,
              {__MODULE__, self(), request(fn -> fetch_peer.(peer, manifest, index) end)}
            )
          end)

        receive do
          {__MODULE__, ^pid, response} ->
            Process.demonitor(ref, [:flush])
            verified(manifest, index, response)

          {:DOWN, ^ref, :process, ^pid, _reason} ->
            :error
        after
          timeout ->
            Process.exit(pid, :kill)

            receive do
              {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
            after
              0 -> :ok
            end

            :error
        end
      end

    case result do
      {:ok, _} = valid ->
        valid

      _ ->
        case verified(manifest, index, request(fn -> fetch_source.(manifest, index) end)) do
          {:ok, _} = valid -> valid
          :error -> {:error, {:chunk_unavailable, index}}
        end
    end
  end

  defp request(fun) do
    fun.()
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp verified(manifest, index, {:ok, bytes}) do
    case Manifest.verify_chunk(manifest, index, bytes) do
      :ok -> {:ok, bytes}
      {:error, _} -> :error
    end
  end

  defp verified(_, _, _), do: :error
end
