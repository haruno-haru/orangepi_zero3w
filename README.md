# OrangePiZero3W

Board companion library for the **Orange Pi Zero 3W** (Allwinner A733 / `sun60iw2p1`),
working identically on standard Linux distributions (Armbian, Debian, Buildroot) and Nerves targets.

## Features

- **`OrangePiZero3W.HDRProfile`**: `Phosphor.DriverProfile` implementation for the
  Allwinner `sunxi-drm` KMS driver (HDR10, SDR-to-HDR10 DE352 3D LUT pipeline, HLG,
  10-bit YUV422 wire format selection, capability bitmask checks, and CRTC picture controls).
- **`OrangePiZero3W.Bluetooth`**: OTP GenServer supervising `/usr/sbin/orangepi-bluetooth`
  with prerequisite `check/1`, bounded log buffering, HCI controller discovery, and
  graceful `SIGTERM` shutdown respecting the 15-second UART detach sequence.
- **`OrangePiZero3W.Thermal`**: Reads all five A733 on-die thermal zones (`:cpu_big`,
  `:cpu_little`, `:gpu`, `:npu`, `:ddr`) and thermal cooling devices.
- **`OrangePiZero3W.Fan`**: Dynamic `pwmfan` hwmon discovery and PWM / cooling-step control.
- **`OrangePiZero3W.CPU`**: big.LITTLE (`:little` Cortex-A55 / `:big` Cortex-A76)
  cpufreq inspection, governor switching, and safe frequency limit updates.
- **`OrangePiZero3W.LED`**: Safe `/sys/class/leds/status_led` brightness and trigger control.
- **`OrangePiZero3W.Power`**: USB-C PD (`tcpm_source_psy_*`) voltage/current telemetry.
- **`OrangePiZero3W.Board`**: Device-tree model/compatible, memory, kernel, and RTC info.

## Usage

### Registering `sunxi-drm` HDR10 Profile with Phosphor

```elixir
# config/config.exs
config :phosphor, driver_profiles: [OrangePiZero3W.HDRProfile]
```

Or pass it directly to `Phosphor.HDR.configure/3`:

```elixir
{:ok, atomic} =
  Phosphor.HDR.configure(
    atomic,
    %{device: dev, connector: conn, plane: plane},
    profile: OrangePiZero3W.HDRProfile,
    mode: :hdr10,
    input: :sdr
  )
```

### Supervising Bluetooth

```elixir
children = [
  {OrangePiZero3W.Bluetooth, []}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

### Telemetry & Controls

```elixir
OrangePiZero3W.present?()
OrangePiZero3W.summary()

{:ok, zones} = OrangePiZero3W.Thermal.zones()
{:ok, fan} = OrangePiZero3W.Fan.status()
:ok = OrangePiZero3W.Fan.set_percent(50, mode: :manual)
{:ok, big} = OrangePiZero3W.CPU.cluster(:big)
:ok = OrangePiZero3W.LED.set_trigger("heartbeat")
```

## License

MIT. See [LICENSE](LICENSE).
