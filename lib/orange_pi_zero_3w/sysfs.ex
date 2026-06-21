defmodule OrangePiZero3W.Sysfs do
  @moduledoc false

  @default_sysfs "/sys"
  @default_proc "/proc"

  @spec sysfs_root(keyword()) :: String.t()
  def sysfs_root(opts \\ []), do: Keyword.get(opts, :sysfs_root, @default_sysfs)

  @spec proc_root(keyword()) :: String.t()
  def proc_root(opts \\ []), do: Keyword.get(opts, :proc_root, @default_proc)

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

  @spec read_trimmed(Path.t()) :: {:ok, String.t()} | {:error, File.posix()}
  def read_trimmed(path) do
    with {:ok, raw} <- File.read(path) do
      {:ok, raw |> String.trim_trailing(<<0>>) |> String.trim()}
    end
  end

  @spec read_integer(Path.t()) :: {:ok, integer()} | {:error, File.posix() | :invalid_format}
  def read_integer(path) do
    with {:ok, text} <- read_trimmed(path) do
      case Integer.parse(text) do
        {value, ""} -> {:ok, value}
        _ -> {:error, :invalid_format}
      end
    end
  end

  @spec read_int_list(Path.t()) :: {:ok, [integer()]} | {:error, File.posix() | :invalid_format}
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

  @spec write_value(Path.t(), String.t() | integer()) :: :ok | {:error, File.posix()}
  def write_value(path, value) when is_integer(value) do
    write_value(path, Integer.to_string(value))
  end

  def write_value(path, value) when is_binary(value) do
    File.write(path, value <> "\n")
  end

  @spec list_matching(Path.t(), String.t()) :: [Path.t()]
  def list_matching(dir, prefix) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.starts_with?(&1, prefix))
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
    |> list_matching("hwmon")
    |> Enum.find_value({:error, :enoent}, fn path ->
      case read_trimmed(Path.join(path, "name")) do
        {:ok, name} ->
          if predicate.(name), do: {:ok, {Path.basename(path), path, name}}

        _ ->
          nil
      end
    end)
  end

  @spec natural_sort_key(String.t()) :: {String.t(), integer()}
  def natural_sort_key(name) do
    case Regex.run(~r/^(.*?)(\d+)$/, name) do
      [_, prefix, digits] -> {prefix, String.to_integer(digits)}
      _ -> {name, -1}
    end
  end
end
