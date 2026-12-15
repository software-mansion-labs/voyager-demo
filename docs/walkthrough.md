# Walking through the station with Voyager

How to run the station on a laptop, attach Voyager to it and show each thing
Voyager does on something that is really happening. The short versions of
these scripts are on the cards at `/ops`; this is the long version, with what
you should see and the numbers to expect.

Numbers below were measured on an Apple Silicon laptop with 15 schedulers,
Voyager 0.3.0. One inspection took about 275 ms there. A different machine
moves every number in proportion; `mix station.calibrate` prints its own.

## 1. Run it

```bash
mix setup
iex --name station@127.0.0.1 --cookie station -S mix phx.server
```

| Screen | URL |
| --- | --- |
| Television | `http://localhost:4000/tv` |
| Staff panel | `http://localhost:4000/ops` (user `ops`, password `ops`) |
| A visitor's phone | `http://localhost:4000/` - docks a ship and lands on `/ship` |
| Leaderboard | `http://localhost:4000/leaderboard` |

In Voyager: **Direct**, node name `station@127.0.0.1`, `--name`, cookie
`station`. Tick **Remember cookie** so the next connect is one click and an
agent can connect without you.

Keep three windows side by side: Voyager, `/tv` and `/ops`. Every scenario is
"press a button on `/ops`, find it in Voyager, fix it on `/ops`, see it fixed
in Voyager".

To use a phone on the same wifi, start with `BIND_IP=0.0.0.0` in front of the
command. The QR code on the television then carries the laptop's address on
that network; with the default loopback binding it points at `localhost` and
only works on the laptop itself. `STATION_DOCK_URL` overrides a wrong guess.

**Before each scenario** press CLEAR WAREHOUSE on `/ops` if the last one left
cargo or a queue behind. Scenarios set the knobs; they do not empty anything.

## 2. The scenarios

### A. A first look (Steady state)

Press **STEADY STATE**: 1 clerk, 2 freighters, 2 haulers.

1. **Node Info.** Memory flat, run queues at zero, atoms and processes far
   below their limits. This is the baseline.
2. **Supervision tree**, application `station`. `Station.Supervisor` holds the
   plumbing; `Station.Game` holds everything a visitor can touch. Under it:
   `Station.InspectionCrew` with `clerk_01`, `Station.DockingBay`, and
   `Station.TrafficControl` with the freighter and hauler lines.
3. **Open `/` in a browser tab.** A `ship_*` node appears under
   `Station.DockingBay` on the next refresh. Open it: the label is
   `{:ship, "<cargo>"}`, and **Monitors** lists the LiveView process behind
   that tab. Close the tab; five seconds later the ship is gone from the tree.
4. **Processes**, sorted by message queue length: everything at zero.

What it shows: the tree, the details panel, labels, monitors, Node Info.

### B. Finding a bottleneck (Growing inspection queue)

Press **GROWING INSPECTION QUEUE**: 1 clerk, 8 freighters.

1. **Processes**, sort by message queue length. `clerk_01` is on top and
   climbing: about 40 after 25 seconds. `Station.Warehouse` stays at zero,
   which is the first surprise - the obvious suspect is not the culprit.
2. **Open `clerk_01`.** Status `running`, priority `low`, and
   `current_function` inside `Station.Cargo.inspect_container/1`: that one
   line says what it is busy with. Reductions never stop.
3. **Messages.** Each entry is `{:"$gen_cast", {:inspect, nil, %{type: ..., id:
   ..., payload: [...]}}}` - a whole container waiting in the mailbox. That is
   why the process's memory grows with its queue.
4. **State.** The request times out. Say why: asking a process for its state
   is a message, and it queues behind 40 containers. Then open
   `Station.Warehouse` and fetch its state - instant, it is idle.
5. **Tracing**, to turn the queue into arithmetic. New session:
   `Station.Cargo.inspect_container/1`, return values on, arguments off.
   Every call takes the same ~275 ms and every one runs on `clerk_01`: one
   clerk clears about 3.6 containers a second. Eight freighters send about 5.
   The queue has to grow, by about one and a half a second.
6. **Fix it live:** CREW under INSPECTION. New `clerk_02`... appear in
   Processes and in the tree, the trace shows the calls spread over them, and
   the queues drain.

What it shows: process list ranking, Process Info (info, messages, state),
tracing with durations and per-process counts.

### C. Finding a fat process (Warehouse filling up)

