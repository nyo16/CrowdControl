defmodule CrowdControl.Backend.Kubernetes.Reader do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.FlowControl
  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Pod
  alias CrowdControl.Backend.Kubernetes.Status

  @default_pod_poll_ms 60_000

  # Consecutive failures to *establish* a stream before the reader gives up and
  # casts :eof. A stream that opened and stayed open resets it; see
  # attach_stream/2 for why "since the last delivered byte" was the wrong
  # measure.
  @max_reconnects 5

  def start_reader(handle, session_pid, cursor), do: do_read(handle, session_pid, cursor)

  defp do_read(%Kubernetes{pod_name: name} = handle, session_pid, cursor) when is_binary(name) do
    offset = Map.get(cursor, :byte_offset, 0)

    # The reader is spawn_linked per the Backend reader contract: if it dies,
    # the session must die with it rather than go silently deaf. `parent` is
    # captured HERE, in the caller, because the reader has to tell that link
    # apart from the one Kubereq.PodExec makes -- see reader_loop/1.
    parent = self()

    reader =
      spawn_link(fn ->
        # Kubereq.PodExec links to whoever called start_link/1 and stops with
        # the transport error as its reason. Without this the first websocket
        # blip kills the reader and, through the link above, the session --
        # exactly the hazard the reader contract exists to prevent.
        Process.flag(:trap_exit, true)

        reader_loop(%{
          handle: handle,
          session: session_pid,
          parent: parent,
          offset: offset,
          inflight: 0,
          podexec: nil,
          reconnects: 0,
          max_inflight: FlowControl.limit(handle.config),
          frame_ref: nil,
          poll_ms: handle.config[:pod_poll_ms] || @default_pod_poll_ms,
          # When the current exec channel was opened; see attach_stream/2.
          opened_at: nil,
          # The last thing the container said on stderr or the exec error
          # channel. Kept so a give-up reason can name the actual cause instead
          # of an opaque transport error — see reconnect_or_eof/2.
          last_stderr: nil,
          # Channel 3's `Status`, kept separately: it arrives after stderr and
          # would otherwise overwrite it. See explain/2.
          last_exec_error: nil,
          # The last liveness answer and when it was taken; see
          # memoized_liveness/1 for why a reconnect burst does not re-ask.
          liveness: nil,
          liveness_at: nil
        })
      end)

    {:ok, reader}
  end

  defp do_read(%Kubernetes{}, _session_pid, _cursor), do: {:error, :not_provisioned}

  # Backpressure, the honest version -- the same trade as the Docker backend.
  #
  # A PodExec socket gives no flow control: frames pile into the reader's
  # mailbox whether or not Session keeps up. There is no pause primitive, but
  # the read is *resumable by construction* (`tail -c +<offset>` over the tee
  # file), so "pause" is implemented as closing the exec and "resume" as opening
  # a fresh one from the offset already delivered. No bytes are lost or
  # duplicated because the offset is exact. Tearing down the read channel never
  # touches the CLI: the reader exec is a different process from the CLI exec.
  defp reader_loop(state) do
    case open_stream(state) do
      {:ok, state} -> consume(state)
      {:error, reason} -> reconnect_or_eof(state, reason)
    end
  end

  defp open_stream(state) do
    cmd = ["tail", "-c", "+#{state.offset + 1}", "-f", state.handle.tee_path]

    # stderr: true is not cosmetic. `exec_params/2` defaults it to FALSE, so
    # without it channel 2 is never opened, the `{:stderr, data}` clause in
    # consume/1 is unreachable, and the one thing that explains a failing read
    # never arrives. Measured against a live cluster: with stderr off, a missing
    # tee file produces only `:connected` and an opaque
    # "command terminated with non-zero exit code"; with it on, the same failure
    # also delivers `tail: can't open '/var/log/cc/out.jsonl': No such file or
    # directory`. The bytes still never reach the session's stdout — consume/1
    # keeps them out — they reach the *failure reason*.
    # close_exec/1 is asynchronous. A last frame can land even after we've
    # resumed from the tee file; it belongs to the old cursor, not this read.
    ref = make_ref()

    case API.open_exec(state.handle.config, state.handle.pod_name, cmd, self(),
           container: Pod.container_name(),
           stderr: true,
           frame_ref: ref
         ) do
      {:ok, podexec} -> {:ok, attach_stream(%{state | frame_ref: ref}, podexec)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # Bind a reader state to a NEW exec channel.
  #
  # There is no demux state to drop here -- kubereq owns channel framing -- so
  # the invariant this seam defends is the complement of the Docker one:
  # `offset` is a position in the tee *file* and MUST survive the swap, while
  # `podexec` must be replaced wholesale.
  #
  # `opened_at` is stamped here because `reconnects` counts **consecutive
  # failures to establish a stream**, not reconnects since the last delivered
  # byte. The latter is what it used to count, and it made idle sessions
  # guaranteed to die: the reader's own comment concedes an idle session emits
  # nothing for hours, while a CRI streaming server closes an idle exec stream
  # every 4h and an ALB may do it every 60s. Any five such closes with no output
  # in between — however far apart — exhausted the budget and ended a healthy
  # session. A stream that opened and *stayed* open is progress, so
  # `reader_loop/1` clears the count on the next successful open.
  #
  # Exposed (doc-false) so both halves are testable without a cluster and a
  # precisely-timed socket failure. See kubernetes_unit_test.exs.
  def attach_stream(state, podexec) do
    %{state | podexec: podexec, opened_at: System.monotonic_time(:millisecond)}
  end

  # A stream that lived at least this long counts as having worked, so the next
  # failure starts a fresh budget. Short enough that genuine flapping (open,
  # immediate close, repeat) never resets and stays bounded by @max_reconnects.
  @stream_progress_ms 30_000

  defp note_progress(%{opened_at: nil} = state), do: state

  defp note_progress(%{opened_at: opened_at} = state) do
    if System.monotonic_time(:millisecond) - opened_at >= @stream_progress_ms do
      %{state | reconnects: 0}
    else
      state
    end
  end

  defp consume(%{parent: parent, podexec: podexec, frame_ref: ref} = state) do
    receive do
      {:cc_ack, bytes} ->
        state |> FlowControl.ack(bytes) |> consume()

      # A zero-byte stdout frame would advance nothing but would make "the
      # reader produced output" true before any output exists, so it is dropped.
      # Note this apiserver does not actually send one — measured on
      # v1.35.6+orb1, across stdin true/false and silent and immediate commands
      # — so this clause is cheap insurance rather than a load-bearing filter,
      # and no test should claim to depend on it.
      {^ref, {:stdout, ""}} ->
        consume(state)

      {^ref, {:stdout, data}} ->
        state = FlowControl.deliver(%{state | reconnects: 0}, data)
        if FlowControl.full?(state), do: pause(state), else: consume(state)

      # stderr and the exec error channel never mix into the session's stdout —
      # that part is the same trade as Docker's `AttachStderr: false`. What
      # changed is that the last line is now *kept*: it is the only thing that
      # explains a failing read, and at :debug it was invisible in exactly the
      # situation where someone is trying to find out why a sandbox went quiet.
      {^ref, {:stderr, data}} ->
        state |> remember_stderr(data) |> consume()

      # Channel 3, the exec status. Kept apart from stderr because it always
      # arrives last and would otherwise overwrite the line that explains the
      # failure — see explain/2.
      {^ref, {:error, data}} ->
        state |> remember_exec_error(data) |> consume()

      {^ref, :connected} ->
        consume(state)

      {^ref, {:close, code, reason}} ->
        reconnect_or_eof(%{state | podexec: nil}, {:close, code, reason})

      {old_ref, _frame} when is_reference(old_ref) ->
        consume(state)

      {:EXIT, ^parent, reason} ->
        # The session went away. Dying with it is the other half of the reader
        # contract -- a reader that outlives its session is a leak.
        exit(reason)

      # The exec channel died. It arrives as a message rather than an exit signal
      # because `API.open_exec/5` keeps the link inside its own owner process —
      # a linked channel killed any caller that did not trap, which `guard`
      # cannot prevent, and this reader was the only caller in the tree that got
      # that right.
      {:exec_down, ^podexec, reason} ->
        reconnect_or_eof(%{state | podexec: nil}, reason)

      # A stale notice from an exec channel we already replaced. Reacting to it
      # would tear down a perfectly good connection.
      {:exec_down, _pid, _reason} ->
        consume(state)

      {:EXIT, _pid, _reason} ->
        consume(state)

      other ->
        Logger.debug("Kubernetes reader ignoring unrecognized message: #{inspect(other)}")
        consume(state)
    after
      # No data-idle timeout: an idle session legitimately emits nothing for
      # hours, so treating silence as EOF would false-positive constantly. What
      # silence DOES justify is asking the API server whether the Pod is still
      # there, so an evicted or drained Pod surfaces as :eof rather than as an
      # indefinite hang.
      state.poll_ms -> poll_pod(state)
    end
  end

  defp poll_pod(state) do
    case Status.liveness(state.handle) do
      :terminal ->
        Logger.debug("Kubernetes reader: pod #{state.handle.pod_name} is no longer running")
        GenServer.cast(state.session, :eof)

      # A failed GET says nothing about the open channel. Leave it alone and
      # ask again on the next idle poll, without spending a reconnect attempt.
      status when status in [:running, :unknown] ->
        consume(state)
    end
  end

  defp pause(state) do
    _ = API.close_exec(state.podexec)
    %{state | podexec: nil} |> FlowControl.await_drain() |> reader_loop()
  end

  # `tail -f` never ends while the Pod lives, so a close frame or a transport
  # error means the CHANNEL dropped, not the stream -- casting :eof here (which
  # is what Docker does on `:done`) would end a live session over a blip.
  # Resume is free by construction, so reconnect instead, and only give up once
  # the Pod is confirmed gone or the reconnects stop making progress.
  defp reconnect_or_eof(state, reason) do
    # A stream that stayed open long enough to count as working clears the
    # consecutive-failure budget before it is checked.
    state = note_progress(state)
    {liveness, state} = memoized_liveness(state)

    case {state.reconnects >= @max_reconnects, liveness} do
      # Out of budget. Consecutive failures to *establish* a stream, not
      # "failures since the last byte" -- see attach_stream/2 for why that
      # distinction guaranteed idle sessions died.
      {true, _} ->
        Logger.warning(
          "Kubernetes reader giving up after #{state.reconnects} consecutive " <>
            "reconnects: #{inspect(explain(state, reason))}"
        )

        GenServer.cast(state.session, :eof)

      {false, :running} ->
        retry(state)

      # The one case that justifies ending the session.
      {false, :terminal} ->
        Logger.warning("Kubernetes reader stopped: #{inspect(explain(state, reason))}")
        GenServer.cast(state.session, :eof)

      # The API server did not answer. That is not evidence the Pod is gone, and
      # treating it as such used to end a live session over a single 429.
      {false, :unknown} ->
        Logger.debug("Kubernetes reader: pod liveness unknown, retrying")
        retry(state)
    end
  end

  # Short enough that a Pod which really went away is noticed within a second,
  # long enough to cover one reconnect burst: the first four backoffs total
  # 100 + 200 + 400 = 700 ms, so an episode asks the API server once instead of
  # five times. Necessarily far below `reap_grace_ms`, which is 60 s by default —
  # a liveness answer older than the grace window could let the reaper act on
  # stale information.
  @liveness_ttl_ms 1_000

  # Deliberately per-reader state rather than a shared cache.
  #
  # The plan called for a per-Pod cache so "N readers on one node cost one
  # request", but that premise does not hold here: one Pod carries one session
  # and one reader, so no two readers ever ask about the same Pod and there is
  # nothing for a shared table to collapse. It would add an ETS table, an owner
  # process and a global staleness window to save nothing.
  #
  # What is real is the *burst*: `reconnect_or_eof/2` is consulted once per failed
  # attempt, so one blip asked five times in about three seconds. That is what
  # this collapses.
  #
  # Steady-state volume is unchanged and is not cached away by anything: idle
  # polling is one `GET /pods/{name}` per session per `pod_poll_ms` (60 s), i.e.
  # roughly `sessions / 60` requests per second — 5 QPS at 300 concurrent
  # sessions. If that ever becomes the constraint, the answer is a watch, not a
  # cache.
  # Doc-false public so the TTL is assertable with a counting adapter rather than
  # by timing a live cluster.
  @doc false
  def memoized_liveness(state) do
    now = System.monotonic_time(:millisecond)

    if state.liveness && now - state.liveness_at < @liveness_ttl_ms do
      {state.liveness, state}
    else
      answer = Status.liveness(state.handle)
      {answer, %{state | liveness: answer, liveness_at: now}}
    end
  end

  defp retry(state) do
    attempt = state.reconnects + 1
    # Only returns when the window elapses; a dead session exits from inside.
    state = sleep_interruptibly(state, backoff(attempt))
    reader_loop(%{state | reconnects: attempt})
  end

  # `Process.sleep/1` here made the reader deaf for up to 3.1s cumulative across
  # the five reconnect attempts -- to `{:cc_ack, _}` (so a session that resumed
  # consuming was not noticed) and, worse, to `{:EXIT, parent, _}` (so a session
  # being shut down could not take its reader with it). Waiting in `receive`
  # instead keeps both live.
  defp sleep_interruptibly(state, ms) do
    # A deadline, not a per-message timeout. Passing `ms` straight to `after` on
    # every recursion restarts the window each time a message arrives, so a
    # session acking steadily during backoff would defer the reconnect forever.
    wait_until(state, System.monotonic_time(:millisecond) + ms)
  end

  # The transport reason alone is frequently useless -- `{:close, 1000, ""}` or
  # "command terminated with non-zero exit code" tells you the channel ended,
  # not why. The container's own last words usually do, so they are attached
  # when there are any.
  #
  # stderr wins over the exec status, and the two are kept apart for a reason:
  # channel 3 always arrives *after* channel 2, so folding both into one field
  # meant the status JSON overwrote the useful line every single time. Measured
  # against a missing tee file: channel 2 carried
  # `tail: can't open '/var/log/cc/out.jsonl': No such file or directory` and
  # channel 3 then replaced it with `{"status":"Failure",…"ExitCode"…}` — so the
  # give-up line named an exit code nobody can act on and dropped the sentence
  # that says exactly what is wrong.
  defp explain(%{last_stderr: stderr}, reason) when is_binary(stderr),
    do: {reason, {:stderr, stderr}}

  defp explain(%{last_exec_error: payload}, reason) when is_binary(payload),
    do: {reason, exec_error_reason(payload)}

  defp explain(_state, reason), do: reason

  # Channel 3 is a v4 `Status`, so it is decoded rather than pasted in raw.
  # `exec_status/1` wraps every failure as `{:k8s, _}`, so there is deliberately
  # no catch-all here: one would be dead code the type checker flags.
  defp exec_error_reason(payload) do
    case API.exec_status(payload) do
      :ok -> {:exec_status, :success}
      {:error, {:k8s, reason}} -> {:exec_status, reason}
    end
  end

  defp remember_stderr(state, data) when is_binary(data) do
    # Bounded, and the *tail* rather than the head: the useful line is the last
    # one the container managed to write, and this string ends up in a log.
    trimmed = data |> String.trim() |> String.slice(-200, 200)
    if trimmed == "", do: state, else: %{state | last_stderr: trimmed}
  end

  defp remember_stderr(state, _data), do: state

  defp remember_exec_error(state, data) when is_binary(data) do
    trimmed = String.trim(data)
    if trimmed == "", do: state, else: %{state | last_exec_error: trimmed}
  end

  defp remember_exec_error(state, _data), do: state

  @doc false
  # Exposed (doc-false) for the same reason as `attach_stream/2`: both halves of
  # this are about what happens to messages that arrive *inside* a backoff
  # window, and reproducing that against a cluster would need a precisely-timed
  # socket failure. See kubernetes_unit_test.exs.
  def wait_until(%{parent: parent} = state, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      state
    else
      receive do
        {:EXIT, ^parent, reason} ->
          exit(reason)

        {:cc_ack, bytes} ->
          wait_until(FlowControl.ack(state, bytes), deadline)

        {ref, {:stderr, data}} when ref == state.frame_ref ->
          wait_until(remember_stderr(state, data), deadline)

        {ref, {:error, data}} when ref == state.frame_ref ->
          wait_until(remember_exec_error(state, data), deadline)

        # Frames from the channel that just died, and its EXIT. Nothing to do
        # with them: `offset` never advanced, so the resume re-reads those bytes.
        _other ->
          wait_until(state, deadline)
      after
        remaining -> state
      end
    end
  end

  # Jittered, because the unjittered version had every reader on a node retrying
  # in lockstep: one apiserver blip disconnects N sessions simultaneously and
  # they then all reconnect at the same five instants. Full jitter over the
  # window costs nothing and spreads the retry.
  defp backoff(attempt) do
    ceiling = min(100 * Bitwise.bsl(1, attempt - 1), 2_000)
    div(ceiling, 2) + :rand.uniform(div(ceiling, 2))
  end
end
