defmodule Station.Clerk do
  @moduledoc """
  One clerk in the inspection crew: checksum a container, hand it back.

  Runs at `:low` priority so a busy station never starves the LiveViews serving
  the visitors' phones. Named `clerk_01`, `clerk_02`, ... in the tree, so the
  crew reads on the television and in Voyager as the same word.
  """

  use GenServer, restart: :temporary

  alias Station.Cargo
  alias Station.Metrics
  alias Station.Warehouse

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Inspects a container until the scanner reads it, in the caller's process.

  A misread raises out of `Station.Cargo.inspect_container/1`; the clerk counts
  it and inspects the same container again, so cargo is never lost to a bad
  scanner - it just costs the inspection twice. The retry lives here rather
  than in `Station.Cargo` because a call trace sees calls between modules: this
  way every attempt, failed or not, is one traced call.
  """
  @spec check(Cargo.container()) :: non_neg_integer()
  def check(container) do
    Cargo.inspect_container(container)
  rescue
    RuntimeError ->
      Metrics.add(:misreads, 1)
      check(container)
  end

  @impl true
  def init(_opts) do
    Process.flag(:priority, :low)
    :proc_lib.set_label({:clerk, :inspection})
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:inspect, ship, container}, state) do
    _checksum = check(container)
    Metrics.add(:inspected, 1)
    Warehouse.inspected(ship, container)
    {:noreply, state}
  end
end
