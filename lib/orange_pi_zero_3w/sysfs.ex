defmodule OrangePiZero3W.Sysfs do
  @moduledoc false

  import Bitwise

  @default_sysfs "/sys"
  @default_proc "/proc"
  @max_read_bytes 65_536

  @spec sysfs_root(keyword()) :: String.t()
  def sysfs_root(opts \\ []) do
    resolve_root(opts, :sysfs_root, @default_sysfs)
  end

  @spec proc_root(keyword()) :: String.t()
  def proc_root(opts \\ []) do
    resolve_root(opts, :proc_root, @default_proc)
  end

  @spec valid_root?(term()) :: boolean()
  def valid_root?(path) when is_binary(path) do
    path != "" and not String.contains?(path, <<0>>)
  end

  def valid_root?(_), do: false

  @spec valid_segment?(term()) :: boolean()
  def valid_segment?(seg) when is_binary(seg) do
    seg != "" and
      seg != "." and
      seg != ".." and
      not String.contains?(seg, "/") and
      not String.contains?(seg, "\\") and
      not String.contains?(seg, <<0>>)
  end

  def valid_segment?(_), do: false

  @spec read_bounded(Path.t(), pos_integer()) ::
          {:ok, binary()} | {:error, File.posix() | :too_large | :invalid_file_type}
  def read_bounded(path, max_bytes \\ @max_read_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        do_read_bounded(path, max_bytes)

      {:ok, _other} ->
        {:error, :invalid_file_type}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec read_trimmed(Path.t()) ::
          {:ok, String.t()} | {:error, File.posix() | :too_large | :invalid_file_type}
  def read_trimmed(path) do
    with {:ok, raw} <- read_bounded(path) do
      cleaned =
        raw
        |> String.trim()
        |> String.trim_trailing(<<0>>)
        |> String.trim()

      {:ok, cleaned}
    end
  end

  @spec read_integer(Path.t()) ::
          {:ok, integer()}
          | {:error, File.posix() | :too_large | :invalid_file_type | :invalid_format}
  def read_integer(path) do
    with {:ok, text} <- read_trimmed(path) do
      case Integer.parse(text) do
        {value, ""} -> {:ok, value}
        _ -> {:error, :invalid_format}
      end
    end
  end

  @spec read_int_list(Path.t()) ::
          {:ok, [integer()]}
          | {:error, File.posix() | :too_large | :invalid_file_type | :invalid_format}
  def read_int_list(path) do
    with {:ok, text} <- read_trimmed(path) do
      parts = String.split(text, ~r/\s+/, trim: true)

      Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
        case Integer.parse(part) do
          {value, ""} -> {:cont, {:ok, [value | acc]}}
          _ -> {:halt, {:error, :invalid_format}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end
  end

  @spec write_value(Path.t(), String.t() | integer()) ::
          :ok | {:error, File.posix() | :invalid_argument | :symlink_rejected}
  def write_value(path, value) when is_integer(value) do
    write_value(path, Integer.to_string(value))
  end

  def write_value(path, value) when is_binary(value) do
    cond do
      String.contains?(value, ["\n", "\r", <<0>>]) ->
        {:error, :invalid_argument}

      true ->
        case File.lstat(path) do
          {:ok, %File.Stat{type: :symlink}} ->
            {:error, :symlink_rejected}

          {:ok, %File.Stat{type: :regular}} ->
            do_write_raw(path, value <> "\n")

          {:ok, _other} ->
            {:error, :invalid_argument}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec executable_regular_file?(Path.t()) ::
          :ok | {:error, :enoent | :eacces | :invalid_argument}
  def executable_regular_file?(path) when is_binary(path) do
    if String.contains?(path, <<0>>) or path == "" do
      {:error, :invalid_argument}
    else
      case File.stat(path) do
        {:ok, %File.Stat{type: :regular, mode: mode}} when (mode &&& 0o111) != 0 ->
          :ok

        {:ok, %File.Stat{type: :regular}} ->
          {:error, :eacces}

        {:ok, _other} ->
          {:error, :eacces}

        {:error, :enoent} ->
          {:error, :enoent}

        {:error, _other} ->
          {:error, :eacces}
      end
    end
  end

  def executable_regular_file?(_), do: {:error, :invalid_argument}

  @spec list_indexed(Path.t(), String.t()) :: [Path.t()]
  def list_indexed(dir, prefix) do
    pattern = Regex.compile!("^" <> Regex.escape(prefix) <> "\\d+$")

    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&Regex.match?(pattern, &1))
        |> Enum.sort_by(&natural_sort_key/1)
        |> Enum.map(&Path.join(dir, &1))

      {:error, _} ->
        []
    end
  end

  @spec find_hwmon(keyword(), (String.t() -> boolean())) ::
          {:ok, {String.t(), Path.t(), String.t()}} | {:error, :enoent}
  def find_hwmon(opts, predicate) when is_function(predicate, 1) do
    base = Path.join([sysfs_root(opts), "class", "hwmon"])

    base
    |> list_indexed("hwmon")
    |> Enum.find_value({:error, :enoent}, fn path ->
      case read_trimmed(Path.join(path, "name")) do
        {:ok, name} ->
          if predicate.(name), do: {:ok, {Path.basename(path), path, name}}

        _ ->
          nil
      end
    end)
  end

  @spec resolve_real_path(Path.t(), non_neg_integer()) :: Path.t()
  def resolve_real_path(path, max_hops \\ 40) do
    do_resolve_real_path(Path.expand(path), max_hops)
  end

  @spec natural_sort_key(String.t()) :: {String.t(), integer()}
  def natural_sort_key(name) do
    case Regex.run(~r/^(.*?)(\d+)$/, name) do
      [_, prefix, digits] -> {prefix, String.to_integer(digits)}
      _ -> {name, -1}
    end
  end

  defp resolve_root(opts, key, default) when is_list(opts) do
    case Keyword.get(opts, key, default) do
      path when is_binary(path) ->
        if valid_root?(path),
          do: path,
          else: raise(ArgumentError, "invalid #{key}: #{inspect(path)}")

      other ->
        raise ArgumentError, "invalid #{key}: #{inspect(other)}"
    end
  end

  defp do_read_bounded(path, max_bytes) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          read_chunks(fd, max_bytes + 1, [])
        after
          _ = :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_chunks(fd, remaining, acc) do
    case :file.read(fd, remaining) do
      {:ok, data} ->
        len = byte_size(data)

        if len >= remaining do
          {:error, :too_large}
        else
          read_chunks(fd, remaining - len, [data | acc])
        end

      :eof ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_write_raw(path, data) do
    case :file.open(path, [:write, :raw, :binary]) do
      {:ok, fd} ->
        try do
          :file.write(fd, data)
        after
          _ = :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_resolve_real_path(path, 0), do: path

  defp do_resolve_real_path(path, hops_left) do
    case File.read_link(path) do
      {:ok, target} ->
        next =
          if Path.type(target) == :absolute do
            Path.expand(target)
          else
            Path.expand(target, Path.dirname(path))
          end

        do_resolve_real_path(next, hops_left - 1)

      {:error, _} ->
        path
    end
  end
end