Press **WAREHOUSE FILLING UP**: 2 clerks, 8 freighters, 1 slow hauler. This
one takes a few minutes to fill; start it before you need it.

1. **Processes**, sort by memory. `Station.Warehouse` climbs to the top.
2. **Open it, State.** A queue of containers under `cargo`, a `count` and
   `bytes` that grow between refreshes. Everything accepted is kept here.
3. **Television:** the bay window fills. At FULL the warehouse stops
   receiving, and its own `message_queue_len` starts to climb in Voyager -
   containers waiting at the door. **Messages** shows them.
4. **Fix it live:** x4 under HAULERS. Memory turns around in Processes.

What it shows: state inspection, the term inspector on a large state,
backpressure as a mailbox.

### D. More processes is not more CPU (CPU bottleneck)

This one needs a machine with two cores. On a laptop, restart the station
with two schedulers:

```bash
iex --erl "+S 2" --name station@127.0.0.1 --cookie station -S mix phx.server
```

Press **CPU BOTTLENECK**: 8 clerks, 8 freighters, a container every 300 ms.

1. **Processes**, sort by message queue length. All eight clerks have the
   same queue and it grows on all of them together: about 48 each after 20
   seconds.
2. **Status column.** One or two clerks are `running`; the rest are
   `runnable` - ready to work, with no scheduler to run them.
3. **Node Info**, schedulers. Two online, run queues stacked at 3 to 4 each.

With the default 15 schedulers the same button shows nothing: eight clerks
keep up. That contrast is the lesson, if you have time to show both.

What it shows: scheduler and run queue data, process status.

### E. Finding a bug (Flaky scanner)

Press **FLAKY SCANNER**: 1 clerk, 3 freighters, scanner fault 50%.

1. **Processes.** `clerk_01`'s queue climbs, slowly: about 19 after 45
   seconds. Three freighters are two thirds of what one clerk can clear, so
   it should not. Open `clerk_01`: running, healthy, state unremarkable.
   Nothing in Process Info says what is wrong. That is the point.
2. **Tracing.** New session on `Station.Cargo.inspect_container/1`, return
   values on, arguments off, 200 events. Start.
3. **The event log.** Calls end two ways: a return with a checksum, or an
   exception. Click an exception: `RuntimeError`, `scanner misread ice
   container 44`. In 15 seconds: about 45 calls, 27 returns, 17 exceptions.
   The Outcome chart shows the same split.
4. **Durations.** The failed calls take as long as the good ones, ~275 ms.
   Each failure costs a whole inspection - that is where the capacity went.
5. **Who retries?** Edit the session: module `Station.Clerk`, any function,
   scope **local**. `check/1` is called about twice as often as
   `handle_cast/2` (21 to 9 in six seconds): the clerk inspects a misread
   container again. No log line, no crash, no error anywhere - only the trace.
6. **Narrow it.** Back on `inspect_container/1`, add a match spec:

   ```elixir
   fn [%{type: "ice", id: id}] -> message({"ice", id}) end
   ```

   Only ice containers are traced, and each event carries `{"ice", 64}`
   instead of the container. Or limit the session to `clerk_01`'s pid.
7. **Fix it live:** SCANNER FAULT to 0 under INSPECTION. Resume the session:
   the exceptions stop. In Processes the queue is gone within ten seconds.

What it shows: tracing end to end - returns and exceptions, durations, the
details panel, scope, match specs, pid filters, resuming a session.

Keep arguments off unless you narrow first. A machinery container is 1,024
binaries, and a captured call carries all of it.

### F. ETS

No preset; any scenario with traffic will do, and the leaderboard needs at
least one visitor's ship to have delivered.

1. **ETS**, the table list: `station_leaderboard`, `station_manifest`,
   `station_warehouse_shelf`, `station_ship_status`,
   `station_freighter_status`, `station_hangar`, each with owner, type and
   size.
2. **`station_leaderboard`** (`set`): one row per ship, `{ship, cargo,
   containers, last_delivery}`. Look a ship up by key - the name on the
   phone without the `ship_` prefix.
3. **`station_manifest`** (`bag`): look up the key `ice` and get every ship
   that ever delivered ice, many rows under one key.
4. **Copy search prompt**, paste into a coding agent, ask for ships with
   more than 50 containers. The agent writes the match spec.
5. **What survives.** In the station's `iex`: `Station.OpsPanel.restart_warehouse()`.
   The warehouse's pid changes in the tree, the shelf table is recreated
   empty, `station_leaderboard` does not move.

