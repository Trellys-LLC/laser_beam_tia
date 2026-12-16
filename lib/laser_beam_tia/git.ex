defmodule LaserBeamTia.Git do
  @moduledoc false

  alias LaserBeamTia.Identifiers

  @chunk_size 64
  @read_timeout_ms 15_000

  @doc "Returns the canonical Git repository root for `cwd`, or `nil` if unavailable."
  @spec root(String.t()) :: String.t() | nil
  def root(cwd \\ File.cwd!()) do
    case run_git(["rev-parse", "--show-toplevel"], cwd) do
      {:ok, out} -> out |> String.trim() |> Identifiers.canonical_path()
      {:error, _} -> nil
    end
  end

  @doc "Returns the current `HEAD` commit SHA, or `nil` if unavailable."
  @spec head_sha(String.t()) :: String.t() | nil
  def head_sha(cwd \\ File.cwd!()) do
    case run_git(["rev-parse", "HEAD"], cwd) do
      {:ok, out} -> String.trim(out)
      {:error, _} -> nil
    end
  end

  @doc """
  Detects the default base git ref for `cwd`: checks `origin/HEAD`, then `origin/main`,
  `origin/master`, and finally falls back to `HEAD` (for brand-new local repos with no remote).
  """
  @spec default_base_ref(String.t()) :: String.t()
  def default_base_ref(cwd \\ File.cwd!()) do
    case run_git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], cwd) do
      {:ok, ref} ->
        String.trim(ref)

      {:error, _} ->
        Enum.find(["origin/main", "origin/master", "HEAD"], "HEAD", fn candidate ->
          match?({:ok, _}, verify_ref(cwd, candidate))
        end)
    end
  end

  @doc "Resolves the merge-base commit SHA of `base` and `head`, or falls back to `base`."
  @spec merge_base(String.t(), String.t(), String.t()) :: String.t()
  def merge_base(cwd, base, head) when is_binary(base) and is_binary(head) do
    with :ok <- validate_ref(base),
         :ok <- validate_ref(head),
         {:ok, out} <- run_git(["merge-base", base, head], cwd) do
      String.trim(out)
    else
      _ -> base
    end
  end

  @doc """
  Lists changed files between `base` and `head` (or working tree + untracked files when
  `working_tree?` is `true`). Never merges stderr into stdout so Git warnings cannot corrupt
  NUL-delimited filenames, and validates refs against option injection.
  """
  @spec changed_files(String.t(), String.t(), String.t() | nil, boolean()) ::
          {:ok, [String.t()]} | {:fallback, String.t()}
  def changed_files(cwd, base, head, working_tree?) do
    with :ok <- validate_ref(base),
         :ok <- if(working_tree?, do: :ok, else: validate_ref(head)),
         {:ok, _sha} <- verify_ref(cwd, base),
         {:ok, _sha} <- if(working_tree?, do: {:ok, :wt}, else: verify_ref(cwd, head)) do
      do_changed_files(cwd, base, head, working_tree?)
    else
      {:error, reason} -> {:fallback, reason}
    end
  end

  defp do_changed_files(cwd, base, _head, true) do
    with {:ok, diff_out} <-
           run_git(["diff", "--name-only", "--no-renames", "-z", base, "--"], cwd),
         {:ok, untracked_out} <-
           run_git(["ls-files", "--others", "--exclude-standard", "-z"], cwd) do
      files =
        (split_nul(diff_out) ++ split_nul(untracked_out))
        |> Identifiers.sort_uniq()

      {:ok, files}
    else
      {:error, reason} -> {:fallback, "git working-tree diff failed: #{reason}"}
    end
  end

  defp do_changed_files(cwd, base, head, false) do
    case run_git(["diff", "--name-only", "--no-renames", "-z", "#{base}...#{head}", "--"], cwd) do
      {:ok, diff_out} ->
        {:ok, diff_out |> split_nul() |> Identifiers.sort_uniq()}

      {:error, reason} ->
        {:fallback, "git diff #{base}...#{head} failed: #{reason}"}
    end
  end

  @doc """
  Reads many git object specs (`\"<ref>:<path>\"`) in a single NUL-delimited `git cat-file
  --batch -Z` subprocess, chunked to avoid OS pipe deadlocks and immune to newlines in filenames.
  Returns a map of `spec => {:ok, binary} | :missing`.
  """
  @spec batch_read_blobs([String.t()], String.t()) :: %{String.t() => {:ok, binary()} | :missing}
  def batch_read_blobs([], _cwd), do: %{}

  def batch_read_blobs(specs, cwd) when is_list(specs) and is_binary(cwd) do
    unique_specs = Enum.uniq(specs)

    with git_exe when is_binary(git_exe) <- System.find_executable("git"),
         true <- File.dir?(cwd) do
      open_and_read_blobs(git_exe, unique_specs, cwd)
    else
      _ -> Map.new(unique_specs, &{&1, :missing})
    end
  end

  defp open_and_read_blobs(git_exe, unique_specs, cwd) do
    port =
      Port.open({:spawn_executable, git_exe}, [
        :binary,
        :eof,
        :hide,
        {:cd, String.to_charlist(cwd)},
        {:args, ["cat-file", "--batch", "-Z"]}
      ])

    try do
      {results, _buf, _alive} =
        unique_specs
        |> Enum.chunk_every(@chunk_size)
        |> Enum.reduce({%{}, <<>>, true}, fn chunk, {acc, buf, alive} ->
          read_chunk(port, chunk, acc, buf, alive)
        end)

      results
    after
      safe_close_port(port)
      flush_port(port)
    end
  end

  defp read_chunk(_port, chunk, acc, buf, false) do
    missing = Map.new(chunk, &{&1, :missing})
    {Map.merge(acc, missing), buf, false}
  end

  defp read_chunk(port, chunk, acc, buf, true) do
    payload = Enum.map(chunk, &[&1, 0])

    if send_port_command(port, payload) do
      Enum.reduce(chunk, {acc, buf, true}, fn spec, {inner_acc, inner_buf, ok} ->
        read_one_spec(port, spec, inner_acc, inner_buf, ok)
      end)
    else
      missing = Map.new(chunk, &{&1, :missing})
      {Map.merge(acc, missing), buf, false}
    end
  end

  defp read_one_spec(_port, spec, acc, buf, false), do: {Map.put(acc, spec, :missing), buf, false}

  defp read_one_spec(port, spec, acc, buf, true) do
    case read_entry(port, buf) do
      {:ok, content, next_buf} -> {Map.put(acc, spec, {:ok, content}), next_buf, true}
      {:missing, next_buf} -> {Map.put(acc, spec, :missing), next_buf, true}
      :eof -> {Map.put(acc, spec, :missing), <<>>, false}
    end
  end

  defp read_entry(port, buf) do
    case read_nul_record(port, buf) do
      {:ok, header, rest} -> parse_batch_header(port, header, rest)
      :eof -> :eof
    end
  end

  defp parse_batch_header(port, header, rest) do
    case String.split(header, " ") do
      [_sha, type, size_str] ->
        case Integer.parse(size_str) do
          {size, ""} when size >= 0 -> read_entry_body(port, type, size, rest)
          _ -> {:missing, rest}
        end

      _ ->
        {:missing, rest}
    end
  end

  defp read_entry_body(port, type, size, rest) do
    # In `-Z` mode each object payload is terminated by a single NUL byte (`size + 1`).
    case read_exact(port, rest, size + 1) do
      {:ok, <<content::binary-size(^size), _nul::binary-size(1)>>, next_buf} ->
        if type == "blob", do: {:ok, content, next_buf}, else: {:missing, next_buf}

      :eof ->
        :eof
    end
  end

  defp read_nul_record(port, buf) do
    case :binary.split(buf, <<0>>) do
      [record, rest] ->
        {:ok, record, rest}

      [_incomplete] ->
        case recv_chunk(port) do
          {:ok, chunk} -> read_nul_record(port, buf <> chunk)
          :eof -> :eof
        end
    end
  end

  defp read_exact(_port, buf, needed) when byte_size(buf) >= needed do
    <<head::binary-size(^needed), rest::binary>> = buf
    {:ok, head, rest}
  end

  defp read_exact(port, buf, needed) do
    collect_exact(port, [buf], byte_size(buf), needed)
  end

  defp collect_exact(_port, chunks, total, needed) when total >= needed do
    joined = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    <<head::binary-size(^needed), rest::binary>> = joined
    {:ok, head, rest}
  end

  defp collect_exact(port, chunks, total, needed) do
    case recv_chunk(port) do
      {:ok, chunk} -> collect_exact(port, [chunk | chunks], total + byte_size(chunk), needed)
      :eof -> :eof
    end
  end

  defp recv_chunk(port) do
    receive do
      {^port, {:data, chunk}} -> {:ok, chunk}
      {^port, :eof} -> :eof
    after
      @read_timeout_ms -> :eof
    end
  end

  defp send_port_command(port, payload) do
    Port.command(port, payload)
    true
  rescue
    ArgumentError -> false
  end

  defp safe_close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  defp validate_ref(ref) when is_binary(ref) and ref != "" do
    cond do
      String.starts_with?(ref, "-") ->
        {:error, "invalid git ref starting with '-': #{ref}"}

      String.contains?(ref, <<0>>) or String.contains?(ref, "\n") ->
        {:error, "invalid git ref containing control character"}

      true ->
        :ok
    end
  end

  defp validate_ref(other), do: {:error, "invalid git ref: #{inspect(other)}"}

  defp verify_ref(cwd, ref) do
    case run_git(["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"], cwd) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      {:error, reason} -> {:error, "git ref #{ref} not resolvable (#{reason})"}
    end
  end

  defp run_git(args, cwd) do
    with git_exe when is_binary(git_exe) <- System.find_executable("git"),
         true <- File.dir?(cwd) do
      case System.cmd(git_exe, args, cd: cwd, stderr_to_stdout: false) do
        {out, 0} -> {:ok, out}
        {_out, code} -> {:error, "exit #{code}"}
      end
    else
      nil -> {:error, "git executable not found"}
      false -> {:error, "working directory does not exist: #{cwd}"}
    end
  rescue
    error in [ErlangError] -> {:error, inspect(error.original)}
  end

  defp split_nul(raw), do: String.split(raw, <<0>>, trim: true)
end
