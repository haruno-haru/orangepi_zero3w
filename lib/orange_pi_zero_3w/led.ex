defmodule OrangePiZero3W.LED do
  @moduledoc """
  Sysfs LED control for Orange Pi Zero 3W (`/sys/class/leds/status_led`).

  Validates LED identifiers against path traversal and verifies requested
  triggers against the kernel's `trigger` attribute before writing.
  """

  alias OrangePiZero3W.Sysfs

  @default_led "status_led"

  @type info :: %{
          name: String.t(),
          brightness: non_neg_integer(),
          max_brightness: pos_integer(),
          trigger: String.t() | nil,
          available_triggers: [String.t()]
        }

  @doc """
  Lists all LED device names under `/sys/class/leds`.

  ## Options
    * `:sysfs_root` - override `/sys` root directory
  """
  @spec list(keyword()) :: {:ok, [String.t()]}
  def list(opts \\ []) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "leds"])

    case File.ls(dir) do
      {:ok, entries} -> {:ok, Enum.sort(entries)}
      {:error, _} -> {:ok, []}
    end
  end

  @doc """
  Reads brightness, max brightness, active trigger, and available triggers for an LED.
  Defaults to `"status_led"`.
  """
  @spec info(String.t(), keyword()) :: {:ok, info()} | {:error, term()}
  def info(name \\ @default_led, opts \\ []) do
    with :ok <- validate_name(name),
         dir <- led_dir(name, opts),
         {:ok, brightness} <- Sysfs.read_integer(Path.join(dir, "brightness")),
         {:ok, max_brightness} <- Sysfs.read_integer(Path.join(dir, "max_brightness")),
         true <- brightness >= 0 and max_brightness > 0 do
      {active_trigger, available_triggers} =
        case Sysfs.read_trimmed(Path.join(dir, "trigger")) do
          {:ok, raw} -> parse_triggers(raw)
          {:error, _} -> {nil, []}
        end

      {:ok,
       %{
         name: name,
         brightness: brightness,
         max_brightness: max_brightness,
         trigger: active_trigger,
         available_triggers: available_triggers
       }}
    else
      false -> {:error, :invalid_format}
      error -> error
    end
  end

  @doc """
  Sets an LED to its maximum brightness (and clears any active blink trigger to `"none"`).
  """
  @spec on(String.t(), keyword()) :: :ok | {:error, term()}
  def on(name \\ @default_led, opts \\ []) do
    with {:ok, %{max_brightness: max}} <- info(name, opts) do
      _ = maybe_clear_trigger(name, opts)
      set_brightness(name, max, opts)
    end
  end

  @doc """
  Turns an LED off (sets trigger to `"none"` if available and brightness to `0`).
  """
  @spec off(String.t(), keyword()) :: :ok | {:error, term()}
  def off(name \\ @default_led, opts \\ []) do
    with {:ok, _} <- info(name, opts) do
      _ = maybe_clear_trigger(name, opts)
      set_brightness(name, 0, opts)
    end
  end

  @doc """
  Sets raw brightness (`0..max_brightness`) for an LED.
  """
  @spec set_brightness(String.t(), non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def set_brightness(name \\ @default_led, brightness, opts \\ [])

  def set_brightness(name, brightness, opts)
      when is_binary(name) and is_integer(brightness) and brightness >= 0 do
    with {:ok, %{max_brightness: max}} <- info(name, opts),
         true <- brightness <= max do
      Sysfs.write_value(Path.join(led_dir(name, opts), "brightness"), brightness)
    else
      false -> {:error, :out_of_range}
      error -> error
    end
  end

  def set_brightness(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Selects a Linux LED trigger (e.g. `"heartbeat"`, `"mmc0"`, `"default-on"`, `"none"`).
  Validates that the trigger is advertised by the LED's sysfs `trigger` file.
  """
  @spec set_trigger(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def set_trigger(name \\ @default_led, trigger, opts \\ [])

  def set_trigger(name, trigger, opts)
      when is_binary(name) and is_binary(trigger) and trigger != "" do
    with {:ok, %{available_triggers: available}} <- info(name, opts),
         true <- trigger in available do
      Sysfs.write_value(Path.join(led_dir(name, opts), "trigger"), trigger)
    else
      false -> {:error, {:unsupported_trigger, trigger}}
      error -> error
    end
  end

  def set_trigger(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Parses a Linux sysfs LED `trigger` string into `{active_trigger, available_triggers}`.
  """
  @spec parse_triggers(String.t()) :: {String.t() | nil, [String.t()]}
  def parse_triggers(raw) when is_binary(raw) do
    tokens = String.split(raw, ~r/\s+/, trim: true)

    {active, list} =
      Enum.reduce(tokens, {nil, []}, fn token, {acc_active, acc_list} ->
        if String.starts_with?(token, "[") and String.ends_with?(token, "]") do
          clean = String.slice(token, 1..-2//1)
          {clean, [clean | acc_list]}
        else
          {acc_active, [token | acc_list]}
        end
      end)

    {active, Enum.reverse(list)}
  end

  defp maybe_clear_trigger(name, opts) do
    case set_trigger(name, "none", opts) do
      :ok -> :ok
      {:error, _} -> :ok
    end
  end

  defp validate_name(name) do
    if Sysfs.valid_segment?(name), do: :ok, else: {:error, :invalid_argument}
  end

  defp led_dir(name, opts) do
    Path.join([Sysfs.sysfs_root(opts), "class", "leds", name])
  end
end
