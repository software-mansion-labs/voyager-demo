defmodule Mix.Tasks.Station.Calibrate do
  @shortdoc "Measures inspection cost per cargo type and the warehouse ceiling"

  @moduledoc """
  Prints what a single container actually costs on this machine.

  Run it on the box that will run the booth, on the first morning. It measures
  the inspection cost per cargo type and turns that into the number the demo
  really depends on: how many containers per second one warehouse process can
  absorb before its message queue starts climbing.

      mix station.calibrate

  On a release there is no Mix: `bin/station rpc "Station.Calibrate.run()"`.

  Compare that ceiling against the offered load printed underneath. If the
  station cannot be pushed over the line by a realistic crowd, raise
  `:inspection_rounds`; if it saturates with nobody in front of it, lower them.
  """

  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("app.config")
    Application.ensure_all_started(:crypto)
    # The cost is divided by the crowd, which lives in counters the application
    # would normally create. Nobody is docked here, so the divisor is one.
    Station.Metrics.setup()

    Station.Calibrate.run()
  end
end