## 3. Two people at once

Two Voyagers can attach to one station and trace it at the same time. Two
rules, both checked against a running station with Voyager's own agent:

- **Give each Voyager its own node name.** Every Voyager calls itself
  `voyager@127.0.0.1` unless told otherwise. When a second one with the same
  name connects, the station drops the first: its session ends and its
  tracing session is lost. Set a different suffix on each machine under
  **Settings → Distribution** (`voyager_anna`, `voyager_piotr`).
- **Only one all-processes trace at a time.** A second session that traces
  all processes is refused while the first runs (`all_processes_busy`). A
  session limited to chosen pids always fits next to it, up to five sessions
  on the node. So: one person traces everything, the other picks `clerk_01`.

Each session gets only its own events; they do not see each other's.
Process Info, ETS and Node Info have no such limit.

To try it on one laptop, run a second Voyager with another suffix, or have a
colleague connect over the network: start the station with a routable name
(`--name station@<laptop-ip>`) and they connect **Direct** to that name with
the same cookie.

## 4. Asking an agent

Turn on **Settings → MCP Server** in Voyager and add it to your agent from
the same page. Then the prompts below work as written. The agent never sees
the cookie, and a tracing session it proposes opens as a form in Voyager
that you accept.

**Connect**

> List the saved Voyager connections and connect to station@127.0.0.1.

**Is it healthy?** (any scenario)

> Give me a health check of the connected node: memory, schedulers, run
> queues, and how close it is to its process, atom and ETS limits. One
> paragraph, then anything that looks wrong.

**Find the bottleneck** (scenario B)

> Something on this node is falling behind. Find the process with the longest
> message queue, tell me what it is doing right now and what is waiting in
> its mailbox. Do not fetch its state.

Follow with:

> Why would fetching that process's state time out?

**Explain a process** (with a ship docked)

> Find the ship processes on the node. For one of them, tell me its label,
> what it holds in its state, and which processes it monitors.

**Compare two processes** (scenario C)

> Compare Station.Warehouse with clerk_01: memory, message queue,
> reductions. Which one is holding the cargo, and how do you know?

**Query ETS**

> In the station_leaderboard table, which ships delivered more than 50
> containers? Then look up which ships have carried ice in station_manifest.

**Find something to trace**

> Which functions does Station.Cargo export, and which of them would you
> trace to see how long an inspection takes?

**Find the bug** (scenario E)

> clerk_01's queue keeps growing although traffic is light. Trace
> Station.Cargo.inspect_container/1 with return values for 30 seconds, without
> capturing arguments, then tell me how many calls there were, how many
> failed, how long they took, and what the failures say.

Accept the form in Voyager. Follow with:

> Now trace Station.Clerk with local scope for 10 seconds and explain what
> the clerk does when an inspection fails.

**Confirm the fix** (after setting the scanner fault to 0)

> I changed something. Run the same trace again and compare it with the last
> session: are there still failures?

**Narrow a trace**

> Trace only inspections of ice containers, and put the container id in each
> event instead of capturing the arguments.

**One prompt for the whole diagnosis** (scenario B or E, nothing else said)

> You are connected to a node that feels slow. Investigate with the Voyager
> tools - node info first, then processes, then a trace if you need one - and
> tell me the single most likely cause, with the evidence for it.

## 5. Checklist

A full pass, about twenty minutes. Tick each as you see it.

- [ ] Voyager connects to `station@127.0.0.1` and Node Info shows the node
- [ ] A: a ship appears in the tree when `/` is opened, with a label and a monitor
- [ ] B: `clerk_01` tops the queue ranking; its messages are containers; its state times out
- [ ] B: the trace shows one process and a constant duration; CREW drains the queue
- [ ] C: `Station.Warehouse` tops the memory ranking; its state shows the cargo
- [ ] D (with `+S 2`): eight clerks, most `runnable`, run queues stacked
- [ ] E: the trace shows exceptions with `scanner misread`; local scope shows the retry
- [ ] E: with the fault at 0 the exceptions stop and the queue drains
- [ ] F: key lookup in `station_leaderboard`, many rows under `ice` in `station_manifest`
- [ ] F: the leaderboard survives `restart_warehouse()`
- [ ] Two Voyagers with different suffixes both stay connected
- [ ] A second all-processes trace is refused; a pid-limited one runs beside the first
- [ ] The agent connects, finds `clerk_01`, and reports the failures from a trace
