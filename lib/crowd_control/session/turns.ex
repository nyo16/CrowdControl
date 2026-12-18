defmodule CrowdControl.Session.Turns do
  @moduledoc false
  # Correlate prompt UUIDs with results across queued turns and reattachments.

  alias CrowdControl.Protocol
  alias CrowdControl.Session.Control

  # How far back an echoed uuid is looked up when it matches no open turn;
  # Claude Code caps a result's `user_message_uuids` at 64.
  @late_turns 64

  # Turn numbers live on the session, not in Control, but ride in the same
  # Map.get-tolerant control map: a record written before they existed
  # restores as turn 0, as every reattach did before.
  def to_store(state),
    do: %{prompt_seq: state.prompt_seq, attributed: state.attributed_seq}

  def restore(state, %{turns: %{prompt_seq: seq, attributed: attributed}})
      when is_integer(seq) and is_integer(attributed),
      do: %{state | prompt_seq: seq, attributed_seq: attributed}

  def restore(state, _control), do: state

  # Prompts written since the last attributed one are the candidates, so a
  # session hashes one or two turns per result, not its whole history. An echo
  # that matches none of them is a late answer to an earlier turn -- one an
  # echo-less result (an interrupted turn) already counted as answered -- and
  # is looked up among the last `@late_turns` turns before giving up. Only a
  # result with no usable echo falls back to the newest prompt.
  #
  # The result comes from output the sandbox can write to: `"turn"` and
  # `"turns"` are always the session's own, never whatever the line carried.
  def attribute(state, map) do
    echoed = echoed_uuids(map)
    open = attributed_turns(state, echoed, state.attributed_seq + 1, state.prompt_seq)

    late =
      if open == [] and MapSet.size(echoed) > 0,
        do:
          attributed_turns(
            state,
            echoed,
            state.attributed_seq - @late_turns + 1,
            state.attributed_seq
          ),
        else: []

    case open ++ late do
      [] ->
        attributed = max(state.attributed_seq, state.prompt_seq)
        map = map |> Map.delete("turns") |> Map.put("turn", state.prompt_seq)
        {%{state | attributed_seq: attributed}, map}

      turns ->
        turn = List.last(turns)
        attributed = max(state.attributed_seq, turn)

        {%{state | attributed_seq: attributed},
         Map.merge(map, %{"turn" => turn, "turns" => turns})}
    end
  end

  # Claude Code 2.1.292 sends both fields; either may be the one an older or
  # newer CLI keeps. One set, so a forged line with a huge list costs one pass.
  defp echoed_uuids(map) do
    list = if is_list(map["user_message_uuids"]), do: map["user_message_uuids"], else: []
    single = map["user_message_uuid"]

    for uuid <- [single | list], is_binary(uuid), into: MapSet.new(), do: uuid
  end

  defp attributed_turns(state, echoed, from, to) do
    if MapSet.size(echoed) == 0 do
      []
    else
      for turn <- max(from, 1)..to//1,
          MapSet.member?(echoed, Protocol.prompt_uuid(state.store_key, turn)),
          do: turn
    end
  end

  def end_turn(state), do: Control.put(state, Control.end_turn(state.control))
end
