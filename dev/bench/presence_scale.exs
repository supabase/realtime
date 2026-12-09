# Scale test for the presence backends. It grows one part of a workload, step by step, until a
# presence SLO fails, and it reports the last step that passed. It runs Rollcall and Phoenix on the
# same workload.
#
# Start the database, then run the script. It runs this file and writes the results and the report:
#
#     mise run db-start
#     dev/scripts/presence-scale.sh --tenants 100 --entries 1000 --changes-per-s 10
#
# The results go to _build/presence_scale/latest.json, or to the file of `--out`. The report goes
# next to the results, with the extension .html.
#
# Comparing with a baseline
#
# Run the baseline on the code to compare against, with a label. Then run the change with
# `--compare`. The report shows the runs of the baseline as dashed lines next to the runs of the
# change. Use the same settings for both runs.
#
#     dev/scripts/presence-scale.sh --label main --out _build/presence_scale/main.json
#     # change the code
#     dev/scripts/presence-scale.sh --backends rollcall --compare _build/presence_scale/main.json
#
# `--report` renders the report of a results file again and runs nothing. It takes `--compare`.
#
#     dev/scripts/presence-scale.sh --report _build/presence_scale/latest.json --compare _build/presence_scale/main.json
#
# `--compare` takes more than one baseline, separated by commas. The report shows the first as
# dashed lines and the second as dotted lines.
#
#     dev/scripts/presence-scale.sh --report _build/presence_scale/latest.json \
#       --compare _build/presence_scale/main.json,_build/presence_scale/previous.json
#
# The workload
#
# A channel is a process that is bound to one topic. It does what a Realtime channel does. It
# subscribes to its topic, reads the state of the topic, and tracks its own entry. So a channel is
# one subscriber and one entry. After the join it makes changes: it updates its entry, or it removes
# the entry and adds it back.
#
# The settings give the first step of each run: the number of tenants, the number of entries and the
# changes each second. dev/bench/presence_scale/plan.exs spreads the entries over the tenants, the
# topics and the nodes. The sizes of the tenants and the sizes of the topics follow power laws, and
# each channel is on a node at random. A change picks a channel at random.
#
# The runs
#
# A run grows one part of the workload and holds the rest. It goes on until a step fails. A run
# also ends after `--steps` steps, and it leaves out a step that needs more than `--max-entries`
# entries, so that it does not exhaust the machine. The results list the steps that a run left out,
# and the report shows them in the table of the limits.
#
#   more-tenants     each step has twice the copies of the tenants of the first step. The tenant
#                    sizes stay the same, and so does the largest tenant. More tenants give more
#                    trackers. The entries and the changes grow with the tenants.
#   larger-tenants   the entries double at each step, in the same tenants. The changes grow with the
#                    entries.
#   larger-topics    each step groups the same entries into larger topics. A topic is never larger
#                    than its tenant, so the run has 4 times the entries of the first step, in the
#                    same tenants. The changes stay at `--changes-per-s`. The run makes a plan for
#                    each value of `--topic-exponents`. The figure of a step is the number of
#                    subscribers that get a change, on average, and the steps run from the lowest
#                    figure to the highest.
#   more-changes     the changes each second double at each step. The entries grow, in
#                    the same tenants, when the step needs more of them: the server limits the
#                    presence messages of one client, so a rate needs enough entries to make it. The
#                    changes then land on the same trackers.
#   more-changes-large-topics
#                    the changes each second double at each step, with the entries of the first
#                    step in topics of topic exponent -4.0. Almost each tenant is one topic. The run
#                    ends at the last rate that these entries can make.
#
# A step whose workload differs from the previous step starts a fresh cluster and joins all its
# channels. Steps that follow each other with the same workload share one cluster.
#
# A join sends a diff to every subscriber of its topic. A backend can still have these diffs in its
# queues when the joins are done. Before the first step on a cluster, the script waits until no
# Rollcall tracker or publisher mailbox has more than 10 messages, for at most 2 minutes. The step
# records this wait as its settle time. The script does not see the queues of Phoenix, so a Phoenix
# step has a settle time near 0.
#
# What a step does
#
# The load runs for `--warmup-s` seconds without a record, and then for `--stage-s` seconds with a
# record. The load is open: the number of changes that are due follows the rate and does not wait
# for the backend. Then the load stops, the step waits until the channels have made every change
# that was due, and it waits until the nodes hold the same entries. The record stays open during
# these waits, so a diff that arrives late is still counted.
#
# What a step measures
#
#   track latency    the time of each track, update and untrack call, from the server event
#                    `[:realtime, :presence, :track, :duration]`. A call that fails counts as the
#                    slowest call.
#   notify latency   the time from a track call on one node to the dispatch of its diff to a
#                    subscriber on another node, from the server event
#                    `[:realtime, :presence, :notify, :latency]`. The server stamps a sample of the
#                    track calls. A stamped call gives one sample for each subscriber on another
#                    node, so the samples of one call are close to each other. The step sets the
#                    sample rate so that it gets about `--notify-samples-per-s` samples each second,
#                    and it stamps at least 1% of the calls. Only a topic with entries on more than
#                    one node gives this figure. The server does not time a diff that takes more
#                    than 30 s. Such a diff counts as a diff of 30 s.
#   publish          the calls to the publish function of the Rollcall transport: their number, mean
#                    time and longest time, from the server event `[:rollcall, :tracker, :publish]`.
#   mailboxes        the longest mailbox of a Rollcall tracker and of a Rollcall publisher. Each node
#                    samples them once a second during the record.
#   memory           the largest memory of each node during the record, from `:erlang.memory(:total)`
#                    once a second. The step has the sum over the nodes and the largest node. The
#                    clients run on the nodes, so the sum is the memory of the whole test. The results
#                    also have the physical memory of the machine.
#   machine          the load average at the start of the step, and the CPU that the processes
#                    outside the test used at the end of the record, in cores. A step is busy when
#                    the processes outside the test used more than three cores. An idle desktop
#                    uses one or two. The load average also counts the test itself, so it does not
#                    show the other work alone.
#
# A step fails when one of these is true:
#
#   track SLO           less than 99.9% of the calls are good. A call of 250 ms or less is good. A
#                       call of 500 ms or less is half good.
#   notify SLO          less than 99% of the diffs are good. A diff of 3 s or less is good. A diff of
#                       5 s or less is half good.
#   nodes not in sync   the nodes that hold a tenant do not hold the same entries of it within
#                       `--sync-s` seconds after the load stops. In the Rollcall mode a node holds a
#                       tenant when it has a channel of the tenant. In the Phoenix mode every node
#                       holds every tenant.
#   load not reached    the channels did not keep up with the changes that were due, so the step did
#                       not apply the load that it reports.
#   channels could not join   a channel did not join, or the nodes did not hold the same entries
#                       after the joins. The step has no figures.
#   nodes disconnected  a node lost its connection to the other nodes during the step. Under load a
#                       node can fail to answer the distribution ticks in time. The step has no
#                       figures.
#   crashed             the step raised an error that has no other label. The log has the error.
#
# The report explains each failure in a table under the limits.
#
# The limits of the two SLOs are the limits of the presence SLOs of the service.
#
# Settings
#
#   --nodes             nodes in the cluster, default 4. Each node gets an equal share of the cores
#                       of the machine as schedulers. A node needs at least 2, so that a backend can
#                       run processes in parallel. Keep some cores free for the database.
#   --tenants           tenants in the first step, default 2000
#   --entries           entries in the first step, default 80000
#   --changes-per-s     changes each second in the first step, across the cluster, default 800
#   --tenant-exponent   exponent of the tenant sizes, default 1.2
#   --topic-exponent    exponent of the topic sizes, default 2.5
#   --topic-exponents   the values for the larger-topics run, default
#                       2.5,2.0,1.5,1.0,0.5,0.0,-0.5,-1.0,-2.0,-4.0
#   --seed              seed of the plan, default 1
#   --runs              a comma-separated list of the runs, default all five
#   --steps             the most steps of a run, default 12
#   --max-entries       the most entries of a step, default 1300000. A step uses about 16 KB for
#                       each entry, so the default fits a machine with 32 GB of memory.
#   --backends          rollcall, phoenix, or both separated by a comma. Default: both.
#   --stage-s           seconds of the recorded part of a step, default 60
#   --warmup-s          seconds of the warm-up of a step, default 5
#   --drain-s           seconds to wait for the channels to make the changes that were due, default 30
#   --sync-s            seconds to wait for the nodes to hold the same entries, default 15
#   --notify-samples-per-s  notify latency samples each second, default 5000
#   --out               path of the results file
#   --label             the name of this run in a report. The default is the ticket id in the name
#                       of the branch, such as REAL-1332, or the name of the branch.
#   --compare           path of the results file of a baseline, or a comma-separated list of paths.
#                       The first baseline has dashed lines in the report, the second dotted lines.
#   --report            path of a results file. The script renders its report and runs nothing.
#
# The results record the commit, the branch and whether tracked files had changes.
#
# Set PRESENCE_POOL_SIZE for the number of Phoenix shards on each node.
#
# Set TENANT_CACHE_EXPIRATION_IN_MS for the life of an entry in the tenant cache. The default of the
# script is 1 hour. All the tenants go into the cache when the script creates them, so they all
# expire at the same time. A refresh of thousands of tenants at once overloads the database pool,
# and the lookups that fail stop the processes that made them. The creation and the join of a large
# step take more than 5 minutes, so the expiry must be longer than one step.
#
# The script creates tenants named presencescale-N in the dev database and deletes them afterwards.
# It also adds the two presence feature flags, switched off, if the database lacks them.

