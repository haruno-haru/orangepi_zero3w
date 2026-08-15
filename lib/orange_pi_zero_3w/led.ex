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
  def list(opts \\ []) when is_list(opts) do
    dir = Path.join([Sysfs.sysfs_root(opts), "class", "leds"])

    case File.ls(dir) do
      {:ok, entries} -> {:ok, Enum.sort(entries)}
      {:error, _} -> {:ok, []}
    end
  end

  @doc """
  Reads brightness, max brightness, active trigger, and available triggers for an LED.

  Accepts `info()`, `info(opts)`, `info(name)`, or `info(name, opts)` where
  `name` defaults to `"status_led"`.
  """
  @spec info() :: {:ok, info()} | {:error, term()}
  @spec info(String.t() | keyword()) :: {:ok, info()} | {:error, term()}
  @spec info(String.t(), keyword()) :: {:ok, info()} | {:error, term()}
  def info(), do: info(@default_led, [])
  def info(opts) when is_list(opts), do: info(@default_led, opts)
  def info(name) when is_binary(name), do: info(name, [])
  def info(_other), do: {:error, :invalid_argument}

  def info(name, opts) when is_binary(name) and is_list(opts) do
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

  def info(_, _), do: {:error, :invalid_argument}

  @doc """
  Sets an LED to its maximum brightness and clears any active blink trigger to `"none"`.

  Accepts `on()`, `on(opts)`, `on(name)`, or `on(name, opts)`.
  """
  @spec on() :: :ok | {:error, term()}
  @spec on(String.t() | keyword()) :: :ok | {:error, term()}
  @spec on(String.t(), keyword()) :: :ok | {:error, term()}
  def on(), do: on(@default_led, [])
  def on(opts) when is_list(opts), do: on(@default_led, opts)
  def on(name) when is_binary(name), do: on(name, [])
  def on(_), do: {:error, :invalid_argument}

  def on(name, opts) when is_binary(name) and is_list(opts) do
    with {:ok, led} <- info(name, opts),
         :ok <- maybe_clear_trigger(name, led, opts) do
      Sysfs.write_value(Path.join(led_dir(name, opts), "brightness"), led.max_brightness)
    end
  end

  def on(_, _), do: {:error, :invalid_argument}

  @doc """
  Turns an LED off (clears any active blink trigger to `"none"` if available and
  sets brightness to `0`).

  Accepts `off()`, `off(opts)`, `off(name)`, or `off(name, opts)`.
  """
  @spec off() :: :ok | {:error, term()}
  @spec off(String.t() | keyword()) :: :ok | {:error, term()}
  @spec off(String.t(), keyword()) :: :ok | {:error, term()}
  def off(), do: off(@default_led, [])
  def off(opts) when is_list(opts), do: off(@default_led, opts)
  def off(name) when is_binary(name), do: off(name, [])
  def off(_), do: {:error, :invalid_argument}

  def off(name, opts) when is_binary(name) and is_list(opts) do
    with {:ok, led} <- info(name, opts),
         :ok <- maybe_clear_trigger(name, led, opts) do
      Sysfs.write_value(Path.join(led_dir(name, opts), "brightness"), 0)
    end
  end

  def off(_, _), do: {:error, :invalid_argument}

  @doc """
  Sets raw brightness (`0..max_brightness`) for an LED.

  Accepts `set_brightness(brightness)`, `set_brightness(brightness, opts)`,
  `set_brightness(name, brightness)`, or `set_brightness(name, brightness, opts)`.
  """
  @spec set_brightness(non_neg_integer()) :: :ok | {:error, term()}
  @spec set_brightness(non_neg_integer(), keyword()) :: :ok | {:error, term()}
  @spec set_brightness(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  @spec set_brightness(String.t(), non_neg_integer(), keyword()) :: :ok | {:error, term()}
  def set_brightness(brightness) when is_integer(brightness) do
    set_brightness(@default_led, brightness, [])
  end

  def set_brightness(_), do: {:error, :invalid_argument}

  def set_brightness(brightness, opts) when is_integer(brightness) and is_list(opts) do
    set_brightness(@default_led, brightness, opts)
  end

  def set_brightness(name, brightness) when is_binary(name) and is_integer(brightness) do
    set_brightness(name, brightness, [])
  end

  def set_brightness(_, _), do: {:error, :invalid_argument}

  def set_brightness(name, brightness, opts)
      when is_binary(name) and is_integer(brightness) and brightness >= 0 and is_list(opts) do
    with {:ok, %{max_brightness: max}} <- info(name, opts) do
      if brightness <= max do
        Sysfs.write_value(Path.join(led_dir(name, opts), "brightness"), brightness)
      else
        {:error, {:out_of_range, brightness, 0..max}}
      end
    end
  end

  def set_brightness(_, _, _), do: {:error, :invalid_argument}

  @doc """
  Selects a Linux LED trigger (e.g. `"heartbeat"`, `"mmc0"`, `"default-on"`, `"none"`).
  Validates that the trigger is advertised by the LED's sysfs `trigger` file.

  Accepts `set_trigger(trigger)`, `set_trigger(trigger, opts)`,
  `set_trigger(name, trigger)`, or `set_trigger(name, trigger, opts)`.
  """
  @spec set_trigger(String.t()) :: :ok | {:error, term()}
  @spec set_trigger(String.t(), keyword() | String.t()) :: :ok | {:error, term()}
  @spec set_trigger(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def set_trigger(trigger) when is_binary(trigger) do
    set_trigger(@default_led, trigger, [])
  end

  def set_trigger(_), do: {:error, :invalid_argument}

  def set_trigger(trigger, opts) when is_binary(trigger) and is_list(opts) do
    set_trigger(@default_led, trigger, opts)
  end

  def set_trigger(name, trigger) when is_binary(name) and is_binary(trigger) do
    set_trigger(name, trigger, [])
  end

  def set_trigger(_, _), do: {:error, :invalid_argument}

  def set_trigger(name, trigger, opts)
      when is_binary(name) and is_binary(trigger) and trigger != "" and is_list(opts) do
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

  defp maybe_clear_trigger(_name, %{trigger: trigger}, _opts) when trigger in [nil, "none"],
    do: :ok

  defp maybe_clear_trigger(name, %{available_triggers: available}, opts) do
    if "none" in available do
      Sysfs.write_value(Path.join(led_dir(name, opts), "trigger"), "none")
    else
      :ok
    end
  end

  defp validate_name(name) do
    if Sysfs.valid_segment?(name), do: :ok, else: {:error, :invalid_argument}
  end

  defp led_dir(name, opts) do
    Path.join([Sysfs.sysfs_root(opts), "class", "leds", name])
  end
end
