defmodule Station.Calibrate do
  @moduledoc """
  Measures what a single container costs on this machine and prints what that
  means for the demo: how many containers a second one clerk can clear, and how
  far each traffic level pushes it.

  Plain functions rather than a Mix task, because the box that matters is the
  one the booth runs on and a release has no Mix. There:

      bin/station rpc "Station.Calibrate.run()"

  It runs inside the live node, on its schedulers, so do it with nobody docked
  (the crowd divides the cost) and traffic off. `mix station.calibrate` is the
  same thing on a development machine.
  """

  alias Station.Cargo

  @samples 20

  @spec run() :: :ok
  def run do
    IO.puts("\n  inspection cost per container\n")
    IO.puts("  cargo         size        cost      warehouse ceiling")
    IO.puts("  " <> String.duplicate("-", 54))

    costs =
      for type <- Cargo.types() do
        ms = measure(type)
        bytes = Cargo.container_bytes(type)

        IO.puts(
          "  #{pad(type, 12)}  #{pad(format_bytes(bytes), 10)}  #{pad(:erlang.float_to_binary(ms, decimals: 2) <> " ms", 8)}  #{round(1000 / ms)}/s"
        )

        {type, ms}
      end

    # A ship ships at ramp speed, and the crowd divides the inspection cost, so
    # the offered load per clerk is the same for one racing visitor or thirty.
    rate = 1000 / Application.fetch_env!(:station, :ship_load_ms)
    per_visitor = for {type, ms} <- costs, do: {type, rate * ms / 1000 * 100}

    IO.puts("\n  a room racing flat out, per clerk (crowd divides the cost, so any crowd)\n")

    for {type, load} <- per_visitor do
      IO.puts("  #{pad(type, 12)}  #{Float.round(load, 1)}% of one warehouse")
    end

    IO.puts("""

      Above 100% the warehouse queue climbs and the ops switch matters. Well
      below it, raise :inspection_rounds in config/config.exs. These are the
      one-visitor costs: with N ships docked each container costs a Nth.
    """)

    # Freighters do not divide the cost, so their load adds up: one every
    # interval, at the average cost of a random cargo mix.
    interval = Application.fetch_env!(:station, :freighter_interval_ms)
    mean_ms = costs |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> Kernel./(length(costs))

    IO.puts(
      "  simulated traffic, per clerk, with nobody docked (freighter_interval_ms: #{interval})\n"
    )

    Application.fetch_env!(:station, :traffic_levels)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.each(fn {level, count} ->
      load = count * (1000 / interval) * mean_ms / 1000 * 100

      IO.puts(
        "  #{pad(level, 12)}  #{pad(count, 3)} freighters  #{Float.round(load, 1)}% of one warehouse"
      )
    end)

    IO.puts("""

      Rush should sit above 100% so the queue climbs on its own; lower
      :freighter_interval_ms until it does, and every level scales with it.
    """)

    :ok
  end

  defp measure(type) do
    [container] = Cargo.build_hold(type, 1)
    Cargo.inspect_container(container)

    {us, _} =
      :timer.tc(fn ->
        Enum.each(1..@samples, fn _ -> Cargo.inspect_container(container) end)
      end)

    us / @samples / 1000
  end

  defp pad(value, width), do: String.pad_trailing(to_string(value), width)

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes), do: "#{div(bytes, 1024)} KB"
end