defmodule PresenceScale do
  @moduledoc false

  alias PresenceScale.Plan
  alias PresenceScale.Report

  @dir Path.expand("presence_scale", __DIR__)
  @flags ["presence_rollcall_primary", "presence_rollcall_shadow"]
  @tenant_prefix "presencescale"
  @gen_rpc_base 5490
  @rpc_timeout 600_000
  @phoenix_shards 150
  @tenant_cache_ms 3_600_000
  @runs [:more_tenants, :larger_tenants, :larger_topics, :more_changes, :more_changes_large_topics]
  # After the joins, the first step waits until no tracker or publisher mailbox has more than this many
  # messages, for at most this many seconds. See `await_settle/1`.
  @settled_messages 10
  @settle_timeout_s 120
  # The larger-topics run has this many times the entries of the first step.
  @topic_entries_factor 4
  # The topic exponent of the more-changes-large-topics run. Almost each tenant is one topic.
  @large_topic_exponent -4.0
  @backends [:rollcall, :phoenix]
  @shape_keys [:nodes, :tenants, :entries, :tenant_exponent, :topic_exponent, :seed]
  # A node keeps the record of at most 31 steps on one cluster. See `@max_stages` in node.exs.
  @max_steps 31

  # The channels that join at once on a node during the setup.
  @join_batch 250
  @sinks 4
  @meta_bytes 32
  # The share of the changes that remove an entry and add it back. The rest update an entry.
  @rejoin_share 0.5
  # The tenants of one digest call.
  @digest_batch 300
  @setup_sync_s 180
  # The lowest share of the track calls that get a stamp.
  @least_sample_rate 0.01

  @track_slo %{good_ms: 250, limit_ms: 500, objective: 0.999}
  @notify_slo %{good_ms: 3000, limit_ms: 5000, objective: 0.99}

  @switches [
    nodes: :integer,
    tenants: :integer,
    entries: :integer,
    changes_per_s: :float,
    tenant_exponent: :float,
    topic_exponent: :float,
    topic_exponents: :string,
    seed: :integer,
    runs: :string,
    steps: :integer,
    max_entries: :integer,
    backends: :string,
    stage_s: :integer,
    warmup_s: :integer,
    drain_s: :integer,
    sync_s: :integer,
    notify_samples_per_s: :integer,
    out: :string,
    label: :string,
    compare: :string,
    report: :string
  ]

  @base_settings %{
    nodes: 4,
    tenants: 2000,
    entries: 80_000,
    changes_per_s: 800.0,
    tenant_exponent: 1.2,
    topic_exponent: 2.5,
    topic_exponents: [2.5, 2.0, 1.5, 1.0, 0.5, 0.0, -0.5, -1.0, -2.0, -4.0],
    seed: 1,
    runs: @runs,
    steps: 12,
    max_entries: 1_300_000,
    backends: @backends,
    stage_s: 60,
    warmup_s: 5,
    drain_s: 30,
    sync_s: 15,
    notify_samples_per_s: 5000,
    out: nil,
    label: nil,
    compare: nil,
    report: nil
  }

  ## Entry point

  def main(argv) do
    settings = parse_settings(argv)
    baselines = if settings.compare, do: settings.compare |> String.split(",") |> Enum.map(&read_results/1), else: []

    if settings.report do
      html = settings.report |> read_results() |> Report.render(baselines)
      path = Path.rootname(settings.report) <> ".html"
      File.write!(path, html)
      step("Report written to #{path}")
    else
      run_all(settings, baselines)
    end
  end

  defp run_all(settings, baselines) do
    code = code()

    # The app config reads PRESENCE_POOL_SIZE, and its default is 10. The peers copy this config.
    unless System.get_env("PRESENCE_POOL_SIZE"),
      do: Application.put_env(:realtime, :presence_pool_size, @phoenix_shards)

    # The app config reads TENANT_CACHE_EXPIRATION_IN_MS, and its default is 30 seconds.
    unless System.get_env("TENANT_CACHE_EXPIRATION_IN_MS"),
      do: Application.put_env(:realtime, :tenant_cache_expiration, @tenant_cache_ms)

    result = %{
      started_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      label: settings.label || label(code),
      code: code,
      machine: machine(),
      settings: settings,
      slos: %{track: @track_slo, notify: @notify_slo},
      phoenix_shards: Application.get_env(:realtime, :presence_pool_size),
      tenant_cache_ms: Application.get_env(:realtime, :tenant_cache_expiration),
      first_step: Plan.build(Map.take(settings, @shape_keys)).facts,
      runs: []
    }

    step("Do not run other heavy work on this machine. Load average at the start: #{load_average()}")

    # The results are written after each run. A run that crashes does not discard the runs before it.
    result =
      for run <- settings.runs, steps = steps(run, settings), backend <- settings.backends, reduce: result do
        result ->
          result = %{result | runs: result.runs ++ [run(run, backend, steps, settings)]}
          write(result, settings, baselines)
          result
      end

    {json, html} = write(result, settings, baselines)
    step("Results written to #{json}")
    step("Report written to #{html}")
  end

  defp write(result, settings, baselines) do
    json = settings.out || Path.join([File.cwd!(), "_build", "presence_scale", "latest.json"])
    html = Path.rootname(json) <> ".html"
    result = result |> Jason.encode!() |> Jason.decode!()

    File.mkdir_p!(Path.dirname(json))
    File.write!(json, Jason.encode!(result, pretty: true))
    File.write!(html, Report.render(result, baselines))
    {json, html}
  end

  defp read_results(path), do: path |> File.read!() |> Jason.decode!()

  # The code that runs. `dirty` is true when tracked files have changes that are not committed.
  defp code do
    %{
      commit: cmd("git", ["rev-parse", "HEAD"]),
      branch: cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"]),
      dirty: cmd("git", ["status", "--porcelain", "--untracked-files=no"]) not in [nil, ""]
    }
  end

  # The ticket id in the name of the branch, or the name of the branch.
  defp label(%{branch: nil}), do: "this run"

  defp label(%{branch: branch}) do
    case Regex.run(~r/real-\d+/i, branch) do
      [id] -> String.upcase(id)
      nil -> branch
    end
  end

  ## Settings

  defp parse_settings(argv) do
    {given, rest} = OptionParser.parse!(argv, strict: @switches)
    if rest != [], do: raise("unexpected argument #{Enum.join(rest, " ")}")

    settings =
      @base_settings
      |> Map.merge(Map.new(given))
      |> Map.update!(:runs, &names(&1, @runs, "--runs"))
      |> Map.update!(:backends, &names(&1, @backends, "--backends"))
      |> Map.update!(:topic_exponents, fn
        text when is_binary(text) -> text |> String.split(",") |> Enum.map(&float/1) |> Enum.uniq()
        values -> values
      end)

    if settings.steps > @max_steps, do: raise("--steps is #{settings.steps}, it must be at most #{@max_steps}")

    for key <- [:nodes, :tenants, :entries, :steps, :stage_s, :sync_s, :notify_samples_per_s], settings[key] < 1 do
      raise "--#{dashed(key)} is #{settings[key]}, it must be at least 1"
    end

    if settings.changes_per_s <= 0, do: raise("--changes-per-s is #{settings.changes_per_s}, it must be above 0")

    if settings.entries < settings.tenants do
      raise "--entries is #{settings.entries} and --tenants is #{settings.tenants}. Each tenant needs at least one entry"
    end

    settings
  end

  # A setting that is a comma-separated list of names, such as `more-tenants,more-changes`.
  defp names(text, allowed, switch) when is_binary(text) do
    for name <- String.split(text, ",") do
      name = name |> String.trim() |> String.replace("-", "_")

      Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
        raise "#{switch} has #{name}. Use #{Enum.map_join(allowed, ", ", &dashed/1)}"
    end
  end

  defp names(values, _allowed, _switch), do: values

  defp float(text) do
    case Float.parse(String.trim(text)) do
      {value, ""} -> value
      _ -> raise "--topic-exponents has #{text}, which is not a number"
    end
  end

  defp dashed(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  ## Runs and steps

  # The steps of a run. A step has the value that the run grows, the settings of its plan, and its
  # changes each second.
  # Copies of the tenants of the first step. The tenant sizes, and so the largest tenant, stay the
  # same. The entries grow with the tenants.
  defp steps(:more_tenants, s) do
    for factor <- factors(s) do
      changed = %{tenants: s.tenants * factor, entries: s.entries * factor, copies: factor}
      step(s, changed, s.tenants * factor, "tenants")
    end
  end

  defp steps(:larger_tenants, s) do
    for factor <- factors(s), do: step(s, %{entries: s.entries * factor}, s.entries * factor, "entries")
  end

  # The exponent sets how the plan groups the entries, and it is hard to read. The figure of the
  # step is what the grouping does to the load: the subscribers that get a change, on average. The
  # figure comes from the plan, so the step keeps its plan and each backend uses it.
  #
  # A topic is never larger than its tenant, so the run has `@topic_entries_factor` times the entries
  # of the first step, in the same tenants. The changes stay at `--changes-per-s`.
  defp steps(:larger_topics, s) do
    entries = s.entries * @topic_entries_factor

    steps =
      for exponent <- s.topic_exponents do
        changed = %{entries: entries, topic_exponent: exponent}
        plan = Plan.build(s |> Map.take(@shape_keys) |> Map.merge(changed))
        subscribers = Float.round(plan.facts.subscribers_for_each_change, 1)

        %{
          step(s, changed, subscribers, "")
          | changes_per_s: s.changes_per_s,
            label:
              "#{number_text(subscribers)} subscribers for each change, #{number_text(s.changes_per_s)} changes each second"
        }
        |> Map.put(:plan, plan)
      end

    Enum.sort_by(steps, & &1.x)
  end

  defp steps(:more_changes, s) do
    for factor <- factors(s) do
      changes = s.changes_per_s * factor
      entries = max(s.entries, entries_for(changes))

      %{
        step(s, %{entries: entries}, changes, "")
        | changes_per_s: changes,
          label: "#{number_text(changes)} changes each second, #{entries} entries"
      }
    end
  end

  # The entries of the first step, in topics that are almost as large as their tenants. A rate that
  # needs more entries than the first step is not a step of this run, because more entries give
  # larger topics.
  defp steps(:more_changes_large_topics, s) do
    for factor <- factors(s), changes = s.changes_per_s * factor, entries_for(changes) <= s.entries do
      %{
        step(s, %{topic_exponent: @large_topic_exponent}, changes, "")
        | changes_per_s: changes,
          label: "#{number_text(changes)} changes each second, topic exponent #{@large_topic_exponent}"
      }
    end
  end

  # The fewest entries that can make `changes` changes each second. The server lets a client send
  # `max_calls` presence messages in `window_ms`. A channel has one entry, and a change is one message
  # (an update) or two (an untrack and a track).
  defp entries_for(changes) do
    limit = Application.get_env(:realtime, :client_presence_rate_limit, max_calls: 5, window_ms: 30_000)
    ceil(changes * (1 + @rejoin_share) * limit[:window_ms] / 1000 / limit[:max_calls])
  end

  # A run doubles what it grows at each step.
  defp factors(settings), do: for(i <- 0..(settings.steps - 1), do: Integer.pow(2, i))

  # The changes grow with the entries, so the changes for each entry stay the same.
  defp step(settings, changed, x, unit) do
    shape = settings |> Map.take(@shape_keys) |> Map.merge(changed)
    changes = settings.changes_per_s * shape.entries / settings.entries

    %{
      x: x,
      shape: shape,
      changes_per_s: changes,
      label: "#{number_text(x)} #{unit}, #{number_text(changes)} changes each second"
    }
  end

  # The steps of one run on one backend. Steps that follow each other with the same plan share a
  # cluster.
  defp run(run, backend, steps, settings) do
    step("Run #{dashed(run)} on #{backend}")

    {steps, left_out} = Enum.split_with(steps, &(&1.shape.entries <= settings.max_entries))

    steps =
      steps
      |> Enum.chunk_by(& &1.shape)
      |> Enum.reduce_while([], fn chunk, done ->
        results = safe_chunk(chunk, backend, settings)
        done = done ++ results
        if Enum.any?(results, &(&1.failed != [])), do: {:halt, done}, else: {:cont, done}
      end)

    %{run: run, backend: backend, steps: steps, left_out: Enum.map(left_out, & &1.x)}
  end

  # A chunk that raises or exits before its first step is a result too. Its first step shows as a
  # failed step.
  defp safe_chunk(chunk, backend, settings) do
    run_chunk(chunk, backend, settings)
  rescue
    error -> [crashed(hd(chunk), nil, Exception.message(error))]
  catch
    kind, reason -> [crashed(hd(chunk), nil, "#{kind}: #{inspect(reason)}")]
  end

  # A step that raises or exits is a failed step. The steps before it on the cluster keep their
  # results.
  defp safe_step(ctx, step, number) do
    run_step(ctx, step, number)
  rescue
    error -> crashed(step, ctx.facts, Exception.message(error))
  catch
    kind, reason -> crashed(step, ctx.facts, "#{kind}: #{inspect(reason)}")
  end

  defp crashed(step, facts, message) do
    step("The step crashed: #{String.slice(message, 0, 300)}")

    %{
      x: step.x,
      changes_per_s: step.changes_per_s,
      topic_exponent: step.shape.topic_exponent,
      facts: facts,
      failed: [crash_label(message)],
      error: message
    }
  end

  # A call to a node that lost its connection fails with `:noconnection`. Under load a node can miss
  # the distribution ticks of the other nodes, and they then drop the connection.
  defp crash_label(message) do
    if String.contains?(message, "noconnection"), do: "nodes disconnected", else: "crashed"
  end

  defp run_chunk(chunk, backend, settings) do
    shape = hd(chunk).shape
    plan = hd(chunk)[:plan] || Plan.build(shape)
    facts = plan.facts

    step(
      "#{facts.tenants} tenants, #{facts.entries} entries, #{facts.topics} topics. The largest tenant has " <>
        "#{facts.largest_tenant} entries and the largest topic has #{facts.largest_topic}."
    )

    cluster = start_cluster(shape.nodes)

    try do
      prepare_tenants(cluster.nodes, backend, facts.tenants)
      ctx = %{settings: settings, nodes: cluster.nodes, layout: layout(plan, cluster.nodes, backend), facts: facts}

      case try_setup(ctx) do
        :ok ->
          settle_ms = await_settle(ctx.nodes)

          chunk
          |> Enum.with_index(1)
          |> Enum.reduce_while([], fn {step, number}, done ->
            result = safe_step(ctx, step, number)
            if result.failed == [], do: {:cont, done ++ [result]}, else: {:halt, done ++ [result]}
          end)
          |> List.update_at(0, &Map.put(&1, :settle_ms, settle_ms))

        {:error, message} ->
          step("The channels could not join: #{String.slice(message, 0, 300)}")
          first = hd(chunk)

          [
            %{
              x: first.x,
              changes_per_s: first.changes_per_s,
              topic_exponent: first.shape.topic_exponent,
              facts: facts,
              failed: ["channels could not join"],
              error: message
            }
          ]
      end
    after
      step("Deleting the tenants and stopping the nodes")
      # The nodes must stop when the delete fails, or they hold the ports of the next cluster. The
      # next cluster deletes the tenants that stay.
      attempt("delete the tenants", fn -> delete_tenants(cluster.nodes) end)
      stop_cluster(cluster)
    end
  end

  # A join sends a diff to every subscriber of its topic. A backend that publishes outside the call
  # of the join can still have the diffs of the joins in its queues when the joins are done. The
  # first step waits until the longest Rollcall tracker and publisher mailbox on each node has at
  # most `@settled_messages` messages, so that it measures the changes and not the joins. Returns the
  # wait in milliseconds. A wait of `@settle_timeout_s` goes on to the step.
  defp await_settle(nodes) do
    started = System.monotonic_time(:millisecond)
    settle(nodes, started + @settle_timeout_s * 1000)
    settle_ms = System.monotonic_time(:millisecond) - started
    step("The queues settled after #{settle_ms} ms")
    settle_ms
  end

  defp settle(nodes, deadline) do
    longest = nodes |> parallel(&rpc(&1, PresenceScale.Node, :queues, [])) |> Enum.max()

    if longest > @settled_messages and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(250)
      settle(nodes, deadline)
    end
  end

  # A workload that the cluster cannot take in is a result of the run, not a crash of the script.
  defp try_setup(ctx) do
    setup(ctx)
  rescue
    error -> {:error, Exception.message(error)}
  end

  # What each node needs from the plan.
  #
  #   specs     the channels of the node, as `{tenant, sub_topic, key}`
  #   watched   the tenants that have a channel on the node
  #   held      the tenants that the node holds, each with all the topics of the tenant
  #   shares    the share of the channels that the node has. The node makes this share of the changes.
  defp layout(plan, nodes, backend) do
    node_of = nodes |> Enum.with_index(1) |> Map.new(fn {node, index} -> {index, node} end)

    channels =
      for {node, tenant, topic, key} <- plan.channels,
          do: {Map.fetch!(node_of, node), tenant_id(tenant), "t#{topic}", "k#{key}"}

    specs = Enum.group_by(channels, &elem(&1, 0), fn {_node, tenant, topic, key} -> {tenant, topic, key} end)

    topics =
      channels
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
      |> Map.new(fn {tenant, topics} -> {tenant, Enum.uniq(topics)} end)

    watched =
      Map.new(nodes, fn node ->
        {node, specs |> Map.get(node, []) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()}
      end)

    held =
      Map.new(nodes, fn node ->
        tenants = if backend == :phoenix, do: Map.keys(topics), else: watched[node]
        {node, for(tenant <- tenants, do: {tenant, Map.fetch!(topics, tenant)})}
      end)

    total = length(channels)

    %{
      specs: specs,
      watched: watched,
      held: held,
      shares: Map.new(nodes, fn node -> {node, length(Map.get(specs, node, [])) / total} end)
    }
  end

  ## Setup of the channels

  defp setup(%{nodes: nodes, layout: layout, facts: facts} = ctx) do
    parallel(nodes, fn node ->
      rpc(node, PresenceScale.Node, :init, [@sinks])
      rpc(node, PresenceScale.Node, :watch, [layout.watched[node]])
    end)

    # The channels join in batches. Each join sends its track to every channel that is already on
    # the topic, so a large topic cannot take all its joins at once.
    step("Joining #{facts.entries} channels")

    parallel(nodes, fn node ->
      for batch <- layout.specs |> Map.get(node, []) |> Enum.chunk_every(@join_batch) do
        rpc(node, PresenceScale.Node, :join, [batch, @meta_bytes])
      end
    end)

    case await_sync(ctx, @setup_sync_s) do
      %{ok: true} -> :ok
      %{tenants_apart: apart} -> raise "after #{@setup_sync_s} s the nodes differ on #{apart} tenants"
    end
  end

  ## One step

  defp run_step(%{settings: settings, nodes: nodes, layout: layout} = ctx, step, number) do
    rate = step.changes_per_s
    step("Step #{number}: #{step.label}")
    load = load_one()

    # A stamped call gives one sample for each subscriber on another node, and each sample is a
    # telemetry call in the backend. The sample rate keeps the samples near `--notify-samples-per-s`,
    # so the cost of the measurement stays small next to the fan-out. With large topics that needs
    # very few stamps, so the rate has a floor.
    samples_per_s = rate * max(ctx.facts.subscribers_on_other_nodes, 0.001)
    sample_rate = min(1.0, max(@least_sample_rate, settings.notify_samples_per_s / samples_per_s))

    parallel(nodes, fn node ->
      rpc(node, Application, :put_env, [:realtime, :presence_latency_sample_rate, sample_rate])
      rpc(node, PresenceScale.Node, :start_load, [rate * layout.shares[node], @rejoin_share])
    end)

    Process.sleep(settings.warmup_s * 1000)
    parallel(nodes, &rpc(&1, PresenceScale.Node, :begin_stage, [number]))
    Process.sleep(settings.stage_s * 1000)
    machine = %{load_average: load, other_cpu: other_cpu()}
    parallel(nodes, &rpc(&1, PresenceScale.Node, :stop_load, []))

    pending = pending(nodes, number)
    drained? = await_drain(nodes, number, settings.drain_s)
    sync = await_sync(ctx, settings.sync_s)

    parallel(nodes, &rpc(&1, PresenceScale.Node, :end_stage, []))
    data = parallel(nodes, &rpc(&1, PresenceScale.Node, :collect, [number]))

    result = summarize(ctx, step, data, pending, drained?, sync) |> Map.put(:machine, machine)
    print(result)
    result
  end

  defp pending(nodes, stage), do: nodes |> parallel(&rpc(&1, PresenceScale.Node, :pending, [stage])) |> Enum.sum()

  # Waits until the channels have made every change of the stage.
  defp await_drain(nodes, stage, drain_s) do
    deadline = System.monotonic_time(:millisecond) + drain_s * 1000
    drain(nodes, stage, deadline)
  end

  defp drain(nodes, stage, deadline) do
    cond do
      pending(nodes, stage) == 0 ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        Process.sleep(250)
        drain(nodes, stage, deadline)
    end
  end

  # Waits until the nodes that hold a tenant hold the same entries of it. Returns `%{ok,
  # tenants_apart, entries}`. `tenants_apart` is the number of tenants on which the nodes differ at
  # the end.
  defp await_sync(ctx, sync_s) do
    sync(ctx, System.monotonic_time(:millisecond) + sync_s * 1000)
  end

  # A look at the nodes takes time with many entries. The wait ends without success only when a look
  # that started after the deadline still finds a difference, so a slow look does not fail the step.
  defp sync(%{nodes: nodes, layout: layout} = ctx, deadline) do
    looked_at = System.monotonic_time(:millisecond)

    digests =
      parallel(nodes, fn node ->
        layout.held[node]
        |> Enum.chunk_every(@digest_batch)
        |> Enum.flat_map(&rpc(node, PresenceScale.Node, :digest, [&1]))
      end)

    by_tenant = digests |> List.flatten() |> Enum.group_by(&elem(&1, 0), fn {_tenant, hash, count} -> {hash, count} end)
    apart = Enum.count(by_tenant, fn {_tenant, held} -> held |> Enum.uniq() |> length() > 1 end)
    # The entries that the first node of each tenant holds. With the nodes in sync, this is the
    # number of entries in the cluster.
    entries = by_tenant |> Enum.map(fn {_tenant, [{_hash, count} | _]} -> count end) |> Enum.sum()

    cond do
      apart == 0 ->
        %{ok: true, tenants_apart: 0, entries: entries}

      looked_at > deadline ->
        %{ok: false, tenants_apart: apart, entries: entries}

      true ->
        Process.sleep(500)
        sync(ctx, deadline)
    end
  end

  ## The figures of a step

  defp summarize(ctx, step, data, pending, drained?, sync) do
    ops = for key <- [:issued, :completed, :failed], into: %{}, do: {key, data |> Enum.map(& &1.ops[key]) |> Enum.sum()}

    track = figures(data, :track, @track_slo)
    notify = figures(data, :notify, @notify_slo)
    # A few changes are in flight when the load stops. More than that means that the channels were
    # behind the rate.
    reached? = drained? and pending <= max(ops.issued * 0.02, 10)

    failed =
      [
        {"track SLO", track.count > 0 and track.good_share < @track_slo.objective},
        {"notify SLO", notify.count > 0 and notify.good_share < @notify_slo.objective},
        {"nodes not in sync", not sync.ok},
        {"load not reached", not reached?}
      ]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    %{
      x: step.x,
      changes_per_s: step.changes_per_s,
      topic_exponent: step.shape.topic_exponent,
      facts: ctx.facts,
      track: track,
      notify: notify,
      sync: sync,
      load: Map.merge(ops, %{pending_at_stop: pending, drained: drained?, reached: reached?}),
      rollcall: rollcall(data),
      memory: memory(data),
      failed: failed
    }
  end

  # The largest memory of each node during the record, added up, and the largest of one node.
  defp memory(data) do
    bytes = Enum.map(data, & &1.memory_bytes)

    %{
      nodes_bytes: Enum.sum(bytes),
      largest_node_bytes: Enum.max(bytes),
      sink_messages: data |> Enum.map(& &1.sink_messages) |> Enum.max()
    }
  end

  # The publish figures and the longest mailboxes, over the nodes.
  defp rollcall(data) do
    figures = Enum.map(data, & &1.rollcall)
    count = figures |> Enum.map(& &1.publish_count) |> Enum.sum()
    total_us = figures |> Enum.map(& &1.publish_total_us) |> Enum.sum()

    longest = fn key ->
      figures |> Enum.map(&Map.fetch!(&1, key)) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
    end

    %{
      publish_count: count,
      publish_mean_us: if(count == 0, do: nil, else: div(total_us, count)),
      publish_max_us: if(count == 0, do: nil, else: longest.(:publish_max_us)),
      tracker_queue: longest.(:tracker_queue),
      publisher_queue: longest.(:publisher_queue)
    }
  end

  # The figures of one latency, added up over the nodes. `good_share` is the figure of the SLO: a
  # sample at or under `good_ms` counts in full, and a sample at or under `limit_ms` counts as half.
  defp figures(data, kind, slo) do
    counts =
      data
      |> Enum.flat_map(&Map.fetch!(&1, kind))
      |> Enum.reduce(%{}, fn [ms, count], acc -> Map.update(acc, ms, count, &(&1 + count)) end)
      |> Enum.sort()

    total = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    at_most = fn limit -> counts |> Enum.filter(&(elem(&1, 0) <= limit)) |> Enum.map(&elem(&1, 1)) |> Enum.sum() end
    good = at_most.(slo.good_ms)
    half = at_most.(slo.limit_ms) - good

    %{
      count: total,
      p50_ms: percentile(counts, total, 0.5),
      p99_ms: percentile(counts, total, 0.99),
      p999_ms: percentile(counts, total, 0.999),
      max_ms: if(total == 0, do: nil, else: counts |> List.last() |> elem(0)),
      good_share: if(total == 0, do: nil, else: (good + half / 2) / total)
    }
  end

  defp percentile(_counts, 0, _q), do: nil

  defp percentile(counts, total, q) do
    rank = ceil(total * q)

    Enum.reduce_while(counts, 0, fn {ms, count}, seen ->
      if seen + count >= rank, do: {:halt, ms}, else: {:cont, seen + count}
    end)
  end

  defp print(result) do
    track = result.track
    notify = result.notify

    step(
      "  track p99.9 #{ms(track.p999_ms)} of #{track.count}, notify p99 #{ms(notify.p99_ms)} of #{notify.count}, " <>
        if(result.sync.ok, do: "nodes in sync", else: "nodes not in sync") <>
        if(result.failed == [], do: ". Passed", else: ". Failed: #{Enum.join(result.failed, ", ")}")
    )
  end

  defp ms(nil), do: "-"
  defp ms(value), do: "#{value} ms"

  defp number_text(value) when is_float(value) do
    if value == trunc(value),
      do: Integer.to_string(trunc(value)),
      else: :erlang.float_to_binary(value, [:compact, decimals: 2])
  end

  defp number_text(value), do: Integer.to_string(value)

  ## Cluster. This code follows dev/bench/presence.exs.

  defp start_cluster(node_count) do
    indexes = Enum.to_list(1..node_count)
    nodes = for i <- indexes, do: :"pscale#{i}@127.0.0.1"
    gen_rpc_ports = Map.new(Enum.zip(nodes, Enum.map(indexes, &(@gen_rpc_base + &1 - 1))))

    for port <- Map.values(gen_rpc_ports), do: await_port(port)

    step("Starting #{node_count} nodes")

    vm_args = vm_args(schedulers_per_node(node_count))
    cluster = %{nodes: nodes, peers: start_peers(nodes, gen_rpc_ports, vm_args)}

    # A cluster that does not form must not leave its nodes up. They hold the ports that the next
    # cluster needs.
    try do
      for a <- nodes, b <- nodes, a != b, do: true = :erpc.call(a, Node, :connect, [b])
      for node <- nodes, do: true = Node.connect(node)

      for node <- nodes do
        rpc(node, Code, :require_file, [Path.join(@dir, "node.exs")])
      end

      await_muster(nodes)
      cluster
    catch
      kind, reason ->
        stop_cluster(cluster)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # Starts the peers one after the other. When a peer does not start, the peers before it stop.
  defp start_peers(nodes, gen_rpc_ports, vm_args) do
    Enum.reduce(nodes, [], fn node, started ->
      try do
        started ++ [start_peer(node, gen_rpc_ports, vm_args)]
      catch
        kind, reason ->
          stop_peers(started)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  # The nodes share one machine. Each node gets its share of the cores. A scheduler that has no work
  # sleeps at once and does not spin.
  defp schedulers_per_node(node_count), do: max(div(System.schedulers_online(), node_count), 1)

  # A node holds one process for each of its channels. `+P` raises the limit of the VM, which is
  # 262,144 processes by default.
  defp vm_args(schedulers) do
    [~c"+S", Integer.to_charlist(schedulers), ~c"+P", ~c"2000000"] ++
      [~c"+sbwt", ~c"none", ~c"+sbwtdcpu", ~c"none", ~c"+sbwtdio", ~c"none"]
  end

  defp start_peer(node, gen_rpc_ports, vm_args) do
    [name, _host] = node |> Atom.to_string() |> String.split("@")

    {:ok, pid, ^node} =
      :peer.start_link(%{
        name: String.to_charlist(name),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: vm_args
      })

    try do
      configure_peer(pid, node, gen_rpc_ports)
      pid
    catch
      kind, reason ->
        stop_peers([pid])
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp configure_peer(pid, node, gen_rpc_ports) do
    call = fn m, f, a -> :peer.call(pid, m, f, a, 120_000) end

    call.(:erlang, :set_cookie, [:cookie])
    call.(:code, :add_paths, [:code.get_path()])
    call.(Application, :ensure_loaded, [:gen_rpc])

    for {app, _, _} <- Application.loaded_applications(), {key, value} <- Application.get_all_env(app) do
      call.(Application, :put_env, [app, key, value])
    end

    overrides = [
      {:gen_rpc, :tcp_server_port, Map.fetch!(gen_rpc_ports, node)},
      {:gen_rpc, :client_config_per_node, {:internal, gen_rpc_ports}},
      {:libcluster, :topologies, []}
    ]

    for {app, key, value} <- overrides, do: call.(Application, :put_env, [app, key, value])

    call.(Application, :put_env, [:logger, :level, :critical])
    {:ok, _} = call.(Application, :ensure_all_started, [:realtime])
    # The peers log a warning when a mailbox gets long. Those lines would bury the output of the run.
    call.(Logger, :configure, [[level: :error]])
  end

  # A node that is down fails its calls. The other nodes must still stop, so each call can fail.
  defp stop_cluster(%{peers: peers, nodes: nodes}) do
    for node <- nodes, do: quiet(fn -> :erpc.call(node, Logger, :configure, [[level: :critical]], 5_000) end)
    stop_peers(peers)
    for node <- nodes, do: Node.disconnect(node)
    :ok
  end

  defp stop_peers(peers) do
    for pid <- peers, do: quiet(fn -> :peer.stop(pid) end)
    :ok
  end

  defp await_muster(nodes) do
    scope = rpc(hd(nodes), Application, :get_env, [:realtime, :muster_scope])
    deadline = System.monotonic_time(:second) + 60

    ready? = fn ->
      Enum.all?(nodes, &(rpc(&1, Forum.Muster, :status, [scope]) == :ready)) and
        nodes |> Enum.map(&rpc(&1, Forum.Muster, :view_hash, [scope])) |> Enum.uniq() |> length() == 1
    end

    until(deadline, ready?, "Muster is not ready on #{inspect(nodes)} after 60 s")
  end

  # A node of a cluster that stopped under load can take a minute or more to exit and free its port.
  defp await_port(port) do
    deadline = System.monotonic_time(:second) + 120

    until(
      deadline,
      fn -> Realtime.Env.port_available?(port) end,
      "port #{port} is in use. Another run or a dev server holds it"
    )
  end

  defp until(deadline, fun, message) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:second) > deadline ->
        raise message

      true ->
        Process.sleep(250)
        until(deadline, fun, message)
    end
  end

  ## Tenants

  defp tenant_id(index), do: "#{@tenant_prefix}-#{index}"

  defp prepare_tenants(nodes, backend, count) do
    first = hd(nodes)
    # A run that stopped early leaves its tenants. Delete them first.
    delete_tenants(nodes)

    for name <- @flags do
      if rpc(first, Realtime.Api, :get_feature_flag, [name]) == nil do
        {:ok, _} = rpc(first, Realtime.Api, :upsert_feature_flag, [%{name: name, enabled: false}])
      end

      for node <- nodes, do: rpc(node, Realtime.FeatureFlags.Cache, :invalidate_cache, [name])
    end

    # A tenant override sets the presence mode, so no other server that uses this database sees a
    # change. Both flags get a value, so a flag that is on for every tenant cannot change the mode.
    overrides = %{"presence_rollcall_primary" => backend == :rollcall, "presence_rollcall_shadow" => false}

    step("Creating #{count} tenants")

    spread(nodes, 1..count, fn node, index ->
      id = tenant_id(index)

      {:ok, _} =
        rpc(node, Realtime.Api, :create_tenant, [
          %{"external_id" => id, "name" => id, "jwt_secret" => "bench", "feature_flags" => overrides}
        ])
    end)

    for node <- nodes do
      mode = rpc(node, Realtime.Presence, :mode, [tenant_id(1)])
      if mode != backend, do: raise("#{node} runs the mode #{mode}, not #{backend}")
    end

    :ok
  end

  defp delete_tenants(nodes) do
    ids =
      for tenant <- rpc(hd(nodes), Realtime.Api, :list_tenants, []),
          String.starts_with?(tenant.external_id, @tenant_prefix <> "-"),
          do: tenant.external_id

    spread(nodes, ids, fn node, id -> rpc(node, Realtime.Api, :delete_tenant_by_external_id, [id]) end)
    :ok
  end

  # Runs `fun` for each item, a few at a time, and gives each call the next node. A node has a small
  # pool of database connections, so the calls go to all the nodes. The first call that fails ends
  # the work, and the function raises its failure in the caller. See `parallel/2`.
  defp spread(nodes, items, fun) do
    failure =
      items
      |> Stream.zip(Stream.cycle(nodes))
      |> Task.async_stream(fn {item, node} -> guarded(&fun.(node, &1), item) end,
        timeout: :infinity,
        max_concurrency: length(nodes) * 2
      )
      |> Enum.find_value(fn
        {:ok, {:failed, message}} -> message
        {:ok, {:ok, _result}} -> nil
      end)

    if failure, do: raise(failure), else: :ok
  end

  ## Machine

  defp machine do
    %{
      os: :erlang.system_info(:system_architecture) |> to_string(),
      otp: :erlang.system_info(:otp_release) |> to_string(),
      elixir: System.version(),
      schedulers: :erlang.system_info(:schedulers_online),
      cpu: cmd("sysctl", ["-n", "machdep.cpu.brand_string"]),
      memory_bytes: memory_bytes(),
      load_average_at_start: load_average()
    }
  end

  defp load_average do
    case cmd("uptime", []) do
      nil -> nil
      text -> text |> String.split("load average", parts: 2) |> List.last() |> String.trim_leading("s: ")
    end
  end

  # The load average of the last minute.
  defp load_one do
    with text when is_binary(text) <- cmd("sysctl", ["-n", "vm.loadavg"]),
         [one | _] <- text |> String.trim("{ ") |> String.split(),
         {value, _} <- Float.parse(one) do
      value
    else
      _ -> nil
    end
  end

  # The CPU of the processes outside the test, in cores. `ps` gives the share of one core that each
  # process used over the last minute or so. The nodes of the test and the coordinator have the
  # names `pscale<N>@127.0.0.1` and `scale@127.0.0.1`.
  defp other_cpu do
    case cmd("ps", ["-A", "-o", "%cpu=,command="]) do
      nil ->
        nil

      text ->
        text
        |> String.split("\n", trim: true)
        |> Enum.reject(&(&1 =~ ~r/\bp?scale\d*@127\.0\.0\.1/ or &1 =~ ~r/\sps -A -o/))
        |> Enum.map(fn line -> line |> String.split(" ", trim: true) |> hd() |> Float.parse() end)
        |> Enum.map(fn {value, _} -> value end)
        |> Enum.sum()
        |> Kernel./(100)
        |> Float.round(2)
    end
  end

  # The physical memory of the machine.
  defp memory_bytes do
    case cmd("sysctl", ["-n", "hw.memsize"]) do
      nil -> nil
      text -> String.to_integer(text)
    end
  end

  defp cmd(command, args) do
    case System.cmd(command, args, stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  ## Helpers

  defp rpc(node, module, function, args), do: :erpc.call(node, module, function, args, @rpc_timeout)

  # Runs `fun` for each item at the same time. A call that raises or exits would take the caller
  # down through the link of its task, before the caller can clean up. So each task catches the
  # failure, and the function raises it in the caller after all the calls have ended.
  defp parallel(items, fun) do
    results =
      items
      |> Task.async_stream(&guarded(fun, &1),
        timeout: :infinity,
        ordered: true,
        max_concurrency: max(length(items), 1)
      )
      |> Enum.map(fn {:ok, result} -> result end)

    case Enum.find(results, &match?({:failed, _}, &1)) do
      nil -> Enum.map(results, fn {:ok, result} -> result end)
      {:failed, message} -> raise message
    end
  end

  defp guarded(fun, item) do
    {:ok, fun.(item)}
  catch
    kind, reason -> {:failed, "#{kind}: #{inspect(reason, limit: 20, printable_limit: 300)}"}
  end

  # Runs a part of the cleanup. A failure is printed, and the rest of the cleanup goes on.
  defp attempt(what, fun) do
    fun.()
    :ok
  catch
    kind, reason ->
      step("Could not #{what}: #{kind}: #{inspect(reason, limit: 20, printable_limit: 300)}")
      :ok
  end

  # Runs `fun` and ignores a failure.
  defp quiet(fun) do
    fun.()
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp step(message) do
    time = Time.utc_now() |> Time.truncate(:second) |> Time.to_string()
    IO.puts("[#{time}] #{message}")
  end
end

Code.require_file(Path.expand("presence_scale/plan.exs", __DIR__))
Code.require_file(Path.expand("presence_scale/report.exs", __DIR__))

PresenceScale.main(System.argv())
