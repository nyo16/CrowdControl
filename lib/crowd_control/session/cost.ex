defmodule CrowdControl.Session.Cost do
  @moduledoc false
  # Normalize before retention/broadcast. A collector can attach after earlier
  # results were evicted and still know the spend without replaying every turn.
  # Only the resolved adapter decides the mode, never a field in sandbox output.
  alias CrowdControl.Result

  @type t :: %{total: number(), turn: non_neg_integer(), peak: number()}

  @spec record(t() | nil, :cumulative | :per_turn, map()) :: {t() | nil, map(), number() | nil}
  def record(previous, mode, map) do
    case Result.cost_usd(map) do
      usd when is_number(usd) and usd >= 0 ->
        {current, delta} = advance(previous, mode, map["turn"], usd)
        {current, Map.put(map, "session_cost_usd", current.total), delta}

      _missing_or_invalid ->
        # Even a result without a price must not inject a fictitious total.
        map =
          if previous,
            do: Map.put(map, "session_cost_usd", previous.total),
            else: Map.delete(map, "session_cost_usd")

        {previous, map, nil}
    end
  end

  defp advance(nil, _mode, turn, usd), do: {%{total: usd, turn: turn, peak: usd}, usd}

  defp advance(prev, :cumulative, _turn, usd) do
    total = max(usd, prev.total)
    {%{prev | total: total}, total - prev.total}
  end

  # Per-turn adapters report in prompt order. Keep only the current turn's
  # high-water mark so duplicate completions neither erase nor multiply spend.
  defp advance(prev, :per_turn, turn, usd) when turn > prev.turn,
    do: {%{total: prev.total + usd, turn: turn, peak: usd}, usd}

  defp advance(prev, :per_turn, turn, usd) when turn == prev.turn and usd > prev.peak do
    delta = usd - prev.peak
    {%{prev | total: prev.total + delta, peak: usd}, delta}
  end

  defp advance(prev, :per_turn, _turn, _usd), do: {prev, 0}
end
