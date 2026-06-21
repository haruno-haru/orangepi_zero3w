defmodule OrangePiZero3W.HardwareSysfsTest do
  use ExUnit.Case, async: true

  alias OrangePiZero3W.{Board, CPU, Fan, LED, Power, Thermal}

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "opiz3w_test_#{System.unique_integer([:positive])}"
      )

    sys = Path.join(base, "sys")
    proc = Path.join(base, "proc")
    on_exit(fn -> File.rm_rf!(base) end)

    write = fn root, rel, content ->
      full = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    # Device-tree & proc
    write.(proc, "device-tree/model", "Orange Pi Zero 3W" <> <<0>>)

    write.(
      proc,
      "device-tree/compatible",
      "xunlong,orangepi-zero3w" <> <<0>> <> "arm,sun60iw2p1" <> <<0>>
    )

    write.(proc, "sys/kernel/osrelease", "6.6.98-sun60iw2\n")

    write.(
      proc,
      "meminfo",
      """
      MemTotal:       12288000 kB
      MemFree:        11000000 kB
      MemAvailable:   11500000 kB
      """
    )

    # RTC
    write.(sys, "class/rtc/rtc0/name", "sunxi-rtc 7090000.rtc\n")
    write.(sys, "class/rtc/rtc0/date", "2026-06-18\n")
    write.(sys, "class/rtc/rtc0/time", "12:34:56\n")
    write.(sys, "class/rtc/rtc0/since_epoch", "1781786096\n")
    write.(sys, "class/rtc/rtc0/hctosys", "1\n")

    # Thermals
    for {idx, type, temp} <- [
          {0, "cpub_thermal_zone", "54436"},
          {1, "ddr_thermal_zone", "54994"},
          {2, "npu_thermal_zone", "54312"},
          {3, "cpul_thermal_zone", "54808"},
          {4, "gpu_thermal_zone", "53754"}
        ] do
      write.(sys, "class/thermal/thermal_zone#{idx}/type", type <> "\n")
      write.(sys, "class/thermal/thermal_zone#{idx}/temp", temp <> "\n")
    end

    write.(sys, "class/thermal/cooling_device10/type", "pwm-fan\n")
    write.(sys, "class/thermal/cooling_device10/cur_state", "4\n")
    write.(sys, "class/thermal/cooling_device10/max_state", "4\n")

    # HWMON: put pwmfan at hwmon2 to verify dynamic lookup (not hardcoded hwmon1)
    write.(sys, "class/hwmon/hwmon0/name", "tcpm_source_psy_14_0022\n")
    write.(sys, "class/hwmon/hwmon0/in0_input", "5000\n")
    write.(sys, "class/hwmon/hwmon0/in0_min", "5000\n")
    write.(sys, "class/hwmon/hwmon0/in0_max", "5000\n")
    write.(sys, "class/hwmon/hwmon0/curr1_input", "1500\n")
    write.(sys, "class/hwmon/hwmon0/curr1_max", "3000\n")

    write.(sys, "class/hwmon/hwmon2/name", "pwmfan\n")
    write.(sys, "class/hwmon/hwmon2/pwm1", "255\n")
    write.(sys, "class/hwmon/hwmon2/pwm1_enable", "1\n")

    # CPUFreq
    write.(sys, "devices/system/cpu/cpufreq/policy0/related_cpus", "0 1 2 3 4 5\n")
    write.(sys, "devices/system/cpu/cpufreq/policy0/scaling_governor", "schedutil\n")

    write.(
      sys,
      "devices/system/cpu/cpufreq/policy0/scaling_available_governors",
      "powersave performance schedutil\n"
    )

    write.(sys, "devices/system/cpu/cpufreq/policy0/scaling_cur_freq", "416000\n")
    write.(sys, "devices/system/cpu/cpufreq/policy0/scaling_min_freq", "416000\n")
    write.(sys, "devices/system/cpu/cpufreq/policy0/scaling_max_freq", "1794000\n")

    write.(
      sys,
      "devices/system/cpu/cpufreq/policy0/scaling_available_frequencies",
      "416000 1014000 1794000\n"
    )

    write.(sys, "devices/system/cpu/cpufreq/policy6/related_cpus", "6 7\n")
    write.(sys, "devices/system/cpu/cpufreq/policy6/scaling_governor", "schedutil\n")

    write.(
      sys,
      "devices/system/cpu/cpufreq/policy6/scaling_available_governors",
      "powersave performance schedutil\n"
    )

    write.(sys, "devices/system/cpu/cpufreq/policy6/scaling_cur_freq", "416000\n")
    write.(sys, "devices/system/cpu/cpufreq/policy6/scaling_min_freq", "416000\n")
    write.(sys, "devices/system/cpu/cpufreq/policy6/scaling_max_freq", "2002000\n")

    write.(
      sys,
      "devices/system/cpu/cpufreq/policy6/scaling_available_frequencies",
      "416000 1196000 2002000\n"
    )

    # LED
    write.(sys, "class/leds/status_led/brightness", "0\n")
    write.(sys, "class/leds/status_led/max_brightness", "1\n")
    write.(sys, "class/leds/status_led/trigger", "none timer [heartbeat] default-on mmc0\n")

    {:ok, opts: [sysfs_root: sys, proc_root: proc], sys: sys}
  end

  test "Board identity, memory, RTC, and OrangePiZero3W.summary/1", %{opts: opts} do
    assert OrangePiZero3W.present?(opts)
    assert {:ok, info} = Board.info(opts)
    assert info.model == "Orange Pi Zero 3W"
    assert info.soc == :a733
    assert info.mem_total_kb == 12_288_000
    assert info.mem_available_kb == 11_500_000
    assert info.rtc.name == "sunxi-rtc 7090000.rtc"
    assert info.rtc.hctosys == true

    summary = OrangePiZero3W.summary(opts)
    assert summary.present == true
    assert length(summary.thermals) == 5
    assert length(summary.cpu) == 2
    assert {:ok, %{pwm: 255}} = summary.fan
    assert {:ok, %{voltage_mv: 5000}} = summary.power
  end

  test "Thermal zones and cooling devices", %{opts: opts} do
    assert {:ok, zones} = Thermal.zones(opts)
    assert Enum.map(zones, & &1.name) == [:cpu_big, :ddr, :npu, :cpu_little, :gpu]
    assert {:ok, z} = Thermal.zone(:npu, opts)
    assert z.celsius == 54.312
    assert {:ok, 54.994} = Thermal.max_celsius(opts)

    assert {:ok, [%{id: "cooling_device10", type: "pwm-fan", cur_state: 4, max_state: 4}]} =
             Thermal.cooling_devices(opts)
  end

  test "Fan dynamic discovery and controls", %{opts: opts} do
    assert {:ok, st} = Fan.status(opts)
    assert st.hwmon == "hwmon2"
    assert st.pwm == 255
    assert st.percent == 100.0
    assert st.mode == :manual
    assert st.cooling_state == 4

    assert :ok = Fan.set_percent(50, opts)
    assert {:ok, %{pwm: 128}} = Fan.status(opts)

    assert :ok = Fan.set_mode(:automatic, opts)
    assert {:ok, %{mode: :automatic}} = Fan.status(opts)

    assert :ok = Fan.set_cooling_state(2, opts)
    assert {:ok, %{cooling_state: 2}} = Fan.status(opts)

    assert {:error, :invalid_argument} = Fan.set_pwm(300, opts)
    assert {:error, {:out_of_range, 5, 0..4}} = Fan.set_cooling_state(5, opts)
  end

  test "CPU cluster reads, governor switching, and limit validation", %{opts: opts} do
    assert {:ok, little} = CPU.cluster(:little, opts)
    assert little.cpus == [0, 1, 2, 3, 4, 5]
    assert little.max_khz == 1_794_000

    assert {:ok, big} = CPU.cluster(:big, opts)
    assert big.cpus == [6, 7]
    assert big.max_khz == 2_002_000

    assert :ok = CPU.set_governor(:big, "performance", opts)
    assert {:ok, %{governor: "performance"}} = CPU.cluster(:big, opts)
    assert {:error, {:unsupported_governor, "bogus"}} = CPU.set_governor(:big, "bogus", opts)

    assert :ok =
             CPU.set_frequency_limits(
               :little,
               Keyword.merge(opts, min_khz: 1_014_000, max_khz: 1_794_000)
             )

    assert {:ok, %{min_khz: 1_014_000, max_khz: 1_794_000}} = CPU.cluster(:little, opts)

    assert {:error, {:min_exceeds_max, 1_794_000, 1_014_000}} =
             CPU.set_frequency_limits(
               :little,
               Keyword.merge(opts, min_khz: 1_794_000, max_khz: 1_014_000)
             )
  end

  test "LED controls and path traversal rejection", %{opts: opts} do
    assert {:ok, ["status_led"]} = LED.list(opts)
    assert {:ok, info} = LED.info("status_led", opts)
    assert info.trigger == "heartbeat"
    assert "mmc0" in info.available_triggers

    assert :ok = LED.on("status_led", opts)
    assert {:ok, %{brightness: 1}} = LED.info("status_led", opts)

    assert :ok = LED.off("status_led", opts)
    assert {:ok, %{brightness: 0}} = LED.info("status_led", opts)

    assert {:error, :out_of_range} = LED.set_brightness("status_led", 2, opts)

    assert {:error, {:unsupported_trigger, "invalid"}} =
             LED.set_trigger("status_led", "invalid", opts)

    assert {:error, :invalid_argument} = LED.info("../etc", opts)
    assert {:error, :invalid_argument} = LED.info("foo/bar", opts)
  end

  test "Power USB-C PD telemetry", %{opts: opts} do
    assert {:ok, pd} = Power.usb_pd(opts)
    assert pd.hwmon == "hwmon0"
    assert pd.voltage_mv == 5000
    assert pd.current_ma == 1500
    assert pd.max_current_ma == 3000
  end
end
