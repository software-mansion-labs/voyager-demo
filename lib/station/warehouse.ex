defmodule Station.Warehouse do
  @moduledoc """
  The single GenServer every ship sends cargo to. The hero of the demo.

  Everything about it is deliberate:

    * every container arrives as a `cast`, so a fast clicker piles up
      `message_queue_len` instead of blocking on a call
    * every container is inspected (checksummed) by a clerk before it is
      accepted, so the work is real and shows up as reductions - on the clerk
    * every accepted container is kept in process state, so memory grows into
      the fat process the whole industry hunts for in production
    * a full warehouse stops taking cargo in - nothing is ever thrown away - so
      the mailbox grows instead, until a hauler makes room

  This process only routes: each container goes to the next clerk in
  `Station.InspectionCrew` and comes back checksummed to be stored. With one
  clerk on shift the queue climbs into the hundreds in that clerk's mailbox;
  with a crew it drains in front of the audience and the load spreads across
  every scheduler.

  Who is on shift is read per container from a persistent term, never held in
  this process's state. A container costs half a second to clear, so a shift
  change arriving as a message would sit behind the backlog it is meant to fix:
  at a queue of a hundred, ops would press the button and watch nothing happen
  for a minute. Read from the term, the very next container goes to the new crew.

  ## Full

  At `:warehouse_capacity` the warehouse holds the door: it stops receiving
  anything but a hauler's `collect` (and a flush, and the system messages that
  keep `:sys` and the supervisor working) with a selective receive, and every
  container that arrives - raw from a ship, or checksummed back from a clerk -
  waits in this process's mailbox. That is backpressure the way the BEAM does
  it: the queue in front of the full process is the process's own
  `message_queue_len`, visible on the television and in Voyager, and the first
  hauler to make room lets the next container off the queue and onto the shelf.
  Nothing is jettisoned, ever; the memory the demo eats is bounded by the
  ramps - a ship ships at ramp speed, and its own mailbox is capped.
  """

  use GenServer

  alias Station.Cargo
  alias Station.Events
  alias Station.InspectionCrew
  alias Station.Leaderboard
  alias Station.Metrics

  @gc_threshold 8 * 1024 * 1024

  # What is on the shelf, per cargo type, for the television to draw one tile
  # per container without asking this process anything. Owned by this process
  # on purpose: when the warehouse dies, its cargo dies, and so does the table.
  @shelf :station_warehouse_shelf

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Hands one container to the warehouse. Fire and forget, on purpose.

  `ship` is the slug of a visitor's ship, or `nil` for the background fleet.
  The fleet's cargo counts towards every metric on the wall but never towards
  the leaderboard: a booth where the robots outscore the humans by a factor of
  fifty has no leaderboard worth looking for your own name on.
  """
  @spec accept(String.t() | nil, Cargo.container()) :: :ok
  def accept(ship, container), do: GenServer.cast(__MODULE__, {:accept, ship, container})

  @doc "Containers the shelf holds before the warehouse stops taking more."
  @spec capacity() :: pos_integer()
  def capacity, do: Application.fetch_env!(:station, :warehouse_capacity)

  @doc "A hauler asking for cargo to take away."
  @spec collect(pid(), pos_integer()) :: :ok
  def collect(hauler, count), do: GenServer.cast(__MODULE__, {:collect, hauler, count})

  @doc "Result coming back from a clerk."
  @spec inspected(String.t(), Cargo.container()) :: :ok
  def inspected(ship, container), do: GenServer.cast(__MODULE__, {:inspected, ship, container})

  @doc "Empties the warehouse without restarting it."
  @spec flush() :: :ok
  def flush, do: GenServer.cast(__MODULE__, :flush)

  @doc """
  Containers on the shelf, per cargo type. Read from ETS, never asked.

  Empty while the warehouse is between a crash and its restart - which is the
  truth: the shelf died with the process.
  """
  @spec shelf() :: %{Cargo.type() => non_neg_integer()}
  def shelf do
    for {type, count} <- rows(), is_binary(type), into: %{}, do: {type, count}
  end

  @doc """
  Containers handed to haulers so far, per cargo type. Cumulative, so the
  television colours each outgoing crate from the real difference between two
  ticks rather than guessing from what the shelf lost.
  """
  @spec collected() :: %{Cargo.type() => non_neg_integer()}
  def collected do
    for {{:collected, type}, count} <- rows(), into: %{}, do: {type, count}
  end

  @doc """
  Zeroes the hauled counters - the running total and the per-type ones the
  television colours crates from. Written from the caller's process: the shelf
  table is public, and a full warehouse holding its door would not get to a
  message for a while.
  """
  @spec reset_collected() :: :ok
  def reset_collected do
    Metrics.put(:collected, 0)

    case :ets.whereis(@shelf) do
      :undefined ->
        :ok

      _ref ->
        for type <- Map.keys(Cargo.presets()), do: :ets.insert(@shelf, {{:collected, type}, 0})
    end

    :ok
  end

  defp rows do
    case :ets.whereis(@shelf) do
      :undefined -> []
      _ref -> :ets.tab2list(@shelf)
    end
  end

  @doc """
  Everything the dashboards need, read from outside the process.

  Never a `GenServer.call` - the warehouse is the process we deliberately
  congest, so asking it about itself would queue behind the cargo. The live
  numbers are sampled by `Station.Watchdog` into `Station.Metrics`.
  """
  @spec stats() :: map()
  def stats do
    %{
      alive?: Process.whereis(__MODULE__) != nil,
      queue: Metrics.get(:queue),
      # Containers handed to the clerks and not yet checksummed: with one
      # clerk on shift, this is the bottleneck's queue.
      inspection_queue: Metrics.get(:inspection_queue),
      backlog: Metrics.get(:queue) + Metrics.get(:inspection_queue),
      memory: Metrics.get(:warehouse_memory),
      reductions: Metrics.get(:warehouse_reductions),
      stored: Metrics.get(:stored),
      stored_bytes: Metrics.get(:stored_bytes),
      accepted: Metrics.get(:accepted),
      inspected: Metrics.get(:inspected),
      misreads: Metrics.get(:misreads),
      collected: Metrics.get(:collected),
      capacity: capacity(),
      full?: Metrics.get(:stored) >= capacity()
    }
  end

  @impl true
  def init(_opts) do
    Metrics.add(:stored, -Metrics.get(:stored))
    Metrics.add(:stored_bytes, -Metrics.get(:stored_bytes))

    if :ets.whereis(@shelf) == :undefined do
      :ets.new(@shelf, [:set, :public, :named_table, read_concurrency: true])
    end

    clear_shelf()

    state = %{
      cargo: :queue.new(),
      count: 0,
      bytes: 0,
      capacity: capacity(),
      gc_watermark: 0,
      sizes: Map.new(Cargo.presets(), fn {type, _} -> {type, Cargo.container_bytes(type)} end),
      next: 0,
      # Whether the last event said FULL. Haulers nibbling at a full shelf
      # would otherwise announce it again every time the door opens a crack.
      announced_full?: false
    }

    {:ok, state}
  end

  # Every path that puts a container on the shelf ends in `hold_the_door/1`:
  # a full warehouse does not come back to the GenServer loop - where the next
  # message would be received whatever it is - until a hauler has made room.
  @impl true
  def handle_cast({:accept, ship, container}, state) do
    state = route(state, ship, container, InspectionCrew.on_shift())
    {:noreply, hold_the_door(state)}
  end

  def handle_cast({:inspected, ship, container}, state) do
    state = store(state, ship, container)
    {:noreply, hold_the_door(state)}
  end

  def handle_cast({:collect, hauler, count}, state) do
    {:noreply, collect(state, hauler, count)}
  end

  def handle_cast(:flush, state) do
    {:noreply, flush(state)}
  end

  # The door. Below capacity there is nothing to do. At capacity this process
  # sits in a selective receive that takes only what makes room or keeps the
  # runtime honest, and leaves every container where it is: in the mailbox,
  # counted, waiting. Returning from here returns to the GenServer loop, and
  # the next message in the queue - a container - gets its turn.
  defp hold_the_door(%{count: count, capacity: capacity} = state) when count < capacity do
    state
  end

  defp hold_the_door(state) do
    state
    |> announce_full()
    |> wait_for_room()
  end

  defp announce_full(%{announced_full?: true} = state), do: state

  defp announce_full(state) do
    Events.emit(
      :warehouse_full,
      "WAREHOUSE FULL - #{state.count} CONTAINERS ON THE SHELF, HOLDING THE DOOR",
      :warning
    )

    %{state | announced_full?: true}
  end

  # Room again - said once, and only once the haulers have made real room, a
  # twentieth of the shelf, so a full warehouse with haulers at it stays "full".
  defp announce_room(%{announced_full?: true, count: count, capacity: capacity} = state)
       when count <= capacity - div(capacity, 20) do
    Events.emit(:warehouse_full, "WAREHOUSE HAS ROOM AGAIN - #{count} ON THE SHELF")
    %{state | announced_full?: false}
  end

  defp announce_room(state), do: state

  defp wait_for_room(%{count: count, capacity: capacity} = state) when count < capacity do
    state
  end

  defp wait_for_room(state) do
    receive do
      {:"$gen_cast", {:collect, hauler, count}} ->
        state |> collect(hauler, count) |> wait_for_room()

      {:"$gen_cast", :flush} ->
        flush(state)

      # :sys.get_state, :sys.suspend, the observer, a code change - all of it
      # still works on a full warehouse, and hands control back to this loop.
      {:system, from, request} ->
        :sys.handle_system_msg(request, from, :gen.get_parent(), __MODULE__, [], state)
    end
  end

  # The :sys callbacks the selective receive above needs. `system_continue/3`
  # is where `:sys.handle_system_msg/6` lands after answering, so it returns
  # to the door - and, being a tail call, its return value is the loop's.
  @doc false
  def system_continue(_parent, _debug, state), do: wait_for_room(state)

  @doc false
  def system_terminate(reason, _parent, _debug, _state), do: exit(reason)

  @doc false
  def system_get_state(state), do: {:ok, state}

  @doc false
  def system_replace_state(fun, state) do
    new_state = fun.(state)
    {:ok, new_state, new_state}
  end

  @doc false
  def system_code_change(state, _module, _old_vsn, _extra), do: {:ok, state}

  defp collect(state, hauler, count) do
    {taken, state} = take(state, count, [])

    if taken != [] do
      send(hauler, {:cargo_collected, taken})
      Metrics.add(:collected, length(taken))

      taken
      |> Enum.frequencies_by(fn {_ship, container} -> container.type end)
      |> Enum.each(fn {type, n} ->
        :ets.update_counter(@shelf, {:collected, type}, n, {{:collected, type}, 0})
      end)
    end

    state |> collect_garbage() |> announce_room()
  end

  defp flush(state) do
    Metrics.sub(:stored, state.count)
    Metrics.sub(:stored_bytes, state.bytes)
    clear_shelf()
    announce_room(%{state | cargo: :queue.new(), count: 0, bytes: 0})
  end

  # Nobody on shift - the instant of a shift change, or the crew's supervisor
  # restarting. Rather than drop the container, the warehouse checks this one
  # itself; the next one goes to a clerk again.
  defp route(state, ship, container, {}) do
    _checksum = Station.Clerk.check(container)
    Metrics.add(:inspected, 1)
    store(state, ship, container)
  end

  defp route(state, ship, container, crew) do
    clerk = elem(crew, rem(state.next, tuple_size(crew)))
    InspectionCrew.dispatch(clerk, ship, container)
    %{state | next: state.next + 1}
  end

  defp store(state, ship, container) do
    Metrics.add(:accepted, 1)
    if ship, do: Leaderboard.record(ship, container.type)

    bytes = Map.fetch!(state.sizes, container.type)

    state =
      %{
        state
        | cargo: :queue.in({ship, container}, state.cargo),
          count: state.count + 1,
          bytes: state.bytes + bytes
      }

    Metrics.add(:stored, 1)
    Metrics.add(:stored_bytes, bytes)
    :ets.update_counter(@shelf, container.type, 1)

    state
  end

  # Dropping references is not the same as giving the memory back: the process
  # heap keeps its size until it is collected, and a GenServer holding hundreds
  # of megabytes may sit on them for a long time. That would quietly break the
  # producer/consumer demo, where dispatching haulers has to make the memory
  # fall while somebody is watching. So once enough has been hauled away, the
  # warehouse collects its own garbage - which costs it a pause, in its own
  # process, exactly like it would in production.
  defp collect_garbage(%{bytes: bytes, gc_watermark: watermark} = state)
       when bytes < watermark - @gc_threshold do
    :erlang.garbage_collect()
    %{state | gc_watermark: bytes}
  end

  defp collect_garbage(%{bytes: bytes, gc_watermark: watermark} = state) when bytes > watermark do
    %{state | gc_watermark: bytes}
  end

  defp collect_garbage(state), do: state

  defp clear_shelf do
    for type <- Map.keys(Cargo.presets()), do: :ets.insert(@shelf, {type, 0})
    :ok
  end

  defp take(state, 0, acc), do: {Enum.reverse(acc), state}

  defp take(state, count, acc) do
    case :queue.out(state.cargo) do
      {{:value, {_ship, container} = entry}, rest} ->
        bytes = Map.fetch!(state.sizes, container.type)
        Metrics.sub(:stored, 1)
        Metrics.sub(:stored_bytes, bytes)
        :ets.update_counter(@shelf, container.type, -1)

        state = %{state | cargo: rest, count: state.count - 1, bytes: state.bytes - bytes}
        take(state, count - 1, [entry | acc])

      {:empty, _} ->
        {Enum.reverse(acc), state}
    end
  end
end
